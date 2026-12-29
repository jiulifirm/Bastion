import { readFile } from "node:fs/promises";
import { createConnection } from "node:net";
import { loginFormState, submitLogin } from "./login-form.mjs";
import { sealEnvelope } from "./bridge-crypto.mjs";
import { connectAllMySQL } from "./mysql-resources.mjs";

async function receive(path) {
  return new Promise((resolve, reject) => {
    const client = createConnection(path);
    let bytes = 0;
    const chunks = [];
    client.setTimeout(15000);
    const fail = () => { chunks.forEach(chunk => chunk.fill(0)); client.destroy(); reject(new Error("Login handoff unavailable")); };
    client.on("data", chunk => {
      bytes += chunk.length;
      if (bytes > 16384) { chunk.fill(0); fail(); } else chunks.push(chunk);
    });
    client.on("error", fail);
    client.on("timeout", fail);
    client.on("end", () => {
      const data = Buffer.concat(chunks);
      try {
        const payload = JSON.parse(data.toString("utf8"));
        if (typeof payload.username !== "string" || typeof payload.password !== "string" ||
            typeof payload.requiresTotp !== "boolean" || "otpInput" in payload) throw new Error();
        resolve(payload);
      } catch { reject(new Error("Invalid login handoff")); }
      finally { data.fill(0); chunks.forEach(chunk => chunk.fill(0)); }
    });
  });
}

async function portal(showPage = false) {
  let task;
  try {
    const spaces = await listTaskSpaces();
    const named = spaces.filter(space => space.name === "Bastion · Mac");
    const candidates = named.length ? named : spaces.filter(space => space.name.startsWith("Bastion") &&
      space.recentTabTitles?.some(title => title.includes("云堡垒机")));
    if (candidates.length > 1) throw new Error("Multiple Bastion spaces");
    if (candidates.length === 1) {
      const space = candidates[0];
      if (space.ownership === "user") task = await claimTaskSpace(space.id);
      else if (space.ownership === "agentDelegatedToUser") task = await takeOverTaskSpace(space.id);
      else if (space.ownership === "agent") task = await taskSpace(space.id);
      else throw new Error("Portal space requires interaction");
    } else task = await taskSpace("Bastion · Mac");
    const tabs = await task.tabs();
    const matches = tabs.filter(tab => {
      try {
        const url = new URL(tab.url);
        return url.origin === "https://bastion.example.com" && ["/", "/index.html"].includes(url.pathname);
      } catch { return false; }
    });
    let page;
    const match = matches.find(tab => tab.active) || matches[0];
    if (match) page = match.label ? task.page(match.label) : await task.adopt(match.page);
    else {
      const blank = tabs.find(tab => tab.url === "about:blank");
      page = blank ? (blank.label ? task.page(blank.label) : await task.adopt(blank.page)) : await task.newPage();
      await page.goto("https://bastion.example.com/");
    }
    if (showPage) await page.cdp("Page.bringToFront");
    return { task, page };
  } catch (error) {
    if (task) await task.handOff();
    throw error;
  }
}

async function install(page, configuration) {
  await page.waitForFunction(() => !!document.querySelector("#app")?.__vue__, undefined, { timeout: 10000 });
  await page.evaluate(`window.bastionSealEnvelope = (${sealEnvelope.toString()}); true;`);
  await page.evaluate(await readFile(new URL("./portal-bridge.js", import.meta.url), "utf8"));
  if (configuration) await page.evaluate(value => window.bastionPortalBridge.setTransport(value), configuration);
}

export async function openPortal(configuration) {
  let task;
  let status = "needs-interaction";
  try {
    const context = await portal(true); task = context.task;
    await install(context.page, configuration);
    const needsLogin = await context.page.evaluate(function portalRequiresLogin() {
      const visible = node => !!(node.offsetWidth || node.offsetHeight || node.getClientRects().length);
      return [...document.querySelectorAll("input")].some(node => node.type === "password" && visible(node));
    });
    status = needsLogin ? "needs-login" : "ready";
  } catch { status = "needs-interaction"; }
  finally { if (task) await task.handOff(); }
  return { status };
}

export async function run(socketPath, requiresTotp, configuration, connectMySQL = true) {
  let task;
  let payload;
  let status = "needs-interaction";
  try {
    const context = await portal(!connectMySQL); task = context.task;
    const page = context.page;
    let state;
    for (let attempt = 0; attempt < 20; attempt++) {
      state = await page.evaluate(loginFormState, requiresTotp);
      if (!["tab-selected", "not-ready"].includes(state)) break;
      await new Promise(resolve => setTimeout(resolve, 500));
    }
    if (state === "ready") {
      payload = await receive(socketPath);
      if (payload.requiresTotp !== requiresTotp) throw new Error("Login mode changed");
      state = await page.evaluate(submitLogin, payload);
      payload = undefined;
      if (state !== "submitted") throw new Error("Login form changed or needs interaction");
      await page.waitForFunction(() => {
        const visible = node => !!(node.offsetWidth || node.offsetHeight || node.getClientRects().length);
        return ![...document.querySelectorAll("input")].filter(visible).some(node => node.type === "password") &&
          /桌面|运维|个人中心/.test(document.body?.innerText || "");
      }, undefined, { timeout: 15000 });
      state = "logged-in";
    }
    if (state !== "logged-in") throw new Error("Portal requires manual interaction");
    await install(page, configuration);
    if (connectMySQL) {
      const mysql = await connectAllMySQL(page);
      status = mysql.accepted < mysql.total || mysql.blocked ? "partial" : "logged-in";
    } else status = "logged-in";
  } catch {
    status = "needs-interaction";
  } finally {
    payload = undefined;
    if (task) await task.handOff();
  }
  return { status };
}
