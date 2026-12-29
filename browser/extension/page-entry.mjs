// Bundled as a MAIN-world content script. Runtime APIs stay in the isolated content script.
export function installPortalExtension({ installBridge, loginFormState, submitLogin, discoverMySQL, connectAllMySQL }) {
  if (!["https://bastion.example.com", "https://bastion-internal.example.com"].includes(location.origin) ||
      !["/", "/index.html"].includes(location.pathname) || window.top !== window) return;
  const gateway = location.origin.slice("https://".length);
  window.bastionExtension?.stop();
  const waiting = new Map();
  let running = true, installed = false, busy = false, previousLogin;
  let nativeState = { available: false }, catalogInstance, catalogBusy = false, timer, root;
  const post = message => window.postMessage({ source: "bastion-page", ...message }, location.origin);
  const visible = node => !!(node.offsetWidth || node.offsetHeight || node.getClientRects().length);
  function loggedIn() {
    return ![...document.querySelectorAll("input[type=password]")].some(visible) &&
      /桌面|运维|个人中心/.test(document.body?.innerText || "");
  }
  window.bastionNativeTransport = Object.freeze({
    deliver(payload) {
      if (!running) return Promise.reject(new Error("Extension stopped"));
      if (waiting.size >= 4) return Promise.reject(new Error("Native delivery busy"));
      const id = crypto.randomUUID();
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => { waiting.delete(id); reject(new Error("Native delivery timeout")); }, 20000);
        waiting.set(id, { resolve, reject, timer });
        post({ type: "delivery", id, payload });
      });
    },
  });
  async function catalog() {
    if (!installed || busy || catalogBusy || !nativeState.available || !loggedIn() || catalogInstance === nativeState.instance) return;
    catalogBusy = true;
    try {
      const result = await discoverMySQL();
      await window.bastionPortalBridge.deliverCatalog(result.resources);
      catalogInstance = nativeState.instance;
    } catch { } finally { catalogBusy = false; }
  }
  function notify() {
    if (!running) return;
    const current = document.querySelector("#app")?.__vue__;
    if (current && current !== root) {
      try { window.bastionPortalBridge?.stop(); installBridge(); root = current; installed = true; }
      catch { installed = false; }
    }
    const state = loggedIn();
    if (installed && state !== previousLogin) {
      previousLogin = state;
      post({ type: "page-ready", loggedIn: state,
        legacyMySQL: gateway === "bastion-internal.example.com" && typeof window.bastionPortalBridge?.deliverPrivateMySQL === "function" });
    }
    void catalog();
  }
  async function waitFor(test, milliseconds) {
    const until = Date.now() + milliseconds;
    while (running && Date.now() < until) {
      if (test()) return true;
      await new Promise(resolve => setTimeout(resolve, 200));
    }
    return false;
  }
  async function command(value) {
    if ((value?.gateway ?? "bastion.example.com") !== gateway) return "needs-interaction";
    if (busy) return "busy";
    busy = true;
    try {
      if (!await waitFor(() => { notify(); return installed; }, 15000)) return "needs-interaction";
      if (value.action === "prepare") return loggedIn() ? "ready" : "needs-login";
      if (value.action === "login" && !loggedIn()) {
        let payload;
        try {
          payload = JSON.parse(value.login);
          for (let attempt = 0; attempt < 20; attempt++) {
            const state = loginFormState(payload.requiresTotp);
            if (state === "ready") break;
            if (!["tab-selected", "not-ready"].includes(state)) return "needs-interaction";
            await new Promise(resolve => setTimeout(resolve, 200));
          }
          if (submitLogin(payload) !== "submitted") return "needs-interaction";
        } finally { payload = undefined; value.login = undefined; }
        if (!await waitFor(loggedIn, 15000)) return "needs-interaction";
      }
      if (!loggedIn()) return "needs-login";
      if (value.action === "connect" || value.connectMySQL === true) {
        const page = { evaluate: (fn, argument) => fn(argument) };
        const result = await connectAllMySQL(page, value.resourceKeys, gateway);
        catalogInstance = nativeState.instance;
        return result.accepted < result.total || result.blocked ? "partial" : "logged-in";
      }
      return "logged-in";
    } catch { return "needs-interaction"; }
    finally { busy = false; notify(); }
  }
  const receive = event => {
    if (!running || event.source !== window || event.origin !== location.origin || event.data?.source !== "bastion-extension") return;
    const value = event.data;
    if (value.type === "response" && waiting.has(value.id)) {
      const item = waiting.get(value.id); waiting.delete(value.id); clearTimeout(item.timer);
      if (value.ok === true) item.resolve(); else item.reject(new Error("Native delivery failed"));
    } else if (value.type === "native-state") {
      nativeState = value.state || { available: false }; void catalog();
    } else if (value.type === "command" && typeof value.id === "string") {
      void command(value.command).then(status => post({ type: "result", id: value.id, status }));
    } else if (value.type === "content-ready") {
      previousLogin = undefined; notify();
    }
  };
  window.addEventListener("message", receive);
  const observer = new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(notify, 100); });
  observer.observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["class", "style"] });
  // Vue may attach its instance after the final DOM mutation; readiness retries are bounded.
  let checks = 0;
  const readiness = setInterval(() => { notify(); if (installed || ++checks >= 150) clearInterval(readiness); }, 200);
  window.bastionExtension = Object.freeze({
    state: () => ({ version: 1, installed, connected: nativeState.available === true, loggedIn: loggedIn() }),
    stop() {
      running = false; observer.disconnect(); clearTimeout(timer); clearInterval(readiness);
      window.removeEventListener("message", receive);
      for (const item of waiting.values()) { clearTimeout(item.timer); item.reject(new Error("Extension stopped")); }
      waiting.clear(); window.bastionPortalBridge?.stop();
    },
  });
  notify();
}
