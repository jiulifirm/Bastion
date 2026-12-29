import { ORIGIN, portalOrigin } from "./protocol.mjs";
const state = document.querySelector("#state");
function show(value) {
  state.textContent = value?.available ? "已连接 Bastion.app。页面刷新和应用重启后会自动重新接入。" :
    value?.reason === "app-unavailable" ? "通信宿主已就绪，Bastion.app 尚未运行。" : "本机通道尚未接通，请确认已安装 Bastion 的通信宿主。";
}
async function status() {
  const value = await chrome.runtime.sendMessage({ type: "popup-status" });
  show(value);
}
chrome.runtime.onMessage.addListener(message => { if (message.type === "popup-state") show(message.state); });
async function currentOrigin() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  return portalOrigin(tab?.url) ?? ORIGIN;
}
document.querySelector("#portal").addEventListener("click", async () => {
  await chrome.tabs.create({ url: (await currentOrigin()) + "/" });
});
for (const [id, type] of [["connect", "popup-connect"], ["launch", "popup-launch"]]) {
  document.querySelector("#" + id).addEventListener("click", async event => {
    const button = event.target; button.disabled = true; state.textContent = "正在处理…";
    try {
      const value = await chrome.runtime.sendMessage({ type, gateway: new URL(await currentOrigin()).hostname });
      if (value?.status === "logged-in") state.textContent = "MySQL 会话已交给 Bastion，请查看固定端口状态。";
      else if (value?.status === "partial") state.textContent = "部分连接已交接，请在 Bastion 查看需要处理的资源。";
      else if (type === "popup-connect") state.textContent = "请先在堡垒机网页完成登录，再连接 MySQL。";
      else await status();
    } catch { state.textContent = "本机通信未接通，请确认 Bastion 已安装。"; }
    finally { button.disabled = false; }
  });
}
void status();
