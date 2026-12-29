import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { contentSender, deliveryPayload, portalURL } from "./extension/protocol.mjs";
import { NativeLink } from "./extension/native-link.mjs";
import { createBridge } from "./extension/service-worker.mjs";
import { installPortalExtension } from "./extension/page-entry.mjs";

function event() {
  const listeners = [];
  return { addListener: fn => listeners.push(fn), emit: value => listeners.forEach(fn => fn(value)) };
}

test("reloading the isolated adapter replaces its listeners and never duplicates a delivery", async () => {
  const source = readFileSync(new URL("./extension/content.js", import.meta.url), "utf8");
  const listeners = new Set(), runtimeListeners = new Set();
  let deliveries = 0;
  const window = { postMessage() {}, addEventListener: (_, fn) => listeners.add(fn),
    removeEventListener: (_, fn) => listeners.delete(fn) };
  window.top = window;
  const chrome = { runtime: { id: "OFFLINE", onMessage: { addListener: fn => runtimeListeners.add(fn),
    removeListener: fn => runtimeListeners.delete(fn) }, sendMessage: async () => { deliveries++; return { ok: true }; } } };
  const context = { window, chrome, location: { origin: "https://bastion.example.com", pathname: "/" },
    TextEncoder, crypto, setTimeout, clearTimeout };
  runInNewContext(source, context); runInNewContext(source, context);
  assert.equal(listeners.size, 1); assert.equal(runtimeListeners.size, 1);
  await [...listeners][0]({ source: window, origin: context.location.origin,
    data: { source: "bastion-page", type: "delivery", id: "OFFLINE", payload: "ssosecdb://OFFLINE" } });
  assert.equal(deliveries, 1);
  window.__bastionExtensionContent.stop();
  assert.equal(listeners.size, 0); assert.equal(runtimeListeners.size, 0);
});
const sender = { id: "OFFLINE-EXTENSION", frameId: 0, url: "https://bastion.example.com/#/desktop",
  tab: { id: 1, url: "https://bastion.example.com/#/desktop" } };
const publicKey = "bastion.example.com|mysql:1:2:192.0.2.1:3306";
const privateKey = "bastion-internal.example.com|mysql:1:2:192.0.2.1:3306";
const privateTab = { id: 2, url: "https://bastion-internal.example.com/#/desktop" };
const privateSender = { ...sender, url: privateTab.url, tab: privateTab };
function fixture(storage = {}) {
  const sent = [], commands = [], writes = [], focused = [];
  const port = { onMessage: event(), onDisconnect: event(),
    postMessage: value => sent.push(value), disconnect: () => {} };
  let connected = 0;
  const chrome = {
    runtime: { id: sender.id, onMessage: event(), onInstalled: event(), onStartup: event(),
      sendMessage: async () => {}, connectNative: () => { connected++; return port; } },
    tabs: { query: async () => [{ ...sender.tab, windowId: 10, lastAccessed: 1, active: true }], onRemoved: event(), create: async () => {},
      update: async (id, value) => { focused.push({ tab: id, ...value }); },
      sendMessage: async (_, value) => {
        if (value.type === "portal-command") {
          commands.push(value.command);
          port.onMessage.emit({ type: "state", available: true, instance: "NEW", resourceKeys: [publicKey], reason: "connections" });
          return { status: "logged-in" };
        }
      } },
    action: { setBadgeText: async () => {}, setBadgeBackgroundColor: async () => {} },
    windows: { update: async (id, value) => { focused.push({ window: id, ...value }); } },
    storage: { local: { get: async () => structuredClone(storage), set: async value => {
      writes.push(value); Object.assign(storage, value);
    } } },
    scripting: { executeScript: async () => {} },
  };
  return { chrome, port, sent, commands, writes, focused, storage, connected: () => connected };
}

test("an explicit login uses the visible portal instead of an older background session", async () => {
  const f = fixture();
  const foreground = { id: 2, windowId: 10, url: "https://bastion.example.com/#/login", active: true, lastAccessed: 20 };
  f.chrome.tabs.query = async query => query.lastFocusedWindow ? [foreground] : [{ ...sender.tab, lastAccessed: 1 }, foreground];
  const targets = [];
  f.chrome.tabs.sendMessage = async (id, value) => {
    if (value.type === "portal-command") { targets.push(id); return { status: "needs-login" }; }
  };
  const bridge = createBridge(f.chrome);
  await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
  await bridge.handle({ type: "page-ready", loggedIn: false }, { ...sender, url: foreground.url, tab: foreground });
  f.port.onMessage.emit({ type: "command", id: "OFFLINE", action: "prepare", foreground: true });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(targets, [2]);
  assert.deepEqual(f.focused, [{ tab: 2, active: true }, { window: 10, focused: true }]);
  bridge.native.stop();
});

