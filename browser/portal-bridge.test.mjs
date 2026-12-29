import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";
import test from "node:test";

const source = readFileSync(new URL("./portal-bridge.js", import.meta.url), "utf8");

function fixture(origin = "https://bastion.example.com") {
  const nodes = [];
  const frames = [];
  const watches = [];
  const timers = new Set();
  const navigator = { userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X) Chrome/140" };
  let response;
  let status = 0;
  const client = {
    $options: { name: "resource-login" }, $children: [],
    requestResourceLogin: () => Promise.resolve(response),
    clientTool: { startClient: (_, isNewSsoTool) => {
      const uri = `${isNewSsoTool ? "ssosecdb" : "ssodb"}://OFFLINE-NONLIVE`;
      const frame = document.createElement("iframe");
      frame.setAttribute("src", uri);
      frame.src = uri;
      frames.push(frame);
    } },
    checkSSOTool: () => Promise.resolve({ code: 0, data: { status } }),
    $watch: (_, callback) => { watches.push(callback); return () => watches.splice(watches.indexOf(callback), 1); },
  };
  const root = { $options: { name: "app", _base: { mixin() {} } }, $children: [client] };
  const windowEvents = new Map();
  const window = { location: { href: "" }, innerWidth: 800, innerHeight: 600,
    addEventListener(name, fn) { windowEvents.set(name, fn); },
    removeEventListener(name) { windowEvents.delete(name); } };
  window.top = window;
  const document = {
    querySelector: () => ({ __vue__: root }),
    querySelectorAll: () => frames,
    createElement: tag => {
      const node = { tag, style: {}, children: [], disabled: false, hidden: false,
        getBoundingClientRect() { return { left: 440, top: 480, width: 340, height: 100 }; },
        setPointerCapture() {},
        attributes: {}, setAttribute(name, value) { this.attributes[name] = value; }, getAttribute(name) { return this.attributes[name]; },
        append(...children) { this.children.push(...children); },
        addEventListener(name, callback) { this[name] = callback; }, remove() { this.removed = true; } };
      nodes.push(node);
      return node;
    },
    body: { append() {} },
  };
  const context = { window, document, navigator, location: { origin },
    AbortController, AbortSignal,
    setTimeout(fn) { timers.add(fn); return fn; }, clearTimeout(fn) { timers.delete(fn); } };
  return { context, client, navigator, nodes, watches, timers, window, windowEvents,
    setResponse(value) { response = value; }, setStatus(value) { status = value; },
    install() { return runInNewContext(source, context); } };
}

test("only the configured HTTPS portal is accepted", () => {
  for (const origin of ["http://bastion.example.com", "https://example.com", "https://bastion.example.com:8443"]) {
    assert.throws(() => fixture(origin).install(), /unsupported portal/);
  }
});

test("reloading upgrades the previous adapter and installs the private handoff once", () => {
  const f = fixture("https://bastion-internal.example.com");
  let stops = 0;
  f.window.bastionPortalBridge = { state: () => ({ version: 6 }), stop: () => { stops++; } };
  f.install();
  assert.equal(stops, 1);
  const adapter = f.window.bastionPortalBridge;
  assert.equal(typeof adapter.deliverPrivateMySQL, "function");
  f.install();
  assert.equal(f.window.bastionPortalBridge, adapter);
  assert.equal(f.nodes.filter(node => node.tag === "aside").length, 1);
  adapter.stop();
});

test("the notice hides when idle or confirmed, and closing it preserves the handoff", async () => {
  const f = fixture(); f.install();
  const panel = f.nodes.find(node => node.tag === "aside");
  const close = f.nodes.find(node => node.getAttribute("aria-label") === "关闭 Bastion 提示");
  assert.equal(panel.hidden, true);
  f.client.clientTool.startClient({ type: "db" });
  assert.equal(panel.hidden, false);
  close.click();
  assert.equal(panel.hidden, true);
  assert.equal(f.window.bastionPortalBridge.takePendingURI(), "ssosecdb://OFFLINE-NONLIVE");
  f.client.clientTool.startClient({ type: "db" });
  assert.equal(panel.hidden, false);
  f.setStatus(2);
  await f.client.checkSSOTool();
  assert.equal(panel.hidden, true);
  f.window.bastionPortalBridge.stop();
  assert.equal(f.windowEvents.has("resize"), false);
});

