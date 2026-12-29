import { HOST } from "./protocol.mjs";

export class NativeLink {
  constructor(runtime, changed, command) {
    this.runtime = runtime;
    this.changed = changed;
    this.command = command;
    this.state = { available: false, reason: "not-connected" };
    this.pending = new Map();
    this.waiters = new Set();
    this.attempts = 0;
  }
  connect(reset = false) {
    if (this.port) return;
    if (reset) { this.attempts = 0; clearTimeout(this.retry); }
    if (this.attempts >= 5) return;
    this.attempts++;
    let port;
    try { port = this.runtime.connectNative(HOST); }
    catch { this.disconnected(); return; }
    this.port = port;
    port.onMessage.addListener(message => {
      if (this.port !== port) return;
      if (message.type === "state" && typeof message.available === "boolean") {
        if (message.available && (typeof message.instance !== "string" || !Array.isArray(message.resourceKeys))) return;
        this.state = message;
        if (message.available) {
          if (!this.stable) this.stable = setTimeout(() => { this.attempts = 0; this.stable = undefined; }, 30000);
          for (const resolve of this.waiters) resolve(); this.waiters.clear();
        }
        void this.changed(message);
      } else if (message.type === "command") void this.command(message);
      else if (message.type === "response") {
        const pending = this.pending.get(message.id);
        if (!pending) return;
        this.pending.delete(message.id); clearTimeout(pending.timer);
        if (message.ok) pending.resolve(message);
        else pending.reject(new Error(message.code || "native-rejected"));
      }
    });
    port.onDisconnect.addListener(() => {
      void this.runtime.lastError;
      if (this.port !== port) return;
      this.port = undefined; this.disconnected();
    });
  }
  disconnected() {
    clearTimeout(this.stable); this.stable = undefined;
    this.state = { available: false, reason: "native-host-unavailable" };
    for (const pending of this.pending.values()) { clearTimeout(pending.timer); pending.reject(new Error("disconnected")); }
    this.pending.clear();
    void this.changed(this.state);
    if (this.attempts < 5) this.retry = setTimeout(() => this.connect(), Math.min(8000, 500 * 2 ** this.attempts));
  }
  async available() {
    if (this.state.available) return;
    await new Promise((resolve, reject) => {
      const finish = () => { clearTimeout(timer); this.waiters.delete(finish); resolve(); };
      const timer = setTimeout(() => { this.waiters.delete(finish); reject(new Error("app-unavailable")); }, 10000);
      this.waiters.add(finish);
    });
  }
  async request(type, fields = {}) {
    this.connect();
    if (!this.port) throw new Error("native-host-unavailable");
    if (this.pending.size >= 16) throw new Error("busy");
    const id = crypto.randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { this.pending.delete(id); reject(new Error("native-timeout")); }, 15000);
      this.pending.set(id, { resolve, reject, timer });
      try { this.port.postMessage({ ...fields, type, id }); }
      catch { clearTimeout(timer); this.pending.delete(id); reject(new Error("disconnected")); }
    });
  }
  async launch() { this.connect(true); await this.request("launch"); await this.available(); }
  result(id, outcome, gateway) { this.port?.postMessage({ type: "result", id, outcome, gateway }); }
  stop() {
    clearTimeout(this.retry); clearTimeout(this.stable);
    this.attempts = 5;
    const port = this.port; this.port = undefined; port?.disconnect();
    for (const pending of this.pending.values()) { clearTimeout(pending.timer); pending.reject(new Error("disconnected")); }
    this.pending.clear();
  }
}
