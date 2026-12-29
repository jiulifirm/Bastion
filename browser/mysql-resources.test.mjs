import assert from "node:assert/strict";
import { runInNewContext } from "node:vm";
import test from "node:test";
import { discoverMySQL, startMySQLResource, connectAllMySQL } from "./mysql-resources.mjs";

function fixture(pages) {
  const requests = [];
  const host = { $options: { name: "host-operation" }, REQUEST: { EXTRA_PARAMS: {} }, $children: [],
    requestOriginYabList: async (_, options) => { requests.push(options.data); return pages[options.data.page - 1]; } };
  const root = { $options: { name: "app" }, $children: [host] };
  const context = { location: { origin: "https://bastion.example.com" }, window: {},
    document: { querySelector: () => ({ __vue__: root }) } };
  return { context, host, root, requests,
    discover: () => runInNewContext(`(${discoverMySQL.toString()})()`, context) };
}
const resource = (id, name = "OFFLINE MySQL") => ({ id, name, address: `192.0.2.${id}`, port: 3306, protocol: 8,
  accounts: [{ id: 100 + id, name: "root", loginType: 1, doubleAuth: 0 }] });

test("app restoration only requests previously connected resources while publishing the complete catalog", async () => {
  const resources = [1, 2].map(id => ({ id, accountID: 100 + id, host: `192.0.2.${id}`, port: 3306 }));
  const started = [], catalogs = [];
  const page = { evaluate: async (fn, argument) => {
    if (fn === discoverMySQL) return { resources, blocked: 0 };
    if (fn === startMySQLResource) { started.push(argument.id); return true; }
    catalogs.push(argument);
  } };
  const result = await connectAllMySQL(page, ["bastion.example.com|mysql:2:102:192.0.2.2:3306"]);
  assert.deepEqual(started, [2]);
  assert.deepEqual(catalogs, [resources]);
  assert.deepEqual(result, { total: 1, accepted: 1, blocked: 0 });
});

test("MySQL discovery follows pagination and protocol, including a resource without MySQL in its name", async () => {
  const first = resource(1), second = resource(2, "rds-OFFLINE");
  const f = fixture([{ code: 0, data: { total: 3, rows: [first, { ...resource(3), protocol: 1 }] } },
    { code: 0, data: { total: 3, rows: [second] } }]);
  const result = await f.discover();
  assert.deepEqual(Array.from(result.resources, r => r.id), [1, 2]);
  assert.equal(result.resources[1].accountID, 102);
  assert.equal(result.resources[1].name, "rds-OFFLINE");
  assert.equal(f.requests.length, 2);
  assert.equal(f.requests[1].page, 2);
});

test("discovery skips accounts requiring manual credentials, extra authentication, or an ambiguous choice", async () => {
  const manual = resource(1); manual.accounts[0].loginType = 2;
  const extra = resource(2); extra.accounts[0].doubleAuth = 1;
  const ambiguous = resource(3); ambiguous.accounts.push({ ...ambiguous.accounts[0], id: 999 });
  const f = fixture([{ code: 0, data: { total: 3, rows: [manual, extra, ambiguous] } }]);
  const result = await f.discover();
  assert.equal(result.resources.length, 0);
  assert.equal(result.blocked, 3);
  await assert.rejects(fixture([{ code: 7, data: {} }]).discover(), /Catalog rejected/);
});

test("a resource requests its selected account once and never returns database credentials", async () => {
  const f = fixture([]);
  let requested = 0, forwarded = 0;
  f.context.window.bastionPortalBridge = {};
  const login = { $options: { name: "resource-login" }, $children: [],
    requestResourceLogin: async (url, data) => {
      requested++; assert.equal(url, "/3.0/hostOpsService/loginResource"); assert.equal(data.ids[0], 101);
      return { code: 0, data: { db: "OFFLINE-ENCRYPTED", ids: ["OFFLINE-TICKET"] } };
    }, checkSSOTool: async (_, data) => {
      assert.equal(data.sessionId, "OFFLINE-TICKET");
      return { code: 0, data: { status: 2 } };
    }, clientTool: { getClientInfo: () => ({ type: "db", isClient: true, value: "OFFLINE-ENCRYPTED" }),
      startClient: async info => { forwarded++; assert.equal(info.bastionResource.id, 1); return true; } } };
  f.root.$children.push(login);
  const value = { id: 1, accountID: 101, name: "OFFLINE", accountName: "root", host: "192.0.2.1", port: 3306 };
  f.context.resource = value;
  const result = await runInNewContext(`(${startMySQLResource.toString()})(resource)`, f.context);
  assert.equal(result, true); assert.equal(requested, 1); assert.equal(forwarded, 1);
  login.requestResourceLogin = async () => { requested++; return { code: 9 }; };
  assert.equal(await runInNewContext(`(${startMySQLResource.toString()})(resource)`, f.context), false);
  assert.equal(requested, 2); assert.equal(forwarded, 1);
});

test("private MySQL hands off the encrypted API response without a vendor clientTool", async () => {
  const f = fixture([]);
  f.context.location.origin = "https://bastion-internal.example.com";
  f.context.resource = { id: 1, accountID: 101, name: "OFFLINE", accountName: "root", host: "192.0.2.1", port: 3306 };
  const events = [];
  f.context.window.bastionPortalBridge = {
    async deliverPrivateMySQL(resource, encryptedDB) {
      assert.equal(resource, f.context.resource);
      assert.equal(encryptedDB, "OFFLINE-ENCRYPTED");
      events.push("deliver");
    },
  };
  const login = { $options: { name: "resource-login" }, $children: [],
    requestResourceLogin: async (_, data) => {
      assert.equal(data.ids[0], 101);
      events.push("request");
      return { code: 0, data: { db: "OFFLINE-ENCRYPTED", ids: ["OFFLINE-TICKET"] } };
    },
    checkSSOTool: async (_, data) => {
      assert.equal(data.sessionId, "OFFLINE-TICKET");
      events.push("confirm");
      return { code: 0, data: { status: 2 } };
    },
  };
  f.root.$children.push(login);
  assert.equal(await runInNewContext(`(${startMySQLResource.toString()})(resource)`, f.context), true);
  assert.deepEqual(events, ["request", "deliver", "confirm"]);
});
