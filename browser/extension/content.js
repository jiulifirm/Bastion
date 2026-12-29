(() => {
  "use strict";
  if (!["https://bastion.example.com", "https://bastion-internal.example.com"].includes(location.origin) ||
      !["/", "/index.html"].includes(location.pathname) || window.top !== window) return;
  const gateway = location.origin.slice("https://".length);
  window.__bastionExtensionContent?.stop();
  const pending = new Map();
  let deliveries = 0;
  const send = value => window.postMessage({ source: "bastion-extension", ...value }, location.origin);
  const receive = async event => {
    if (event.source !== window || event.origin !== location.origin || event.data?.source !== "bastion-page") return;
    const message = event.data;
    if (message.type === "result" && pending.has(message.id)) {
      const item = pending.get(message.id); pending.delete(message.id); clearTimeout(item.timer);
      item.reply({ status: message.status });
    } else if (message.type === "delivery" && typeof message.id === "string" && typeof message.payload === "string" &&
               new TextEncoder().encode(message.payload).length <= 65536) {
      if (deliveries >= 4) { send({ type: "response", id: message.id, ok: false }); return; }
      deliveries++;
      try {
        const result = await chrome.runtime.sendMessage({ type: "delivery", payload: message.payload });
        send({ type: "response", id: message.id, ok: result?.ok === true });
      } catch { send({ type: "response", id: message.id, ok: false }); }
      finally { deliveries--; }
    } else if (message.type === "page-ready") {
      try {
        const result = await chrome.runtime.sendMessage({ type: "page-ready", loggedIn: message.loggedIn === true,
          legacyMySQL: message.legacyMySQL === true });
        if (result?.state) send({ type: "native-state", state: result.state });
      } catch { send({ type: "native-state", state: { available: false } }); }
    }
  };
  const runtimeMessage = (message, sender, reply) => {
    if (sender.id !== chrome.runtime.id) return;
    if (message.type === "native-state") { send(message); return; }
    if (message.type !== "portal-command") return;
    if ((message.command?.gateway ?? "bastion.example.com") !== gateway) {
      reply({ status: "needs-interaction" });
      return;
    }
    const id = crypto.randomUUID();
    const timer = setTimeout(() => {
      pending.delete(id); reply({ status: "needs-interaction" });
    }, 175000);
    pending.set(id, { timer, reply });
    send({ type: "command", id, command: message.command });
    return true;
  };
  window.addEventListener("message", receive);
  chrome.runtime.onMessage.addListener(runtimeMessage);
  window.__bastionExtensionContent = {
    stop() {
      window.removeEventListener("message", receive);
      chrome.runtime.onMessage.removeListener(runtimeMessage);
      for (const item of pending.values()) { clearTimeout(item.timer); item.reply({ status: "needs-interaction" }); }
      pending.clear();
    },
  };
  send({ type: "content-ready" });
})();
