import assert from "node:assert/strict";
import { createECDH, createDecipheriv, hkdfSync } from "node:crypto";
import test from "node:test";
import { sealEnvelope } from "./bridge-crypto.mjs";

test("WebCrypto bridge envelope decrypts with independent Node/OpenSSL ECDH, HKDF and GCM", async () => {
  const server = createECDH("prime256v1");
  const configuration = { port: 12345, publicKey: server.generateKeys().toString("base64") };
  for (const uri of ["ssosecdb://OFFLINE-NONLIVE", "ssosecdb://" + "A".repeat(65526)]) {
    const envelope = await sealEnvelope(configuration, uri);
    const shared = server.computeSecret(Buffer.from(envelope.publicKey, "base64"));
    const context = Buffer.from("bastion-loopback-v1");
    const key = hkdfSync("sha256", shared, Buffer.alloc(32), context, 32);
    const box = Buffer.from(envelope.sealedBox, "base64");
    const decrypt = () => {
      const cipher = createDecipheriv("aes-256-gcm", key, box.subarray(0, 12));
      cipher.setAAD(context); cipher.setAuthTag(box.subarray(-16));
      return Buffer.concat([cipher.update(box.subarray(12, -16)), cipher.final()]).toString("utf8");
    };
    assert.equal(decrypt(), uri);
    assert.equal(JSON.stringify(envelope).includes("ssosecdb://"), false);
    box[box.length - 1] ^= 1;
    assert.throws(decrypt);
  }
});
