import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  PBKDF2_ITERATIONS,
  Sha256,
  base64ToBytes,
  bytesToBase64,
  chunkAad,
  decryptBytes,
  decryptManifest,
  deriveTransferKey,
  encryptBytes,
  encryptManifest,
  randomBytes,
  sha256Hex,
} from "../public/crypto.js";

test("增量 SHA-256 与 Node 结果一致", () => {
  for (const size of [0, 1, 55, 56, 63, 64, 65, 1024, 200_003]) {
    const input = randomBytes(size);
    const hash = new Sha256();
    let offset = 0;
    while (offset < input.length) {
      const end = Math.min(input.length, offset + 7919);
      hash.update(input.subarray(offset, end));
      offset = end;
    }
    const expected = createHash("sha256").update(input).digest("hex");
    assert.equal(hash.digestHex(), expected, `size=${size}`);
  }
});

test("PBKDF2 + AES-GCM 加密清单，错误密码不能解密", async () => {
  const salt = bytesToBase64(randomBytes(16));
  const password = "correct horse battery";
  const key = await deriveTransferKey(password, salt, PBKDF2_ITERATIONS);
  const manifest = {
    version: 1,
    completionToken: bytesToBase64(randomBytes(32)),
    files: [{ name: "年度报告.pdf", size: 123, sha256: await sha256Hex(new Uint8Array([1, 2, 3])) }],
  };
  const envelope = await encryptManifest(key, manifest, { salt, iterations: PBKDF2_ITERATIONS });
  assert.equal(envelope.salt, salt);
  assert.ok(!JSON.stringify(envelope).includes("年度报告"));
  assert.deepEqual(await decryptManifest(key, envelope), manifest);
  const wrongKey = await deriveTransferKey("wrong password", salt, PBKDF2_ITERATIONS);
  await assert.rejects(() => decryptManifest(wrongKey, envelope), /传输密码不正确/);
});

test("分片密文带认证且绑定文件、序号和明文大小", async () => {
  const salt = bytesToBase64(randomBytes(16));
  const key = await deriveTransferKey("transfer-password", salt, PBKDF2_ITERATIONS);
  const plain = randomBytes(32_000);
  const iv = randomBytes(12);
  const aad = chunkAad("a".repeat(32), 3, plain.length);
  const encrypted = await encryptBytes(key, plain, iv, aad);
  assert.equal(encrypted.length, plain.length + 16);
  assert.deepEqual(await decryptBytes(key, encrypted, iv, aad), plain);
  await assert.rejects(
    () => decryptBytes(key, encrypted, iv, chunkAad("a".repeat(32), 4, plain.length)),
    /密码不正确/,
  );
  assert.equal(base64ToBytes(bytesToBase64(plain)).length, plain.length);
});
