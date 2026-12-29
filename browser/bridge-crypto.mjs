export async function sealEnvelope(configuration, uri) {
  const decode = value => Uint8Array.from(atob(value), character => character.charCodeAt(0));
  const encode = value => btoa(Array.from(new Uint8Array(value), byte => String.fromCharCode(byte)).join(""));
  const context = new TextEncoder().encode("bastion-loopback-v1");
  const peer = await crypto.subtle.importKey("raw", decode(configuration.publicKey),
    { name: "ECDH", namedCurve: "P-256" }, false, []);
  const local = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  const shared = await crypto.subtle.deriveBits({ name: "ECDH", public: peer }, local.privateKey, 256);
  const material = await crypto.subtle.importKey("raw", shared, "HKDF", false, ["deriveKey"]);
  new Uint8Array(shared).fill(0);
  const key = await crypto.subtle.deriveKey({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(32), info: context },
    material, { name: "AES-GCM", length: 256 }, false, ["encrypt"]);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const plaintext = new TextEncoder().encode(uri);
  try {
    const ciphertext = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: context }, key, plaintext);
    const combined = new Uint8Array(nonce.length + ciphertext.byteLength);
    combined.set(nonce); combined.set(new Uint8Array(ciphertext), nonce.length);
    return { publicKey: encode(await crypto.subtle.exportKey("raw", local.publicKey)), sealedBox: encode(combined) };
  } finally { plaintext.fill(0); }
}