test("dragging the notice keeps its controls inside the window", () => {
  const f = fixture(); f.install();
  f.client.clientTool.startClient({ type: "db" });
  const panel = f.nodes.find(node => node.tag === "aside");
  const handle = f.nodes.find(node => node.textContent === "Mac Bastion");
  handle.pointerdown({ button: 0, pointerId: 1, clientX: 450, clientY: 490 });
  handle.pointermove({ pointerId: 1, clientX: 100, clientY: 160 });
  assert.equal(panel.style.left, "90px");
  assert.equal(panel.style.top, "150px");
  handle.pointermove({ pointerId: 1, clientX: 1000, clientY: -10 });
  assert.equal(panel.style.left, "460px");
  assert.equal(panel.style.top, "0px");
  f.window.bastionPortalBridge.stop();
});

test("Mac compatibility is confined to a successful database callback and restored on failure", async () => {
  const f = fixture(); f.install();
  const actual = f.navigator.userAgent;
  for (const response of [{ code: 7, data: { db: "NONLIVE" } }, { code: 0, data: { rdpClient: "NONLIVE" } }]) {
    f.setResponse(response);
    await f.client.requestResourceLogin().then(value => {
      assert.equal(value, response);
      assert.equal(f.navigator.userAgent, actual);
    });
  }
  f.setResponse({ code: 0, data: { db: "NONLIVE" } });
  await assert.rejects(f.client.requestResourceLogin().then(() => {
    assert.doesNotMatch(f.navigator.userAgent, /macintosh|mac os x/i);
    throw new Error("callback failure");
  }), /callback failure/);
  assert.equal(f.navigator.userAgent, actual);
  f.window.bastionPortalBridge.stop();
});

test("installation reminder becomes an explicit launch; real server status remains authoritative", async () => {
  const f = fixture(); f.install();
  f.client.clientTool.startClient({ type: "db" });
  assert.equal(f.window.bastionPortalBridge.state().phase, "waiting");
  const button = f.nodes.find(node => node.textContent === "打开 Mac Bastion");
  assert.equal(button.disabled, false);
  f.client.showSSOTip = true; f.watches[0](true);
  assert.equal(f.client.showSSOTip, false);
  assert.equal(f.window.bastionPortalBridge.state().phase, "retry");
  button.click();
  assert.equal(f.window.location.href, "");
  assert.equal(f.window.bastionPortalBridge.state().phase, "requested");
  const first = await f.client.checkSSOTool();
  assert.equal(first.data.status, 0);
  assert.equal(button.disabled, false);
  assert.equal(f.window.bastionPortalBridge.takePendingURI(), "ssosecdb://OFFLINE-NONLIVE");
  assert.equal(f.window.bastionPortalBridge.takePendingURI(), "");
  f.setStatus(2);
  const second = await f.client.checkSSOTool();
  assert.equal(second.data.status, 2);
  assert.equal(button.disabled, true);
  assert.equal(f.window.bastionPortalBridge.state().phase, "reported");
  assert.equal(f.nodes.some(node => String(node.textContent).includes("OFFLINE-NONLIVE")), false);
  assert.equal(f.timers.size, 0);
});

test("database handoff selects the modern URI while other clients keep their version", () => {
  const f = fixture(); f.install();
  f.client.clientTool.startClient({ type: "rdp" }, true);
  f.client.clientTool.startClient({ type: "rdp" }, false);
  f.client.clientTool.startClient({ type: "db" }, false);
  assert.deepEqual(f.nodes.filter(node => node.tag === "iframe").map(node => node.getAttribute("src")),
    ["ssosecdb://OFFLINE-NONLIVE", "ssodb://OFFLINE-NONLIVE", undefined]);
  assert.equal(f.window.bastionPortalBridge.takePendingURI(), "ssosecdb://OFFLINE-NONLIVE");
  f.window.bastionPortalBridge.stop();
});

