(() => {
  "use strict";
  if (!["https://bastion.example.com", "https://bastion-internal.example.com"].includes(location.origin) || window.top !== window) {
    throw new Error("Bastion bridge: unsupported portal");
  }
  const version = 7;
  if (window.bastionPortalBridge?.state().version === version) return window.bastionPortalBridge.state();
  window.bastionPortalBridge?.stop();

  const root = document.querySelector("#app")?.__vue__;
  if (!root) throw new Error("Bastion bridge: portal is not ready");
  const patched = new Set();
  const cleanup = [];
  let pendingURI = "";
  let pendingResource;
  let owner;
  let expiry;
  let running = true;
  let phase = "ready";
  let transport;
  let forwarding = false;
  let generation = 0;
  let activeRequest;

  const panel = document.createElement("aside");
  panel.setAttribute("aria-label", "Bastion 连接提示");
  panel.hidden = true;
  panel.style.cssText = "position:fixed;bottom:18px;right:18px;z-index:2147483647;box-sizing:border-box;padding:12px;background:white;color:#20242c;border:1px solid #526ecc;border-radius:8px;box-shadow:0 3px 16px #0003;width:340px;max-width:calc(100vw - 36px);font:14px sans-serif";
  const header = document.createElement("div");
  header.style.cssText = "display:flex;align-items:center;gap:8px;margin-bottom:8px";
  const handle = document.createElement("span");
  handle.textContent = "Mac Bastion";
  handle.title = "拖动提示框";
  handle.style.cssText = "flex:1;padding:4px 0;cursor:move;touch-action:none;user-select:none;font-weight:600";
  const close = document.createElement("button");
  close.type = "button";
  close.textContent = "×";
  close.setAttribute("aria-label", "关闭 Bastion 提示");
  close.style.cssText = "min-width:24px;min-height:24px;cursor:pointer";
  close.addEventListener("click", () => { panel.hidden = true; });
  header.append(handle, close);
  const message = document.createElement("div");
  message.setAttribute("role", "status");
  const button = document.createElement("button");
  button.textContent = "打开 Mac Bastion";
  button.disabled = true;
  button.style.cssText = "margin-top:10px;padding:6px 12px;cursor:pointer";
  panel.append(header, message, button);
  document.body.append(panel);

  let drag;
  function positionPanel(left, top) {
    const box = panel.getBoundingClientRect();
    panel.style.left = Math.max(0, Math.min(left, window.innerWidth - box.width)) + "px";
    panel.style.top = Math.max(0, Math.min(top, window.innerHeight - box.height)) + "px";
    panel.style.right = "auto";
    panel.style.bottom = "auto";
  }
  function keepPanelInView() {
    if (panel.hidden || !panel.style.left) return;
    const { left, top } = panel.getBoundingClientRect();
    positionPanel(left, top);
  }
  handle.addEventListener("pointerdown", event => {
    if (event.button !== 0 || drag) return;
    const { left, top } = panel.getBoundingClientRect();
    handle.setPointerCapture(event.pointerId);
    drag = { pointerId: event.pointerId, offsetX: event.clientX - left, offsetY: event.clientY - top };
  });
  handle.addEventListener("pointermove", event => {
    if (drag?.pointerId === event.pointerId) positionPanel(event.clientX - drag.offsetX, event.clientY - drag.offsetY);
  });
  handle.addEventListener("lostpointercapture", () => { drag = undefined; });
  window.addEventListener("resize", keepPanelInView);

  function forget() {
    pendingURI = "";
    pendingResource = undefined;
    owner = undefined;
    clearTimeout(expiry);
    button.disabled = true;
  }

  async function deliver(value, signal, current) {
    if (running && typeof window.bastionNativeTransport?.deliver === "function") {
      await window.bastionNativeTransport.deliver(value);
      return;
    }
    if (location.origin !== "https://bastion.example.com" || !transport || !running ||
        typeof window.bastionSealEnvelope !== "function") throw new Error("Local bridge unavailable");
    const payload = await window.bastionSealEnvelope(transport, value);
    if (!running || (current !== undefined && generation !== current)) throw new Error("Local bridge stopped");
    const response = await fetch(`http://127.0.0.1:${transport.port}/v1/sso`, {
      method: "POST", credentials: "omit", redirect: "error", cache: "no-store",
      headers: { "Content-Type": "application/json" }, body: JSON.stringify(payload),
      signal: signal || AbortSignal.timeout(8000),
    });
    if (response.status !== 202) throw new Error("Local bridge rejected delivery");
  }

  async function forward() {
    if ((!transport && !window.bastionNativeTransport) || !pendingURI || forwarding || !running) return;
    forwarding = true;
    button.disabled = true;
    const current = generation;
    try {
      if (!window.bastionNativeTransport && typeof window.bastionSealEnvelope !== "function") throw new Error();
      const controller = new AbortController();
      activeRequest = controller;
      const value = pendingResource ? JSON.stringify({ kind: "mysql-session", resource: pendingResource, uri: pendingURI }) : pendingURI;
      await deliver(value, AbortSignal.any([controller.signal, AbortSignal.timeout(8000)]), current);
      if (running && generation === current) {
        pendingURI = "";
        clearTimeout(expiry);
        phase = "forwarded";
        message.textContent = "已交给 Mac Bastion，正在等待堡垒机确认。";
        return true;
      }
    } catch {
      if (running && generation === current) {
        phase = "retry";
        button.disabled = !pendingURI;
        message.textContent = window.bastionNativeTransport
          ? "尚未交给 Mac Bastion，请检查通信扩展的连接状态后重试。"
          : "尚未交给 Mac Bastion，请确认程序正在运行，并处理 Ego 的本机网络权限提示后重试。";
      }
    } finally { forwarding = false; activeRequest = undefined; }
  }

  function captureClientURI(start, client, info) {
    const descriptor = Object.getOwnPropertyDescriptor(document, "createElement");
    const create = document.createElement;
    let uri = "";
    Object.defineProperty(document, "createElement", { configurable: true, value(tag, ...args) {
      const node = create.call(this, tag, ...args);
      if (String(tag).toLowerCase() !== "iframe") return node;
      const setAttribute = node.setAttribute.bind(node);
      const srcSetter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(node), "src")?.set;
      const setSource = value => {
        if (typeof value === "string" && value.startsWith("ssosecdb://")) uri = value;
        else if (srcSetter) srcSetter.call(node, value);
        else setAttribute("src", value);
      };
      node.setAttribute = (name, value) => name.toLowerCase() === "src" ? setSource(value) : setAttribute(name, value);
      Object.defineProperty(node, "src", { configurable: true, get: () => node.getAttribute("src") || "about:blank", set: setSource });
      return node;
    } });
    // The vendor's second argument selects the ssosecdb envelope accepted by Bastion.
    try { start.call(client, info, true); }
    finally {
      if (descriptor) Object.defineProperty(document, "createElement", descriptor);
      else delete document.createElement;
    }
    return uri;
  }

  // The vendor checks the OS inside this synchronous success callback.
  // Restore the real UA before returning so web SSH/RDP retain Mac behaviour.
  function fulfill(callback, response) {
    if (!running || response?.code !== 0 || typeof response.data?.db !== "string" || !response.data.db) {
      return callback(response);
    }
    const descriptor = Object.getOwnPropertyDescriptor(navigator, "userAgent");
    const actualUA = navigator.userAgent;
    Object.defineProperty(navigator, "userAgent", {
      configurable: true,
      value: actualUA.replace(/macintosh|mac os x/gi, "Bastion"),
    });
    try { return callback(response); }
    finally {
      if (descriptor) Object.defineProperty(navigator, "userAgent", descriptor);
      else delete navigator.userAgent;
    }
  }

  function patch(vm) {
    if (!running || vm.$options.name !== "resource-login" || patched.has(vm)) return;
    if (typeof vm.requestResourceLogin !== "function" || typeof vm.clientTool?.startClient !== "function" ||
        typeof vm.checkSSOTool !== "function" || typeof vm.$watch !== "function") return;
    patched.add(vm);
    const request = vm.requestResourceLogin;
    const start = vm.clientTool.startClient;
    const check = vm.checkSSOTool;
    vm.requestResourceLogin = function (...args) {
      const promise = request.apply(this, args);
      const then = promise.then.bind(promise);
      promise.then = (ok, fail) => then(typeof ok === "function" ? result => fulfill(ok, result) : ok, fail);
      return promise;
    };
    vm.clientTool.startClient = function (info, ...args) {
      if (info.type !== "db") return start.call(this, info, ...args);
      const uri = captureClientURI(start, this, info);
      if (running && info.type === "db") {
        if (uri && uri.length <= 65536) {
          forget();
          generation++;
          pendingURI = uri;
          pendingResource = info.bastionResource;
          owner = vm;
          phase = "waiting";
          message.textContent = "正在打开 Mac Bastion。浏览器若未唤起程序，请点击下方按钮。";
          button.disabled = false;
          panel.hidden = false;
          keepPanelInView();
          expiry = setTimeout(() => {
            forget(); phase = "expired";
            message.textContent = "本次交接已过期，请重新点击资源登录获取新会话。";
          }, 60000);
          return forward();
        }
      }
    };
    vm.checkSSOTool = function (...args) {
      return check.apply(this, args).then(response => {
        if (running && owner === vm && response?.code === 0 && response.data?.status === 2) {
          forget(); phase = "reported";
          panel.hidden = true;
        }
        return response;
      });
    };
    const unwatch = vm.$watch("showSSOTip", shown => {
      if (running && shown && owner === vm && (pendingURI || phase === "forwarded")) {
        vm.showSSOTip = false;
        phase = "retry";
        message.textContent = "网页尚未收到客户端回报。请打开 Mac Bastion；若失败，请检查程序内提示。";
      }
    });
    cleanup.push(() => {
      vm.requestResourceLogin = request;
      vm.clientTool.startClient = start;
      vm.checkSSOTool = check;
      unwatch();
    });
  }

  button.addEventListener("click", () => {
    if (!pendingURI || !running) return;
    if (transport || window.bastionNativeTransport) { void forward(); return; }
    phase = "requested";
    message.textContent = "已请求本机交接，请保持 Ego 联调助手运行。";
  });
  function walk(vm) { patch(vm); (vm.$children || []).forEach(walk); }
  walk(root);
  root.$options._base.mixin({ created() { patch(this); } });
  window.bastionPortalBridge = Object.freeze({
    state: () => ({ version, active: running, components: patched.size, phase }),
    async deliverPrivateMySQL(resource, encryptedDB) {
      if (location.origin !== "https://bastion-internal.example.com") throw new Error("Unsupported private MySQL portal");
      await deliver(JSON.stringify({ kind: "mysql-session", resource, encryptedDB }));
    },
    async deliverCatalog(resources) {
      await deliver(JSON.stringify({ kind: "mysql-catalog", resources }));
    },
    setTransport(configuration) {
      if (!Number.isInteger(configuration?.port) || configuration.port < 1 || configuration.port > 65535 ||
          typeof configuration.publicKey !== "string" || configuration.publicKey.length > 96) throw new Error("Invalid local bridge");
      transport = { port: configuration.port, publicKey: configuration.publicKey };
      void forward();
    },
    // The local Ego helper consumes this once and sends it only to the app's stdin.
    takePendingURI() {
      if (!running || !pendingURI) return "";
      const uri = pendingURI;
      pendingURI = "";
      button.disabled = true;
      phase = "forwarded";
      return uri;
    },
    stop() {
      running = false;
      activeRequest?.abort();
      forget();
      cleanup.forEach(fn => fn());
      patched.clear();
      window.removeEventListener("resize", keepPanelInView);
      panel.remove();
      delete window.bastionPortalBridge;
    },
  });
  return window.bastionPortalBridge.state();
})();
