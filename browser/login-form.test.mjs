import assert from "node:assert/strict";
import { runInNewContext } from "node:vm";
import test from "node:test";
import { loginFormState, submitLogin } from "./login-form.mjs";

function fixture({ token = false, captcha = false, origin = "https://bastion.example.com" } = {}) {
  class Input {
    constructor(placeholder) { this.placeholder = placeholder; this.offsetWidth = 100; this.current = ""; }
    get value() { return this.current; }
    set value(value) { this.current = value; }
    getAttribute() { return this.placeholder; }
    dispatchEvent() {}
    matches() { return true; }
  }
  const inputs = [new Input("登录名"), new Input("密码")];
  if (token) inputs.push(new Input("手机令牌"));
  if (captcha) inputs.push(new Input("验证码"));
  let submitted = 0;
  const button = { offsetWidth: 100, textContent: "登录", click() { submitted++; } };
  const handlers = [];
  const context = { window: {}, location: { origin }, HTMLInputElement: Input, Event: class {},
    document: { body: { innerText: "密码登录 手机令牌" },
      addEventListener(_, callback) { handlers.push(callback); },
      querySelectorAll(selector) { return selector === "input" ? inputs : [button]; } } };
  return { context, inputs, handlers, submitted: () => submitted,
    probe(mode) { return runInNewContext(`(${loginFormState.toString()})(${JSON.stringify(mode)})`, context); },
    submit(payload) { return runInNewContext(`(${submitLogin.toString()})(${JSON.stringify(payload)})`, context); } };
}

test("login refuses another origin, a CAPTCHA, or a manually edited form", () => {
  assert.equal(fixture({ origin: "https://example.com" }).probe(false), "blocked-origin");
  assert.equal(fixture({ captcha: true }).probe(false), "needs-interaction");
  const f = fixture(); assert.equal(f.probe(false), "ready");
  f.handlers[0]({ isTrusted: true, target: f.inputs[0] });
  assert.equal(f.probe(false), "manual-active");
  assert.equal(f.submit({ username: "OFFLINE", password: "NONLIVE", requiresTotp: false }), "manual-active");
  assert.equal(f.submitted(), 0);
});

test("password login submits once and preserves a later manual action", () => {
  const f = fixture();
  const payload = { username: "OFFLINE", password: "NONLIVE", requiresTotp: false };
  assert.equal(f.submit(payload), "submitted");
  assert.equal(f.inputs[0].value, "OFFLINE");
  assert.equal(f.inputs[1].value, "NONLIVE");
  assert.equal(f.submit(payload), "manual-active");
  assert.equal(f.submitted(), 1);
});

test("phone token login requires the exact mode and a sufficiently fresh OTP", () => {
  const payload = { username: "OFFLINE", password: "NONLIVE", requiresTotp: true, totp: "123456", expiresAt: Date.now() / 1000 + 20 };
  assert.equal(fixture().submit(payload), "form-changed");
  const f = fixture({ token: true });
  assert.equal(f.probe(true), "ready");
  assert.equal(f.submit({ ...payload, expiresAt: Date.now() / 1000 + 1 }), "expired");
  assert.equal(f.submitted(), 0);
  assert.equal(f.submit(payload), "submitted");
  assert.equal(f.inputs[2].value, "123456");
});

test("an already logged-in page needs no credentials or submit", () => {
  const f = fixture(); f.inputs.length = 0;
  f.context.document.body.innerText = "桌面 运维";
  f.context.window.bastionLoginManual = true;
  assert.equal(f.probe(true), "logged-in");
  assert.equal(f.submitted(), 0);
});
