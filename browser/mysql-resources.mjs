// Runs in the authenticated portal and returns only resource metadata, never credentials.
export async function discoverMySQL() {
  if (!["https://bastion.example.com", "https://bastion-internal.example.com"].includes(location.origin)) throw new Error("Unsupported portal");
  let host;
  const walk = vm => {
    if (vm.$options.name === "host-operation" && !vm.REQUEST?.EXTRA_PARAMS?.top) host = vm;
    (vm.$children || []).forEach(walk);
  };
  const root = document.querySelector("#app")?.__vue__;
  if (!root) throw new Error("Portal unavailable");
  walk(root);
  if (typeof host?.requestOriginYabList !== "function") throw new Error("Host catalog unavailable");
  const resources = new Map();
  let scanned = 0, total = 0, blocked = 0;
  const seen = new Set();
  for (let page = 1; page <= 50; page++) {
    const response = await host.requestOriginYabList({}, { data: { page, pageSize: 100 } });
    if (response?.code !== 0 || !Array.isArray(response.data?.rows) ||
        !Number.isSafeInteger(response.data.total) || response.data.total < 0) throw new Error("Catalog rejected");
    total = response.data.total;
    const rows = response.data.rows;
    if (!rows.length && scanned < total) throw new Error("Incomplete catalog");
    if (rows.length && rows.every(row => seen.has(row.id))) throw new Error("Repeated catalog page");
    for (const row of rows) {
      seen.add(row.id);
      if (row.protocol !== 8) continue;
      const accounts = row.accounts || [];
      const account = accounts.length === 1 ? accounts[0] : accounts.find(a => a.id === row.account?.id);
      if (!account || account.loginType !== 1 || account.doubleAuth !== 0) { blocked++; continue; }
      if (!Number.isSafeInteger(row.id) || row.id <= 0 || !Number.isSafeInteger(account.id) || account.id <= 0 ||
          typeof row.name !== "string" || !row.name || typeof row.address !== "string" || !row.address ||
          typeof account.name !== "string" || !account.name || !Number.isInteger(row.port) || row.port < 1 || row.port > 65535) {
        throw new Error("Invalid MySQL resource");
      }
      const resource = { id: row.id, accountID: account.id, name: row.name,
        accountName: account.name, host: row.address, port: row.port };
      resources.set(`${row.id}:${account.id}`, resource);
    }
    scanned += rows.length;
    if (scanned >= total) {
      if (resources.size > 256) throw new Error("Too many MySQL resources");
      return { resources: [...resources.values()], blocked };
    }
  }
  throw new Error("Catalog page limit exceeded");
}

export async function startMySQLResource(resource) {
  const privatePortal = location.origin === "https://bastion-internal.example.com";
  if (!privatePortal && location.origin !== "https://bastion.example.com") return false;
  let login;
  const walk = vm => {
    if (vm.$options.name === "resource-login") login = vm;
    (vm.$children || []).forEach(walk);
  };
  const root = document.querySelector("#app")?.__vue__;
  if (!root) return false;
  walk(root);
  const bridge = window.bastionPortalBridge;
  if (typeof login?.requestResourceLogin !== "function" || typeof login.checkSSOTool !== "function" ||
      !bridge || (privatePortal && typeof bridge.deliverPrivateMySQL !== "function") ||
      (!privatePortal && typeof login.clientTool?.getClientInfo !== "function")) return false;
  let response;
  try { response = await login.requestResourceLogin("/3.0/hostOpsService/loginResource", { ids: [resource.accountID] }); }
  catch { return false; }
  if (response?.code !== 0 || typeof response.data?.db !== "string" || !response.data.db) return false;
  const sessionId = response.data.ids?.[0];
  if (typeof sessionId !== "string" || !sessionId) return false;
  if (privatePortal) {
    // The legacy portal wraps this encrypted resource payload in ssodb:// itself.
    // Send it directly through the authenticated native bridge.
    try { await bridge.deliverPrivateMySQL(resource, response.data.db); }
    catch { return false; }
  } else {
    const info = login.clientTool.getClientInfo({ protocol: 8 }, response);
    if (!info.isClient || info.type !== "db") return false;
    if (await login.clientTool.startClient({ ...info, bastionResource: resource }) !== true) return false;
  }
  // Match the vendor flow: finish this resource's report before issuing the next login.
  const deadline = Date.now() + 9000;
  while (Date.now() < deadline) {
    let status;
    try { status = await login.checkSSOTool("/3.0/hostOpsService/checkSSOTool", { sessionId }); }
    catch { return false; }
    if (status?.code !== 0) return false;
    if (status.data?.status === 2) return true;
    await new Promise(resolve => setTimeout(resolve, 250));
  }
  return false;
}

export async function connectAllMySQL(page, resourceKeys, gateway = "bastion.example.com") {
  const catalog = await page.evaluate(discoverMySQL);
  await page.evaluate(resources => window.bastionPortalBridge.deliverCatalog(resources), catalog.resources);
  let accepted = 0;
  const selected = resourceKeys ? catalog.resources.filter(resource => resourceKeys.includes(
    `${gateway}|mysql:${resource.id}:${resource.accountID}:${resource.host.toLowerCase()}:${resource.port}`)) : catalog.resources;
  for (const resource of selected) {
    if (await page.evaluate(startMySQLResource, resource)) accepted++;
  }
  return { total: selected.length, accepted, blocked: catalog.blocked };
}
