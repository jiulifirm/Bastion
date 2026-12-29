import { NativeLink } from "./native-link.mjs";
import { ORIGINS, DEFAULT_GATEWAY, portalOrigin, contentSender, deliveryPayload } from "./protocol.mjs";

export function createBridge(browser) {
const chrome = browser;
const pages = new Map();
let commandBusy = false;
let restoring = false;
let latestState = { available: false, reason: "not-connected" };
let stateUpdates = Promise.resolve();
const native = new NativeLink(chrome.runtime, state => {
  latestState = state;
  stateUpdates = stateUpdates.then(() => stateChanged(state)).catch(() => {});
}, nativeCommand);

function supportsGateway(state, gateway) {
  return gateway === DEFAULT_GATEWAY || (Array.isArray(state.gateways) && state.gateways.includes(gateway));
}
function pageState(state, origin) {
  return { available: state.available && supportsGateway(state, new URL(origin).hostname),
    reason: state.reason, instance: state.instance };
}
async function portalTabs(origin) {
  const url = (origin ? [origin] : ORIGINS).map(value => `${value}/*`);
  return (await chrome.tabs.query({ url })).filter(tab => {
    const actual = portalOrigin(tab.url);
    return actual && (!origin || actual === origin);
  });
}
async function broadcast(state) {
  for (const tab of await portalTabs()) {
    void chrome.tabs.sendMessage(tab.id, { type: "native-state", state: pageState(state, portalOrigin(tab.url)) }).catch(() => {});
  }
  await chrome.action.setBadgeText({ text: state.available ? "" : "!" });
  if (!state.available) await chrome.action.setBadgeBackgroundColor({ color: "#b45309" });
  void chrome.runtime.sendMessage({ type: "popup-state", state }).catch(() => {});
}
async function stateChanged(state) {
  await broadcast(state);
  if (!state.available) return;
  const previous = await chrome.storage.local.get(["instance", "resourceKeys"]);
  const changed = previous.instance !== state.instance;
  if (changed) {
    await chrome.storage.local.set({ instance: state.instance });
    if (previous.instance && previous.resourceKeys?.length && !commandBusy) {
      restoring = true;
      try {
        for (const origin of ORIGINS) {
          const gateway = new URL(origin).hostname;
          const resourceKeys = previous.resourceKeys.filter(key => key.startsWith(gateway + "|"));
          if (resourceKeys.length && supportsGateway(state, gateway) && latestState.instance === state.instance) {
            // A lost web login requires user authentication. Restore each instance once.
            await pageCommand({ action: "connect", gateway, resourceKeys }).catch(() => {});
          }
        }
      }
      finally {
        restoring = false;
        if (latestState.instance === state.instance) await chrome.storage.local.set({ resourceKeys: latestState.resourceKeys });
      }
    }
  } else if (!restoring && state.reason === "connections") {
    await chrome.storage.local.set({ resourceKeys: state.resourceKeys });
  }
  if (state.resourceKeys.length && !restoring) await chrome.storage.local.set({ resourceKeys: state.resourceKeys });
}

async function pageCommand(command) {
  const gateway = command.gateway ?? DEFAULT_GATEWAY;
  const origin = ORIGINS.find(value => new URL(value).hostname === gateway);
  if (!origin || !supportsGateway(latestState, gateway)) return "needs-interaction";
  if (commandBusy) return "busy";
  commandBusy = true;
  try {
    let foregroundTab;
    if (command.foreground === true) {
      const visible = await chrome.tabs.query({ url: `${origin}/*`, active: true, lastFocusedWindow: true });
      foregroundTab = visible.find(tab => portalOrigin(tab.url) === origin) ||
        await chrome.tabs.create({ url: origin + "/", active: true });
      if (foregroundTab.discarded) pages.delete(foregroundTab.id);
      await chrome.tabs.update(foregroundTab.id, { active: true });
      if (Number.isInteger(foregroundTab.windowId)) await chrome.windows.update(foregroundTab.windowId, { focused: true });
    }
    let tabs = foregroundTab ? [foregroundTab] : await portalTabs(origin);
    if (!tabs.length) { await chrome.tabs.create({ url: origin + "/" }); tabs = await portalTabs(origin); }
    const needsLegacyMySQL = gateway === "bastion-internal.example.com" && (command.action === "connect" || command.connectMySQL === true);
    const ready = tab => {
      const page = pages.get(tab.id);
      return !tab.discarded && page?.origin === origin && (!needsLegacyMySQL || page.legacyMySQL);
    };
    const deadline = Date.now() + 15000;
    // A new tab may be absent from URL queries until its navigation commits.
    while (!tabs.some(ready) && Date.now() < deadline) {
      await new Promise(resolve => setTimeout(resolve, 200));
      tabs = (await portalTabs(origin)).filter(tab => !foregroundTab || tab.id === foregroundTab.id);
    }
    const ranked = tabs.filter(ready).sort((a, b) => Number(pages.get(b.id)?.loggedIn || false) - Number(pages.get(a.id)?.loggedIn || false) ||
      (b.lastAccessed || 0) - (a.lastAccessed || 0));
    const tab = ranked[0];
    if (!tab) return "needs-interaction";
    const result = await chrome.tabs.sendMessage(tab.id, { type: "portal-command", command: { ...command, gateway } });
    return ["ready", "needs-login", "logged-in", "partial", "needs-interaction", "busy"].includes(result?.status)
      ? result.status : "needs-interaction";
  } finally { commandBusy = false; }
}
async function nativeCommand(message) {
  if (!crypto.randomUUID || typeof message.id !== "string" || !["prepare", "connect", "login"].includes(message.action)) return;
  let outcome = "needs-interaction";
  try { outcome = await pageCommand(message); } catch { }
  native.result(message.id, outcome, message.gateway ?? DEFAULT_GATEWAY);
}

async function handle(message, sender) {
  if (message?.type === "popup-status" && sender.id === chrome.runtime.id && !sender.tab) {
    native.connect(true);
    return { ...latestState, pages: [...pages.values()].filter(page => page.loggedIn).length };
  }
  if (message?.type === "popup-launch" && sender.id === chrome.runtime.id && !sender.tab) {
    await native.launch(); return { ok: true };
  }
  if (message?.type === "popup-connect" && sender.id === chrome.runtime.id && !sender.tab) {
    await native.launch();
    return { status: await pageCommand({ action: "connect", gateway: message.gateway, foreground: true }) };
  }
  if (!contentSender(sender, chrome.runtime.id)) throw new Error("untrusted-page");
  const origin = portalOrigin(sender.url);
  const gateway = new URL(origin).hostname;
  if (message.type === "page-ready") {
    native.connect(true);
    pages.set(sender.tab.id, { origin, loggedIn: message.loggedIn === true, legacyMySQL: message.legacyMySQL === true });
    return { state: pageState(latestState, origin) };
  }
  if (message.type === "delivery" && deliveryPayload(message.payload, gateway)) {
    native.connect();
    const catalog = message.payload.startsWith("{") && JSON.parse(message.payload).kind === "mysql-catalog";
    if (!latestState.available) {
      if (catalog) throw new Error("app-unavailable");
      await native.launch();
    }
    if (!supportsGateway(latestState, gateway)) throw new Error("gateway-unavailable");
    await native.request("delivery", { payload: message.payload, gateway });
    return { ok: true };
  }
  throw new Error("invalid-message");
}
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  handle(message, sender).then(reply, () => reply({ ok: false, error: "communication-unavailable" }));
  return true;
});
chrome.tabs.onRemoved.addListener(id => pages.delete(id));

async function start(inject = false) {
  const tabs = await portalTabs();
  if (tabs.length) native.connect(true);
  if (inject) for (const tab of tabs) {
    try {
      await chrome.scripting.executeScript({ target: { tabId: tab.id }, world: "ISOLATED", files: ["content.js"] });
      await chrome.scripting.executeScript({ target: { tabId: tab.id }, world: "MAIN", files: ["portal-main.js"] });
    } catch { }
  }
}
chrome.runtime.onInstalled.addListener(() => { void start(true); });
chrome.runtime.onStartup.addListener(() => { void start(); });
return { native, handle, start, settled: () => stateUpdates };
}
if (typeof chrome !== "undefined") createBridge(chrome);
