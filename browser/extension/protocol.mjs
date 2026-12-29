export const ORIGIN = "https://bastion.example.com";
export const ORIGINS = [ORIGIN, "https://bastion-internal.example.com"];
export const DEFAULT_GATEWAY = "bastion.example.com";
export const HOST = "io.github.jiulifirm.bastion";
export const MAX_PAYLOAD = 65536;

export function portalOrigin(value) {
  try {
    const url = new URL(value);
    if (!url.username && !url.password && ORIGINS.includes(url.origin) &&
        ["/", "/index.html"].includes(url.pathname)) return url.origin;
  } catch { }
}

export function portalURL(value) { return portalOrigin(value) !== undefined; }

export function contentSender(sender, extensionID) {
  return sender?.id === extensionID && sender.frameId === 0 && Number.isInteger(sender.tab?.id) &&
    portalURL(sender.url) && portalOrigin(sender.url) === portalOrigin(sender.tab.url);
}

export function deliveryPayload(value, gateway = DEFAULT_GATEWAY) {
  if (typeof value !== "string" || new TextEncoder().encode(value).length > MAX_PAYLOAD) return false;
  if (value.startsWith("ssosecdb://")) return true;
  try {
    const message = JSON.parse(value);
    if (message.kind === "mysql-catalog") return Array.isArray(message.resources) &&
      message.resources.length <= 256 && !message.uri && message.encryptedDB === undefined;
    if (message.kind !== "mysql-session" || !Number.isSafeInteger(message.resource?.accountID)) return false;
    if (message.encryptedDB !== undefined) {
      return gateway === "bastion-internal.example.com" && message.uri === undefined &&
        typeof message.encryptedDB === "string" && message.encryptedDB.length > 24;
    }
    return typeof message.uri === "string" && message.uri.startsWith("ssosecdb://");
  } catch { return false; }
}

export function resourceKey(resource, gateway = DEFAULT_GATEWAY) {
  return `${gateway}|mysql:${resource.id}:${resource.accountID}:${resource.host.toLowerCase()}:${resource.port}`;
}
