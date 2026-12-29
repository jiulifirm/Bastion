import assert from "node:assert/strict";
import test from "node:test";
import { openPortal, run } from "./ego-login.mjs";

async function fixture({ ownership = "agentDelegatedToUser", tabs, mainClosed = false, denied = false,
  configuration, operation = "open", connectMySQL = true, needsLogin = false } = {}) {
  const calls = [];
  const portalPage = { label: "p1", waitForFunction: async () => {},
    evaluate: async fn => {
      calls.push("portal-evaluate");
      if (fn.name === "portalRequiresLogin") return needsLogin;
      if (fn.name === "loginFormState") return "logged-in";
      if (fn.name === "discoverMySQL") {
        calls.push("discover-mysql");
        return { resources: [{ id: 1, accountID: 101 }], blocked: 0 };
      }
      if (fn.name === "startMySQLResource") calls.push("start-mysql");
      return true;
    },
    cdp: async method => { calls.push(`portal-cdp:${method}`); },
    goto: async () => { calls.push("portal-goto"); } };
  const sshPage = { label: "p2",
    waitForFunction: async () => { throw new Error("SSH page must stay untouched"); },
    evaluate: async () => { throw new Error("SSH page must stay untouched"); } };
  const task = { spaceId: 42,
    tabs: async () => tabs ?? [{ label: "p1", url: "https://bastion.example.com/", page: portalPage }],
    page: label => label === "p1" ? portalPage : sshPage,
    newPage: async () => { calls.push("new-page"); return portalPage; },
    adopt: async page => page,
    handOff: async () => { calls.push("hand-off"); } };
  const blocked = { ...task, tabs: async () => { throw new Error("User control must be resumed explicitly"); } };
  const originals = Object.fromEntries(["listTaskSpaces", "taskSpace", "takeOverTaskSpace", "claimTaskSpace"]
    .map(key => [key, globalThis[key]]));
  globalThis.listTaskSpaces = async () => [{ id: 42, name: "Bastion · Mac", ownership,
    recentTabTitles: mainClosed ? ["OFFLINE SSH"] : ["云堡垒机-华为"] }];
  globalThis.taskSpace = async name => { calls.push(`task-space:${name}`); return ownership === "agent" ? task : blocked; };
  globalThis.takeOverTaskSpace = async id => {
    calls.push(`take-over:${id}`);
    if (denied) throw new Error("User has control");
    return task;
  };
  globalThis.claimTaskSpace = async id => { calls.push(`claim:${id}`); return task; };
  try { return { calls, result: operation === "open" ? await openPortal(configuration) :
    await run("OFFLINE-UNUSED-SOCKET", false, configuration, connectMySQL) }; }
  finally {
    for (const [key, value] of Object.entries(originals)) {
      if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    }
  }
}

test("an explicit reopen resumes the handed-off Bastion space", async () => {
  const { calls, result } = await fixture();
  assert.deepEqual(result, { status: "ready" });
  assert.ok(calls.includes("take-over:42"));
  assert.equal(calls.at(-1), "hand-off");
});

test("an SSH page on the same gateway does not become a duplicate portal", async () => {
  const { calls, result } = await fixture({ ownership: "agent", tabs: [
    { label: "p1", url: "https://bastion.example.com/" },
    { label: "p2", url: "https://bastion.example.com/proxy/ssh?session=OFFLINE-NONLIVE" },
  ] });
  assert.deepEqual(result, { status: "ready" });
  assert.ok(calls.includes("portal-evaluate"));
});

test("closing the portal reuses its named space and opens one replacement page", async () => {
  const { calls, result } = await fixture({ mainClosed: true, tabs: [
    { label: "p2", url: "https://bastion.example.com/proxy/ssh?session=OFFLINE-NONLIVE" },
  ] });
  assert.deepEqual(result, { status: "ready" });
  assert.ok(calls.includes("take-over:42"));
  assert.equal(calls.filter(call => call === "new-page").length, 1);
  assert.equal(calls.filter(call => call.startsWith("task-space:")).length, 0);
});

test("denied browser control stops once without claiming or opening another space", async () => {
  const { calls, result } = await fixture({ denied: true });
  assert.deepEqual(result, { status: "needs-interaction" });
  assert.deepEqual(calls, ["take-over:42"]);
});

test("opening a configured portal focuses its tab without discovering or refreshing MySQL", async () => {
  const { calls, result } = await fixture({ configuration: { offline: true }, tabs: [
    { label: "p1", url: "https://bastion.example.com/" },
    { label: "p2", url: "https://bastion.example.com/proxy/ssh?session=OFFLINE-NONLIVE", active: true },
  ] });
  assert.deepEqual(result, { status: "ready" });
  assert.equal(calls.filter(call => call === "portal-cdp:Page.bringToFront").length, 1);
  assert.ok(!calls.includes("discover-mysql"));
  assert.ok(!calls.includes("start-mysql"));
  assert.equal(calls.at(-1), "hand-off");
});

test("automatic login for opening the page leaves existing database sessions alone", async () => {
  const { calls, result } = await fixture({ operation: "login", connectMySQL: false, configuration: { offline: true } });
  assert.deepEqual(result, { status: "logged-in" });
  assert.ok(calls.includes("portal-cdp:Page.bringToFront"));
  assert.ok(!calls.includes("discover-mysql"));
  assert.ok(!calls.includes("start-mysql"));
});

test("opening a logged-out page reports login separately and starts no database sessions", async () => {
  const { calls, result } = await fixture({ configuration: { offline: true }, needsLogin: true });
  assert.deepEqual(result, { status: "needs-login" });
  assert.ok(calls.includes("portal-cdp:Page.bringToFront"));
  assert.ok(!calls.includes("discover-mysql"));
  assert.ok(!calls.includes("start-mysql"));
});

test("an explicit MySQL connection still discovers and starts the catalog", async () => {
  const { calls, result } = await fixture({ operation: "login", configuration: { offline: true } });
  assert.deepEqual(result, { status: "logged-in" });
  assert.equal(calls.filter(call => call === "discover-mysql").length, 1);
  assert.equal(calls.filter(call => call === "start-mysql").length, 1);
});
