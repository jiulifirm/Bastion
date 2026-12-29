import { mkdir, copyFile, readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { loginFormState, submitLogin } from "../browser/login-form.mjs";
import { discoverMySQL, startMySQLResource, connectAllMySQL } from "../browser/mysql-resources.mjs";
import { installPortalExtension } from "../browser/extension/page-entry.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const target = resolve(process.argv[2] || resolve(root, ".build/ego-extension"));
await mkdir(target, { recursive: true });
for (const name of ["manifest.json", "service-worker.mjs", "native-link.mjs", "protocol.mjs", "content.js", "popup.html", "popup.css", "popup.mjs"]) {
  await copyFile(resolve(root, "browser/extension", name), resolve(target, name));
}
await copyFile(resolve(root, "assets/Bastion.png"), resolve(target, "icon.png"));
const bridge = await readFile(resolve(root, "browser/portal-bridge.js"), "utf8");
const functions = { loginFormState, submitLogin, discoverMySQL, startMySQLResource, connectAllMySQL };
const declarations = Object.entries(functions).map(([name, fn]) => `const ${name} = ${fn.toString()};`).join("\n");
await writeFile(resolve(target, "portal-main.js"), `(() => {\n${declarations}\nconst installBridge = () => ${bridge}\n(${installPortalExtension.toString()})({ installBridge, loginFormState, submitLogin, discoverMySQL, connectAllMySQL });\n})();\n`);
console.log(target);