test("an explicit login opens a visible portal when another website is in front", async () => {
  const f = fixture(), targets = [], opened = [];
  const visible = { id: 2, windowId: 10, url: "https://bastion.example.com/", active: true };
  f.chrome.tabs.query = async query => query.lastFocusedWindow ? [] : [sender.tab, visible];
  const bridge = createBridge(f.chrome);
  f.chrome.tabs.create = async options => {
    opened.push(options);
    await bridge.handle({ type: "page-ready", loggedIn: false }, { ...sender, url: visible.url, tab: visible });
    return visible;
  };
  f.chrome.tabs.sendMessage = async (id, value) => {
    if (value.type === "portal-command") { targets.push(id); return { status: "needs-login" }; }
  };
  await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
  f.port.onMessage.emit({ type: "command", id: "OFFLINE", action: "prepare", foreground: true });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(opened, [{ url: "https://bastion.example.com/", active: true }]);
  assert.deepEqual(targets, [2]);
  bridge.native.stop();
});

test("a new portal waits for navigation even when its tab is temporarily missing from URL queries", { timeout: 3000 }, async () => {
  const f = fixture(), targets = [];
  const visible = { id: 2, windowId: 10, url: "https://bastion.example.com/", active: true };
  let queries = 0, completed;
  const result = new Promise(resolve => { completed = resolve; });
  const bridge = createBridge(f.chrome);
  f.chrome.tabs.create = async () => ({ id: visible.id, windowId: visible.windowId, pendingUrl: visible.url });
  f.chrome.tabs.query = async query => {
    if (query.lastFocusedWindow) return [];
    if (++queries === 1) return [sender.tab];
    await bridge.handle({ type: "page-ready", loggedIn: false }, { ...sender, url: visible.url, tab: visible });
    return [sender.tab, visible];
  };
  f.chrome.tabs.sendMessage = async (id, value) => {
    if (value.type === "portal-command") { targets.push(id); return { status: "needs-login" }; }
  };
  f.port.postMessage = value => { if (value.type === "result") completed(value.outcome); };
  await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
  f.port.onMessage.emit({ type: "command", id: "OFFLINE", action: "prepare", foreground: true });
  try {
    assert.equal(await result, "needs-login");
    assert.deepEqual(targets, [2]);
    assert.equal(queries, 2);
  } finally { bridge.native.stop(); }
});

test("extension routing rejects foreign origins, subframes and forged extension senders", async () => {
  for (const url of ["http://bastion.example.com/", "https://bastion.example.com:8443/", "https://example.com/", "https://bastion.example.com/proxy/ssh"]) {
    assert.equal(portalURL(url), false);
    assert.equal(contentSender({ ...sender, url }, sender.id), false);
  }
  assert.equal(contentSender({ ...sender, frameId: 1 }, sender.id), false);
  assert.equal(contentSender({ ...sender, id: "OTHER" }, sender.id), false);
  assert.equal(contentSender({ ...privateSender, tab: sender.tab }, sender.id), false);
  const f = fixture(), bridge = createBridge(f.chrome);
  await assert.rejects(bridge.handle({ type: "delivery", payload: "ssosecdb://OFFLINE" }, { ...sender, url: "https://example.com/" }), /untrusted-page/);
  await assert.rejects(bridge.handle({ type: "launch" }, sender), /invalid-message/);
  assert.equal(f.connected(), 0);
  bridge.native.stop();
});

