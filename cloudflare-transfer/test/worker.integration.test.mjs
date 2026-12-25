import test from "node:test";
import assert from "node:assert/strict";
import { execSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";
import {
  PBKDF2_ITERATIONS,
  PLAINTEXT_CHUNK_BYTES,
  Sha256,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  chunkAad,
  decryptBytes,
  decryptManifest,
  deriveTransferKey,
  encryptBytes,
  encryptManifest,
  randomBytes,
  sha256Hex,
} from "../public/crypto.js";

const baseUrl = process.env.TRANSFER_TEST_BASE_URL;
const adminToken = process.env.FILE_TRANSFER_ADMIN_TOKEN;
const skip = !baseUrl || !adminToken ? "需要本地 wrangler dev 与 FILE_TRANSFER_ADMIN_TOKEN" : false;
const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function bytesPattern(size, seed = 1) {
  const bytes = new Uint8Array(size);
  for (let index = 0; index < size; index += 1) bytes[index] = (index * 31 + seed * 17) & 255;
  return bytes;
}

function adminHeaders(extra = {}) {
  return { Authorization: `Bearer ${adminToken}`, ...extra };
}

async function api(pathname, options = {}) {
  const response = await fetch(`${baseUrl}${pathname}`, options);
  let body = null;
  try { body = await response.json(); } catch {}
  return { response, body };
}

async function createAndUpload(files, { password = "correct-password", oneTime = true, expiresInSeconds = 3600, uploadAll = true } = {}) {
  const salt = bytesToBase64(randomBytes(16));
  const key = await deriveTransferKey(password, salt, PBKDF2_ITERATIONS);
  const manifest = { version: 1, completionToken: bytesToBase64(randomBytes(32)), files: [] };
  for (let index = 0; index < files.length; index += 1) {
    const file = files[index];
    const hash = new Sha256().update(file.bytes).digestHex();
    const fileId = bytesToHex(randomBytes(16));
    const chunks = [];
    for (let chunkIndex = 0; chunkIndex < Math.max(1, Math.ceil(file.bytes.length / PLAINTEXT_CHUNK_BYTES)); chunkIndex += 1) {
      const offset = chunkIndex * PLAINTEXT_CHUNK_BYTES;
      const plaintextSize = Math.min(PLAINTEXT_CHUNK_BYTES, Math.max(0, file.bytes.length - offset));
      chunks.push({
        index: chunkIndex,
        offset,
        plaintextSize,
        ciphertextSize: plaintextSize + 16,
        iv: bytesToBase64(randomBytes(12)),
      });
    }
    manifest.files.push({
      id: fileId,
      index,
      name: file.name,
      mime: file.type || "application/octet-stream",
      size: file.bytes.length,
      sha256: hash,
      chunks,
    });
  }
  const envelope = await encryptManifest(key, manifest, { salt, iterations: PBKDF2_ITERATIONS });
  const created = await api("/v1/transfers", {
    method: "POST",
    headers: adminHeaders({ "Content-Type": "application/json" }),
    body: JSON.stringify({
      expiresInSeconds,
      oneTime,
      completionProofHash: await sha256Hex(manifest.completionToken),
      manifest: envelope,
      files: manifest.files.map((file) => ({ id: file.id, chunks: file.chunks.map((chunk) => chunk.ciphertextSize) })),
    }),
  });
  assert.equal(created.response.status, 201, JSON.stringify(created.body));
  const code = created.body.code;
  assert.match(code, /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{12}$/);
  if (uploadAll) {
    for (const file of manifest.files) {
      const source = files[file.index].bytes;
      for (const chunk of file.chunks) {
        const plain = source.subarray(chunk.offset, chunk.offset + chunk.plaintextSize);
        const encrypted = await encryptBytes(key, plain, base64ToBytes(chunk.iv), chunkAad(file.id, chunk.index, chunk.plaintextSize));
        const uploaded = await api(`/v1/transfers/${code}/files/${file.id}/chunks/${chunk.index}`, {
          method: "PUT",
          headers: adminHeaders({ "Content-Type": "application/octet-stream" }),
          body: encrypted,
        });
        assert.equal(uploaded.response.status, 200, JSON.stringify(uploaded.body));
      }
    }
    const completed = await api(`/v1/transfers/${code}/complete`, { method: "POST", headers: adminHeaders() });
    assert.equal(completed.response.status, 200, JSON.stringify(completed.body));
  }
  return { code, key, manifest, salt };
}

async function downloadAndDecrypt(code, password, keyFromUpload = null) {
  const metadataResult = await api(`/v1/transfers/${code}`);
  assert.equal(metadataResult.response.status, 200, JSON.stringify(metadataResult.body));
  const metadata = metadataResult.body;
  const key = keyFromUpload || await deriveTransferKey(password, metadata.manifest.salt, metadata.manifest.iterations);
  const manifest = await decryptManifest(key, metadata.manifest);
  const recovered = [];
  for (const file of manifest.files) {
    const parts = [];
    const hash = new Sha256();
    for (const chunk of file.chunks) {
      const response = await fetch(`${baseUrl}/v1/transfers/${code}/files/${file.id}/chunks/${chunk.index}`);
      assert.equal(response.status, 200);
      const encrypted = new Uint8Array(await response.arrayBuffer());
      const plain = await decryptBytes(key, encrypted, base64ToBytes(chunk.iv), chunkAad(file.id, chunk.index, chunk.plaintextSize));
      hash.update(plain);
      parts.push(plain);
    }
    assert.equal(hash.digestHex(), file.sha256);
    recovered.push({ name: file.name, bytes: Buffer.concat(parts) });
  }
  return { metadata, manifest, recovered };
}

test("Worker 状态、发送权限和随机传输码", { skip }, async () => {
  const status = await api("/v1/status");
  assert.equal(status.response.status, 200);
  assert.equal(status.body.service, "suichuan-cloudflare-transfer");
  assert.equal(status.body.limits.maxChunkBytes, 20 * 1024 * 1024);
  const denied = await api("/v1/admin/verify", { headers: { Authorization: "Bearer wrong" } });
  assert.equal(denied.response.status, 401);
  const allowed = await api("/v1/admin/verify", { headers: adminHeaders() });
  assert.equal(allowed.body.admin, true);
  const first = await createAndUpload([{ name: "私人文档.txt", type: "text/plain", bytes: Buffer.from("only ciphertext reaches Cloudflare") }], { oneTime: false });
  const second = await createAndUpload([{ name: "second.txt", bytes: Buffer.from("second") }], { oneTime: true });
  assert.notEqual(first.code, second.code);
});

test("普通文档、多文件和超过 25 MiB 文件可合并解密且 SHA-256 一致", { skip }, async () => {
  const files = [
    { name: "说明.txt", type: "text/plain", bytes: Buffer.from("随传 Cloudflare 外网传输测试\n第二行") },
    { name: "小图.jpg", type: "image/jpeg", bytes: bytesPattern(120_000, 2) },
    { name: "大文件-27MiB.bin", type: "application/octet-stream", bytes: bytesPattern(27 * 1024 * 1024 + 123, 3) },
  ];
  const uploaded = await createAndUpload(files, { oneTime: false });
  const metadata = await api(`/v1/transfers/${uploaded.code}`);
  const wire = JSON.stringify(metadata.body);
  assert.ok(!wire.includes("说明.txt"));
  assert.ok(!wire.includes("大文件-27MiB.bin"));
  assert.ok(metadata.body.files.at(-1).chunks.length >= 3);
  assert.ok(metadata.body.files.at(-1).chunks.every((chunk) => chunk.size <= 20 * 1024 * 1024));

  const downloaded = await downloadAndDecrypt(uploaded.code, "correct-password");
  assert.deepEqual(downloaded.recovered.map((file) => file.name), files.map((file) => file.name));
  files.forEach((file, index) => assert.deepEqual(downloaded.recovered[index].bytes, Buffer.from(file.bytes)));
});

test("错误传输码、错误密码、一次性销毁和取消清理", { skip }, async () => {
  const missing = await api("/v1/transfers/AAAAAAAAAAAA");
  assert.equal(missing.response.status, 404);
  const uploaded = await createAndUpload([{ name: "一次性.txt", bytes: Buffer.from("download once") }], { oneTime: true });
  const metadata = await api(`/v1/transfers/${uploaded.code}`);
  const wrongKey = await deriveTransferKey("wrong-password", metadata.body.manifest.salt, metadata.body.manifest.iterations);
  await assert.rejects(() => decryptManifest(wrongKey, metadata.body.manifest), /传输密码不正确/);
  const downloaded = await downloadAndDecrypt(uploaded.code, "correct-password");
  assert.equal(downloaded.recovered[0].bytes.toString(), "download once");
  const marked = await api(`/v1/transfers/${uploaded.code}/downloaded`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ completionToken: downloaded.manifest.completionToken }),
  });
  assert.equal(marked.response.status, 200);
  assert.equal(marked.body.destroyed, true);
  const after = await api(`/v1/transfers/${uploaded.code}`);
  assert.equal(after.response.status, 410);
  assert.equal(after.body.code, "transfer_downloaded");
  const file = downloaded.manifest.files[0];
  const gone = await fetch(`${baseUrl}/v1/transfers/${uploaded.code}/files/${file.id}/chunks/0`);
  assert.ok([404, 410].includes(gone.status));

  const cancelled = await createAndUpload([{ name: "cancel.bin", bytes: bytesPattern(1000) }], { uploadAll: false });
  const deleted = await api(`/v1/transfers/${cancelled.code}`, { method: "DELETE", headers: adminHeaders() });
  assert.equal(deleted.body.status, "cancelled");
  const cancelledLookup = await api(`/v1/transfers/${cancelled.code}`);
  assert.equal(cancelledLookup.response.status, 410);
});

test("过期任务访问时立即失效并清理分片", { skip }, async () => {
  const uploaded = await createAndUpload([{ name: "expire.txt", bytes: Buffer.from("temporary secret") }], { oneTime: false });
  const sql = `UPDATE transfers SET expires_at=${Date.now() - 1000} WHERE code='${uploaded.code}'`;
  execSync(`npx.cmd wrangler d1 execute file-transfer-db --local --command "${sql}"`, {
    cwd: projectRoot,
    env: { ...process.env, WRANGLER_SEND_METRICS: "false" },
    stdio: "pipe",
  });
  const expired = await api(`/v1/transfers/${uploaded.code}`);
  assert.equal(expired.response.status, 410);
  assert.equal(expired.body.code, "transfer_expired");
  const chunk = uploaded.manifest.files[0];
  const gone = await fetch(`${baseUrl}/v1/transfers/${uploaded.code}/files/${chunk.id}/chunks/0`);
  assert.equal(gone.status, 410);
});