test("retry payload expires and stopping restores original methods", () => {
  const f = fixture(); const original = f.client.requestResourceLogin;
  f.install(); f.client.clientTool.startClient({ type: "db" });
  [...f.timers][0]();
  const button = f.nodes.find(node => node.textContent === "打开 Mac Bastion");
  assert.equal(button.disabled, true);
  button.click(); assert.equal(f.window.location.href, "");
  f.window.bastionPortalBridge.stop();
  assert.equal(f.client.requestResourceLogin, original);
  assert.equal(f.watches.length, 0);
  assert.equal(f.window.bastionPortalBridge, undefined);
});

test("browser dispatch encrypts to the pinned local app without placing the URI in a frame", async () => {
  const f = fixture();
  f.context.AbortController = AbortController;
  f.context.AbortSignal = AbortSignal;
  f.window.bastionSealEnvelope = async () => ({ publicKey: "PUBLIC", sealedBox: "ENCRYPTED" });
  let calls = 0;
  f.context.fetch = async (url, options) => {
    calls++;
    assert.equal(url, "http://127.0.0.1:12345/v1/sso");
    assert.equal(options.credentials, "omit");
    assert.equal(options.body.includes("OFFLINE-NONLIVE"), false);
    return { status: 202 };
  };
  f.install(); f.window.bastionPortalBridge.setTransport({ port: 12345, publicKey: "PUBLIC" });
  f.client.clientTool.startClient({ type: "db" });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(calls, 1);
  assert.equal(f.window.bastionPortalBridge.state().phase, "forwarded");
  assert.equal(f.nodes.filter(node => node.tag === "iframe").every(node => node.getAttribute("src") === undefined), true);
  f.window.bastionPortalBridge.stop();
});

test("stopping during encryption prevents a late network handoff", async () => {
  const f = fixture();
  let release, calls = 0;
  f.window.bastionSealEnvelope = () => new Promise(resolve => { release = resolve; });
  f.context.fetch = async () => { calls++; return { status: 202 }; };
  f.install(); f.window.bastionPortalBridge.setTransport({ port: 12345, publicKey: "PUBLIC" });
  f.client.clientTool.startClient({ type: "db" });
  f.window.bastionPortalBridge.stop();
  release({ publicKey: "PUBLIC", sealedBox: "ENCRYPTED" });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(calls, 0);
});

test("native messaging forwards a database launch without HTTP, navigation or a ticket iframe", async () => {
  const f = fixture();
  const payloads = [];
  f.window.bastionNativeTransport = { deliver: async payload => { payloads.push(payload); } };
  f.context.fetch = () => { throw new Error("Unexpected HTTP transport"); };
  f.install();
  f.client.clientTool.startClient({ type: "db" });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(payloads, ["ssosecdb://OFFLINE-NONLIVE"]);
  assert.equal(f.window.location.href, "");
  assert.equal(f.window.bastionPortalBridge.state().phase, "forwarded");
  assert.equal(f.nodes.filter(node => node.tag === "iframe").every(node => node.getAttribute("src") === undefined), true);
  f.window.bastionPortalBridge.stop();
});

test("batch deliveries keep resource identity and URI inside the encrypted payload", async () => {
  const f = fixture();
  const values = [];
  f.window.bastionSealEnvelope = async (_, value) => { values.push(JSON.parse(value)); return { publicKey: "PUBLIC", sealedBox: "ENCRYPTED" }; };
  f.context.fetch = async (_, options) => { assert.equal(options.body.includes("192.0.2.1"), false); return { status: 202 }; };
  f.install(); f.window.bastionPortalBridge.setTransport({ port: 12345, publicKey: "PUBLIC" });
  const resource = { id: 1, accountID: 2, name: "OFFLINE", accountName: "root", host: "192.0.2.1", port: 3306 };
  await f.window.bastionPortalBridge.deliverCatalog([resource]);
  assert.equal(await f.client.clientTool.startClient({ type: "db", bastionResource: resource }), true);
  assert.equal(values[0].kind, "mysql-catalog");
  assert.equal(values[1].kind, "mysql-session");
  assert.equal(values[1].resource.accountID, 2);
  assert.equal(values[1].uri, "ssosecdb://OFFLINE-NONLIVE");
  assert.equal(f.timers.size, 0);
  f.window.bastionPortalBridge.stop();
});