test("private deliveries require a compatible native app and use the actual sender gateway", async () => {
  const f = fixture(), bridge = createBridge(f.chrome);
  await bridge.handle({ type: "page-ready", loggedIn: true }, privateSender);
  const delivery = { type: "delivery", gateway: "bastion.example.com", payload: '{"kind":"mysql-catalog","resources":[]}' };
  try {
    f.port.onMessage.emit({ type: "state", available: true, instance: "OLD", resourceKeys: [] });
    await assert.rejects(bridge.handle(delivery, privateSender), /gateway-unavailable/);
    assert.equal(f.sent.length, 0);
    f.port.onMessage.emit({ type: "state", available: true, instance: "NEW", resourceKeys: [], gateways: ["bastion.example.com", "bastion-internal.example.com"] });
    const sent = bridge.handle(delivery, privateSender);
    assert.equal(f.sent[0].gateway, "bastion-internal.example.com");
    f.port.onMessage.emit({ type: "response", id: f.sent[0].id, ok: true });
    assert.deepEqual(await sent, { ok: true });
  } finally { bridge.native.stop(); }
});

test("a private login uses only the private portal even when the public portal is active", async () => {
  const f = fixture(), bridge = createBridge(f.chrome), targets = [];
  f.chrome.tabs.query = async () => [{ ...sender.tab, active: true }, privateTab];
  f.chrome.tabs.sendMessage = async (id, message) => {
    if (message.type !== "portal-command") return;
    targets.push({ id, gateway: message.command.gateway });
    return { status: "logged-in" };
  };
  try {
    await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
    await bridge.handle({ type: "page-ready", loggedIn: false }, privateSender);
    f.port.onMessage.emit({ type: "state", available: true, instance: "NEW", resourceKeys: [], gateways: ["bastion.example.com", "bastion-internal.example.com"] });
    await bridge.settled();
    f.port.onMessage.emit({ type: "command", id: "OFFLINE", action: "login", gateway: "bastion-internal.example.com", login: "NONLIVE", foreground: true });
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(targets, [{ id: 2, gateway: "bastion-internal.example.com" }]);
    assert.deepEqual(f.sent.at(-1), { type: "result", id: "OFFLINE", outcome: "logged-in", gateway: "bastion-internal.example.com" });
  } finally { bridge.native.stop(); }
});

test("private database commands skip a newer tab without the legacy adapter", async () => {
  const f = fixture(), bridge = createBridge(f.chrome), targets = [];
  const staleTab = { ...privateTab, id: 3, lastAccessed: 20 };
  f.chrome.tabs.query = async () => [staleTab, privateTab];
  f.chrome.tabs.sendMessage = async (id, message) => {
    if (message.type !== "portal-command") return;
    targets.push(id);
    return { status: "logged-in" };
  };
  try {
    await bridge.handle({ type: "page-ready", loggedIn: true }, { ...privateSender, tab: staleTab });
    await bridge.handle({ type: "page-ready", loggedIn: true, legacyMySQL: true }, privateSender);
    f.port.onMessage.emit({ type: "state", available: true, instance: "NEW", resourceKeys: [], gateways: ["bastion-internal.example.com"] });
    await bridge.settled();
    f.port.onMessage.emit({ type: "command", id: "OFFLINE", action: "connect", gateway: "bastion-internal.example.com" });
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(targets, [2]);
  } finally { bridge.native.stop(); }
});

test("ordinary page reloads reconnect the adapter without requesting database sessions", async () => {
  const f = fixture({ instance: "NEW", resourceKeys: [publicKey] });
  const bridge = createBridge(f.chrome);
  await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
  f.port.onMessage.emit({ type: "state", available: true, instance: "NEW", resourceKeys: [publicKey], reason: "connected" });
  await bridge.settled();
  await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
  assert.equal(f.connected(), 1);
  assert.equal(f.commands.length, 0);
  assert.equal(f.sent.length, 0);
  assert.equal(f.focused.length, 0);
  bridge.native.stop();
});

test("app replacement restores only previous resource identities once and stores no credentials", async () => {
  const f = fixture({ instance: "OLD", resourceKeys: [publicKey, privateKey] });
  const bridge = createBridge(f.chrome);
  f.chrome.tabs.query = async () => [sender.tab, privateTab];
  const restored = [];
  f.chrome.tabs.sendMessage = async (id, message) => {
    if (message.type !== "portal-command") return;
    f.commands.push(message.command);
    assert.equal(id, message.command.gateway === "bastion-internal.example.com" ? 2 : 1);
    restored.push(...message.command.resourceKeys);
    f.port.onMessage.emit({ type: "state", available: true, instance: "NEW", resourceKeys: [...restored],
      gateways: ["bastion.example.com", "bastion-internal.example.com"], reason: "connections" });
    return { status: "logged-in" };
  };
  await bridge.handle({ type: "page-ready", loggedIn: true }, sender);
  await bridge.handle({ type: "page-ready", loggedIn: true, legacyMySQL: true }, privateSender);
  const state = { type: "state", available: true, instance: "NEW", resourceKeys: [],
    gateways: ["bastion.example.com", "bastion-internal.example.com"], reason: "connected" };
  f.port.onMessage.emit(state);
  f.port.onMessage.emit(state);
  await bridge.settled();
  assert.equal(f.commands.length, 2);
  assert.ok(f.commands.every(command => command.action === "connect"));
  assert.deepEqual(f.commands.map(command => command.resourceKeys), [[publicKey], [privateKey]]);
  assert.equal(f.storage.instance, "NEW");
  assert.deepEqual(f.storage.resourceKeys, [publicKey, privateKey]);
  assert.equal(f.focused.length, 0);
  for (const write of f.writes) assert.ok(Object.keys(write).every(key => ["instance", "resourceKeys"].includes(key)));
  bridge.native.stop();
});

