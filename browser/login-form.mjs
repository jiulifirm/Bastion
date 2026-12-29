// These functions execute in the portal, so each keeps its dependencies local.
export function loginFormState(requiresTotp) {
  if (!["https://bastion.example.com", "https://bastion-internal.example.com"].includes(location.origin)) return "blocked-origin";
  const visible = node => !!(node && (node.offsetWidth || node.offsetHeight || node.getClientRects().length));
  const inputs = [...document.querySelectorAll("input")].filter(visible);
  const field = placeholder => inputs.find(node => node.getAttribute("placeholder")?.trim() === placeholder);
  const username = field("登录名"), password = field("密码"), token = field("手机令牌");
  if (!username && !password && /桌面|运维|个人中心/.test(document.body?.innerText || "")) return "logged-in";
  if (!window.bastionLoginGuardInstalled) {
    const manual = event => {
      if (event.isTrusted && event.target?.matches("input,textarea,[contenteditable]")) window.bastionLoginManual = true;
    };
    document.addEventListener("input", manual, true);
    document.addEventListener("keydown", manual, true);
    window.bastionLoginGuardInstalled = true;
  }
  if (window.bastionLoginManual) return "manual-active";
  if (inputs.some(node => /验证码/.test(node.getAttribute("placeholder") || "") && node !== token)) return "needs-interaction";
  if (password?.value || token?.value) return "manual-active";
  if (username && password && (requiresTotp ? !!token : !token)) return "ready";
  const tab = [...document.querySelectorAll("a,button,div,span,li")]
    .filter(visible).find(node => node.textContent?.trim() === (requiresTotp ? "手机令牌" : "密码登录"));
  if (tab) { (tab.closest("a,button,[role=tab],li") || tab).click(); return "tab-selected"; }
  return "not-ready";
}

export function submitLogin(payload) {
  if (!["https://bastion.example.com", "https://bastion-internal.example.com"].includes(location.origin)) return "blocked-origin";
  if (window.bastionLoginManual) return "manual-active";
  const visible = node => !!(node && (node.offsetWidth || node.offsetHeight || node.getClientRects().length));
  const inputs = [...document.querySelectorAll("input")].filter(visible);
  const field = placeholder => inputs.find(node => node.getAttribute("placeholder")?.trim() === placeholder);
  const token = field("手机令牌"), password = field("密码");
  if (password?.value || token?.value) return "manual-active";
  if (inputs.some(node => /验证码/.test(node.getAttribute("placeholder") || "") && node !== token)) return "needs-interaction";
  if (payload.requiresTotp ? !token : !!token) return "form-changed";
  if (payload.requiresTotp && (!/^\d{6,8}$/.test(payload.totp) || payload.expiresAt - Date.now() / 1000 <= 3)) return "expired";
  const fields = [[field("登录名"), payload.username], [password, payload.password]];
  if (payload.requiresTotp) fields.push([token, payload.totp]);
  const buttons = [...document.querySelectorAll("button")].filter(visible).filter(node => node.textContent?.trim() === "登录");
  if (fields.some(([node, value]) => !node || typeof value !== "string" || !value) || buttons.length !== 1 || buttons[0].disabled) return "form-changed";
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
  if (!setter) return "form-changed";
  fields.forEach(([node, value]) => {
    setter.call(node, value);
    node.dispatchEvent(new Event("input", { bubbles: true }));
    node.dispatchEvent(new Event("change", { bubbles: true }));
  });
  buttons[0].click();
  return "submitted";
}
