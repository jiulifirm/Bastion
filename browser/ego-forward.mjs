import { spawn } from "node:child_process";

export async function forwardFromPage(page, executable) {
  let uri = await page.evaluate(() => window.bastionPortalBridge?.takePendingURI() || "");
  if (!uri) throw new Error("No pending SSO handoff");
  const input = Buffer.from(uri, "utf8");
  uri = "";
  try {
    await new Promise((resolve, reject) => {
      const child = spawn(executable, ["--forward-sso"], { stdio: ["pipe", "ignore", "ignore"] });
      const timer = setTimeout(() => { child.kill("SIGTERM"); reject(new Error("SSO handoff timed out")); }, 5000);
      child.on("error", () => { clearTimeout(timer); reject(new Error("Cannot start SSO helper")); });
      child.on("close", code => {
        clearTimeout(timer);
        if (code === 0) resolve(); else reject(new Error("SSO helper rejected the handoff"));
      });
      child.stdin.on("error", () => {});
      child.stdin.end(input);
    });
  } finally { input.fill(0); }
  return { forwarded: true };
}