test("catalog discovery does not launch an app, and native disconnect does not replay a delivery", async () => {
  const f = fixture(), bridge = createBridge(f.chrome);
  await assert.rejects(bridge.handle({ type: "delivery", payload: '{"kind":"mysql-catalog","resources":[]}' }, sender), /app-unavailable/);
  assert.equal(f.sent.length, 0);
  const delivery = bridge.native.request("delivery", { payload: "ssosecdb://OFFLINE-NONLIVE" });
  assert.equal(f.sent.length, 1);
  f.port.onDisconnect.emit();
  await assert.rejects(delivery, /disconnected/);
  assert.equal(f.sent.length, 1);
  bridge.native.stop();
  assert.equal(deliveryPayload("ssosecdb://OFFLINE-NONLIVE"), true);
  assert.equal(deliveryPayload("https://example.com/"), false);
  assert.equal(deliveryPayload("x".repeat(65537)), false);
});

test("the legacy encrypted payload is accepted only for the private sender gateway", () => {
  const session = { kind: "mysql-session", resource: { accountID: 1 }, encryptedDB: "A".repeat(32) };
  assert.equal(deliveryPayload(JSON.stringify(session), "bastion-internal.example.com"), true);
  assert.equal(deliveryPayload(JSON.stringify(session), "bastion.example.com"), false);
  assert.equal(deliveryPayload(JSON.stringify({ ...session, uri: "ssosecdb://OFFLINE" }), "bastion-internal.example.com"), false);
  assert.equal(deliveryPayload("ssodb://OFFLINE", "bastion-internal.example.com"), false);
});

test("document startup installs once, publishes only metadata and restores on a new page", async () => {
  let installations = 0, catalogs = 0, sessions = 0;
  const listeners = new Map(), timers = new Set();
  const window = { postMessage() {}, addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: (name, fn) => { if (listeners.get(name) === fn) listeners.delete(name); } };
  window.top = window;
  const root = {}, document = { querySelector: () => ({ __vue__: root }), querySelectorAll: () => [], body: { innerText: "桌面 运维" } };
  const observer = { observe() {}, disconnect() {} };
  const dependencies = {
    installBridge: () => { installations++; window.bastionPortalBridge = { deliverCatalog: async () => { catalogs++; }, stop: () => { delete window.bastionPortalBridge; } }; },
    loginFormState: () => "logged-in", submitLogin: () => { throw new Error("No login authorized"); },
    discoverMySQL: async () => ({ resources: [] }), connectAllMySQL: async () => { sessions++; },
  };
  const context = { window, document, dependencies, location: { origin: "https://bastion.example.com", pathname: "/" },
    crypto, MutationObserver: function () { return observer; },
    setTimeout: fn => { timers.add(fn); return fn; }, clearTimeout: fn => timers.delete(fn), setInterval: () => 1, clearInterval() {} };
  const install = () => runInNewContext(`(${installPortalExtension.toString()})(dependencies)`, context);
  install();
  assert.equal(window.bastionExtension.state().installed, true);
  assert.equal(installations, 1);
  assert.equal(catalogs, 0);
  listeners.get("message")({ source: window, origin: context.location.origin,
    data: { source: "bastion-extension", type: "native-state", state: { available: true, instance: "NEW" } } });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(catalogs, 1);
  assert.equal(sessions, 0);
  install();
  assert.equal(installations, 2);
  assert.equal(sessions, 0);
  window.bastionExtension.stop();
});
