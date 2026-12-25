const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const CODE_LENGTH = 12;
const MAX_FILES = 100;
const MAX_CHUNKS_PER_FILE = 512;
const MAX_TOTAL_CHUNKS = 1024;
const MAX_CHUNK_BYTES = 20 * 1024 * 1024;
const MAX_TOTAL_BYTES = 512 * 1024 * 1024;
const MAX_MANIFEST_CHARS = 512 * 1024;
const MIN_TTL_SECONDS = 300;
const MAX_TTL_SECONDS = 7 * 24 * 60 * 60;
const CODE_PATTERN = /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{12}$/;
const FILE_ID_PATTERN = /^[a-f0-9]{32}$/;
const SHA256_PATTERN = /^[a-f0-9]{64}$/;

class ApiError extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

function errorResponse(error) {
  if (error instanceof ApiError) {
    return json({ ok: false, code: error.code, message: error.message }, error.status);
  }
  return json({ ok: false, code: "internal_error", message: "服务暂时不可用，请稍后重试" }, 500);
}

function bytesToHex(bytes) {
  return Array.from(new Uint8Array(bytes), (value) => value.toString(16).padStart(2, "0")).join("");
}

async function sha256Hex(value) {
  const bytes = typeof value === "string" ? new TextEncoder().encode(value) : value;
  return bytesToHex(await crypto.subtle.digest("SHA-256", bytes));
}

function secureEqual(left, right) {
  if (typeof left !== "string" || typeof right !== "string") return false;
  const encoder = new TextEncoder();
  const a = encoder.encode(left);
  const b = encoder.encode(right);
  if (a.length !== b.length) return false;
  let mismatch = 0;
  for (let index = 0; index < a.length; index += 1) mismatch |= a[index] ^ b[index];
  return mismatch === 0;
}

function isAdmin(request, env) {
  if (!env.FILE_TRANSFER_ADMIN_TOKEN) return false;
  const header = request.headers.get("Authorization") || "";
  return secureEqual(header, `Bearer ${env.FILE_TRANSFER_ADMIN_TOKEN}`);
}

function requireAdmin(request, env) {
  if (!isAdmin(request, env)) {
    throw new ApiError(401, "admin_unauthorized", "发送权限密钥不正确");
  }
}

function generateCode() {
  let code = "";
  while (code.length < CODE_LENGTH) {
    const bytes = crypto.getRandomValues(new Uint8Array(32));
    for (const byte of bytes) {
      if (byte >= 224) continue;
      code += CODE_ALPHABET[byte & 31];
      if (code.length === CODE_LENGTH) break;
    }
  }
  return code;
}

function normalizeCode(value) {
  const code = String(value || "").trim().toUpperCase();
  if (!CODE_PATTERN.test(code)) throw new ApiError(400, "invalid_code", "传输码格式不正确");
  return code;
}

function parseIndex(value) {
  if (!/^(0|[1-9][0-9]{0,5})$/.test(String(value))) {
    throw new ApiError(400, "invalid_chunk", "分片序号无效");
  }
  return Number(value);
}

function validateManifest(manifest) {
  if (!manifest || typeof manifest !== "object") {
    throw new ApiError(400, "invalid_manifest", "加密清单缺失");
  }
  const serialized = JSON.stringify(manifest);
  if (serialized.length > MAX_MANIFEST_CHARS) {
    throw new ApiError(413, "manifest_too_large", "加密清单过大");
  }
  for (const field of ["salt", "iv", "ciphertext"]) {
    if (typeof manifest[field] !== "string" || !manifest[field]) {
      throw new ApiError(400, "invalid_manifest", "加密清单格式不正确");
    }
    if (manifest[field].length > 400_000) {
      throw new ApiError(413, "manifest_too_large", "加密清单字段过大");
    }
  }
  if (manifest.version !== 1 || manifest.kdf !== "PBKDF2-SHA256" || manifest.cipher !== "AES-256-GCM") {
    throw new ApiError(400, "invalid_manifest", "加密清单版本不受支持");
  }
  if (!Number.isInteger(manifest.iterations) || manifest.iterations < 100_000 || manifest.iterations > 2_000_000) {
    throw new ApiError(400, "invalid_manifest", "密钥派生参数无效");
  }
  return serialized;
}

function validateCreate(body) {
  if (!body || typeof body !== "object") throw new ApiError(400, "invalid_request", "创建请求格式不正确");
  const expiresInSeconds = Number(body.expiresInSeconds);
  if (!Number.isInteger(expiresInSeconds) || expiresInSeconds < MIN_TTL_SECONDS || expiresInSeconds > MAX_TTL_SECONDS) {
    throw new ApiError(400, "invalid_expiry", "有效期必须在 5 分钟到 7 天之间");
  }
  if (typeof body.oneTime !== "boolean") throw new ApiError(400, "invalid_one_time", "一次性下载参数无效");
  if (!SHA256_PATTERN.test(body.completionProofHash || "")) {
    throw new ApiError(400, "invalid_proof", "完成凭据摘要无效");
  }
  const manifestJson = validateManifest(body.manifest);
  if (!Array.isArray(body.files) || body.files.length < 1 || body.files.length > MAX_FILES) {
    throw new ApiError(400, "invalid_files", `文件数必须在 1 到 ${MAX_FILES} 之间`);
  }

  const ids = new Set();
  let totalChunks = 0;
  let totalBytes = 0;
  const files = body.files.map((file) => {
    if (!file || typeof file !== "object" || !FILE_ID_PATTERN.test(file.id || "") || ids.has(file.id)) {
      throw new ApiError(400, "invalid_file_id", "文件 ID 无效或重复");
    }
    ids.add(file.id);
    if (!Array.isArray(file.chunks) || file.chunks.length < 1 || file.chunks.length > MAX_CHUNKS_PER_FILE) {
      throw new ApiError(400, "invalid_chunks", "文件分片数量无效");
    }
    let fileBytes = 0;
    const chunks = file.chunks.map((size) => {
      const value = Number(size);
      if (!Number.isInteger(value) || value < 16 || value > MAX_CHUNK_BYTES) {
        throw new ApiError(400, "invalid_chunk_size", "分片大小必须在 16 字节到 20 MiB 之间");
      }
      fileBytes += value;
      return value;
    });
    if (fileBytes > MAX_TOTAL_BYTES) throw new ApiError(413, "transfer_too_large", "单个文件超过限制");
    totalChunks += chunks.length;
    totalBytes += fileBytes;
    return { id: file.id, chunks, ciphertextBytes: fileBytes };
  });
  if (totalChunks > MAX_TOTAL_CHUNKS) throw new ApiError(413, "too_many_chunks", "分片总数超过限制");
  if (totalBytes > MAX_TOTAL_BYTES) throw new ApiError(413, "transfer_too_large", "单次传输总大小超过 512 MiB");
  return { expiresInSeconds, oneTime: body.oneTime, completionProofHash: body.completionProofHash, manifestJson, files, totalChunks, totalBytes };
}

function kvKey(code, fileId, index) {
  return `${code}:${fileId}:${String(index).padStart(6, "0")}`;
}

async function getTransfer(env, code) {
  const row = await env.DB.prepare(
    "SELECT code, status, created_at, expires_at, one_time, manifest_json, completion_proof_hash, file_count, total_chunks, uploaded_chunks, total_ciphertext_bytes, download_requests, downloaded_at FROM transfers WHERE code = ?"
  ).bind(code).first();
  if (!row) throw new ApiError(404, "transfer_not_found", "未找到该传输码，请检查是否输入正确");
  return row;
}

async function listChunks(env, code) {
  const result = await env.DB.prepare(
    "SELECT file_id, chunk_index, ciphertext_size, uploaded FROM transfer_chunks WHERE transfer_code = ? ORDER BY file_id ASC, chunk_index ASC"
  ).bind(code).all();
  return result.results || [];
}

async function deleteTransferChunks(env, code) {
  const chunks = await listChunks(env, code);
  const results = await Promise.allSettled(
    chunks.map((chunk) => env.FILES.delete(kvKey(code, chunk.file_id, Number(chunk.chunk_index))))
  );
  return results.filter((item) => item.status === "fulfilled").length;
}

async function expireTransfer(env, code, status = "expired") {
  await env.DB.prepare("UPDATE transfers SET status = ?, updated_at = ? WHERE code = ? AND status IN ('uploading', 'ready', 'downloading')")
    .bind(status, Date.now(), code).run();
  await deleteTransferChunks(env, code);
}

async function ensureAvailable(row, env, now = Date.now()) {
  if (row.expires_at <= now) {
    await expireTransfer(env, row.code, "expired");
    throw new ApiError(410, "transfer_expired", "传输已过期并销毁");
  }
  if (row.status === "downloaded") throw new ApiError(410, "transfer_downloaded", "一次性传输已下载并销毁");
  if (row.status === "cancelled") throw new ApiError(410, "transfer_cancelled", "发送方已取消该传输");
  if (row.status === "expired") throw new ApiError(410, "transfer_expired", "传输已过期并销毁");
}

async function readJson(request, maxBytes = 600 * 1024) {
  const length = Number(request.headers.get("Content-Length") || 0);
  if (length > maxBytes) throw new ApiError(413, "request_too_large", "请求内容过大");
  const text = await request.text();
  if (text.length > maxBytes) throw new ApiError(413, "request_too_large", "请求内容过大");
  try {
    return JSON.parse(text);
  } catch {
    throw new ApiError(400, "invalid_json", "请求 JSON 格式不正确");
  }
}

async function handleStatus(env) {
  const row = await env.DB.prepare("SELECT COUNT(*) AS count FROM transfers WHERE status IN ('uploading', 'ready', 'downloading') AND expires_at > ?")
    .bind(Date.now()).first();
  return json({
    ok: true,
    service: "suichuan-cloudflare-transfer",
    version: 1,
    activeTransfers: Number(row?.count || 0),
    limits: {
      maxChunkBytes: MAX_CHUNK_BYTES,
      maxTotalBytes: MAX_TOTAL_BYTES,
      maxFiles: MAX_FILES,
      maxTtlSeconds: MAX_TTL_SECONDS,
    },
    serverTime: new Date().toISOString(),
  });
}

async function handleAdminVerify(request, env) {
  requireAdmin(request, env);
  return json({ ok: true, admin: true });
}

async function handleCreate(request, env) {
  requireAdmin(request, env);
  const input = validateCreate(await readJson(request));
  const now = Date.now();
  const expiresAt = now + input.expiresInSeconds * 1000;
  const ttl = Math.max(60, input.expiresInSeconds);
  let code = "";
  let inserted = false;
  for (let attempt = 0; attempt < 8 && !inserted; attempt += 1) {
    code = generateCode();
    const statements = [
      env.DB.prepare(
        "INSERT INTO transfers (code, status, created_at, expires_at, one_time, manifest_json, completion_proof_hash, file_count, total_chunks, total_ciphertext_bytes, updated_at) VALUES (?, 'uploading', ?, ?, ?, ?, ?, ?, ?, ?, ?)"
      ).bind(code, now, expiresAt, input.oneTime ? 1 : 0, input.manifestJson, input.completionProofHash, input.files.length, input.totalChunks, input.totalBytes, now),
    ];
    input.files.forEach((file, fileIndex) => {
      statements.push(
        env.DB.prepare("INSERT INTO transfer_files (transfer_code, file_id, file_index, chunk_count, ciphertext_bytes) VALUES (?, ?, ?, ?, ?)")
          .bind(code, file.id, fileIndex, file.chunks.length, file.ciphertextBytes)
      );
      file.chunks.forEach((size, chunkIndex) => {
        statements.push(
          env.DB.prepare("INSERT INTO transfer_chunks (transfer_code, file_id, chunk_index, ciphertext_size) VALUES (?, ?, ?, ?)")
            .bind(code, file.id, chunkIndex, size)
        );
      });
    });
    try {
      await env.DB.batch(statements);
      inserted = true;
    } catch (error) {
      if (!String(error).includes("UNIQUE") && !String(error).includes("constraint")) throw error;
    }
  }
  if (!inserted) throw new ApiError(503, "code_generation_failed", "暂时无法生成传输码，请重试");
  return json({ ok: true, code, expiresAt, oneTime: input.oneTime, totalChunks: input.totalChunks, totalCiphertextBytes: input.totalBytes, chunkTtlSeconds: ttl }, 201);
}

async function handleUploadChunk(request, env, code, fileId, index) {
  requireAdmin(request, env);
  const row = await getTransfer(env, code);
  await ensureAvailable(row, env);
  if (row.status !== "uploading") throw new ApiError(409, "transfer_not_uploading", "该传输已结束上传，不能修改分片");
  if (!FILE_ID_PATTERN.test(fileId)) throw new ApiError(400, "invalid_file_id", "文件 ID 无效");
  const chunk = await env.DB.prepare("SELECT ciphertext_size, uploaded FROM transfer_chunks WHERE transfer_code = ? AND file_id = ? AND chunk_index = ?")
    .bind(code, fileId, index).first();
  if (!chunk) throw new ApiError(404, "chunk_not_found", "分片不属于该传输任务");
  const declaredLength = Number(request.headers.get("Content-Length") || 0);
  if (declaredLength && declaredLength !== Number(chunk.ciphertext_size)) {
    throw new ApiError(400, "chunk_size_mismatch", "分片大小与声明不一致");
  }
  const bytes = await request.arrayBuffer();
  if (bytes.byteLength !== Number(chunk.ciphertext_size)) {
    throw new ApiError(400, "chunk_size_mismatch", "分片大小与声明不一致");
  }
  const ttl = Math.max(60, Math.ceil((Number(row.expires_at) - Date.now()) / 1000));
  await env.FILES.put(kvKey(code, fileId, index), bytes, {
    expirationTtl: ttl,
    metadata: { transfer: code, file: fileId, index },
  });
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare("UPDATE transfer_chunks SET uploaded = 1, uploaded_at = COALESCE(uploaded_at, ?) WHERE transfer_code = ? AND file_id = ? AND chunk_index = ?")
      .bind(now, code, fileId, index),
    env.DB.prepare("UPDATE transfers SET uploaded_chunks = (SELECT COUNT(*) FROM transfer_chunks WHERE transfer_code = ? AND uploaded = 1), updated_at = ? WHERE code = ?")
      .bind(code, now, code),
  ]);
  return json({ ok: true, code, fileId, index, size: bytes.byteLength });
}

async function handleComplete(request, env, code) {
  requireAdmin(request, env);
  const row = await getTransfer(env, code);
  await ensureAvailable(row, env);
  if (row.status !== "uploading") throw new ApiError(409, "transfer_not_uploading", "该传输已确认完成");
  const counts = await env.DB.prepare("SELECT COUNT(*) AS total, SUM(uploaded) AS uploaded FROM transfer_chunks WHERE transfer_code = ?")
    .bind(code).first();
  const total = Number(counts?.total || 0);
  const uploaded = Number(counts?.uploaded || 0);
  if (total !== Number(row.total_chunks) || uploaded !== total) {
    throw new ApiError(409, "upload_incomplete", `尚有 ${total - uploaded} 个分片未上传`);
  }
  const now = Date.now();
  await env.DB.prepare("UPDATE transfers SET status = 'ready', updated_at = ? WHERE code = ? AND status = 'uploading'").bind(now, code).run();
  return json({ ok: true, code, status: "ready", expiresAt: Number(row.expires_at) });
}

async function handleMetadata(request, env, code) {
  const row = await getTransfer(env, code);
  const admin = isAdmin(request, env);
  await ensureAvailable(row, env);
  if (row.status === "uploading" && !admin) {
    throw new ApiError(409, "upload_incomplete", "发送方仍在上传，请稍后再试");
  }
  const files = await env.DB.prepare("SELECT file_id, file_index, chunk_count, ciphertext_bytes FROM transfer_files WHERE transfer_code = ? ORDER BY file_index ASC")
    .bind(code).all();
  const chunks = await listChunks(env, code);
  const byFile = new Map();
  for (const chunk of chunks) {
    if (!byFile.has(chunk.file_id)) byFile.set(chunk.file_id, []);
    byFile.get(chunk.file_id).push({
      index: Number(chunk.chunk_index),
      size: Number(chunk.ciphertext_size),
      ...(admin ? { uploaded: Boolean(chunk.uploaded) } : {}),
    });
  }
  return json({
    ok: true,
    code,
    status: row.status,
    createdAt: Number(row.created_at),
    expiresAt: Number(row.expires_at),
    oneTime: Boolean(row.one_time),
    manifest: JSON.parse(row.manifest_json),
    files: (files.results || []).map((file) => ({
      id: file.file_id,
      index: Number(file.file_index),
      chunks: byFile.get(file.file_id) || [],
    })),
    ...(admin ? { uploadedChunks: Number(row.uploaded_chunks), totalChunks: Number(row.total_chunks) } : {}),
  });
}

async function handleDownloadChunk(request, env, ctx, code, fileId, index) {
  const row = await getTransfer(env, code);
  await ensureAvailable(row, env);
  if (row.status === "uploading") throw new ApiError(409, "upload_incomplete", "文件尚未上传完成");
  if (!FILE_ID_PATTERN.test(fileId)) throw new ApiError(400, "invalid_file_id", "文件 ID 无效");
  const chunk = await env.DB.prepare("SELECT ciphertext_size, uploaded FROM transfer_chunks WHERE transfer_code = ? AND file_id = ? AND chunk_index = ?")
    .bind(code, fileId, index).first();
  if (!chunk || !chunk.uploaded) throw new ApiError(404, "chunk_not_found", "加密分片不存在");
  const value = await env.FILES.get(kvKey(code, fileId, index), { type: "arrayBuffer" });
  if (!value) throw new ApiError(410, "chunk_expired", "加密分片已过期或被清理");
  if (value.byteLength !== Number(chunk.ciphertext_size)) throw new ApiError(500, "chunk_corrupt", "云端分片大小异常");
  const update = env.DB.prepare("UPDATE transfers SET download_requests = download_requests + 1, status = CASE WHEN one_time = 1 AND status = 'ready' THEN 'downloading' ELSE status END, updated_at = ? WHERE code = ?")
    .bind(Date.now(), code).run();
  if (ctx && typeof ctx.waitUntil === "function") ctx.waitUntil(update);
  return new Response(value, {
    status: 200,
    headers: {
      "Content-Type": "application/octet-stream",
      "Content-Length": String(value.byteLength),
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

async function handleDownloaded(request, env, code) {
  const body = await readJson(request, 4096);
  if (typeof body.completionToken !== "string" || body.completionToken.length < 20 || body.completionToken.length > 200) {
    throw new ApiError(400, "invalid_completion_token", "完成凭据格式不正确");
  }
  const row = await getTransfer(env, code);
  const hash = await sha256Hex(body.completionToken);
  if (!secureEqual(hash, row.completion_proof_hash)) {
    throw new ApiError(403, "invalid_completion_token", "完成凭据无法验证");
  }
  if (!row.one_time) return json({ ok: true, destroyed: false, status: row.status });
  if (row.status === "downloaded") return json({ ok: true, destroyed: true, alreadyDestroyed: true });
  await ensureAvailable(row, env);
  const now = Date.now();
  await env.DB.prepare("UPDATE transfers SET status = 'downloaded', downloaded_at = ?, updated_at = ? WHERE code = ?")
    .bind(now, now, code).run();
  const deleted = await deleteTransferChunks(env, code);
  return json({ ok: true, destroyed: true, deletedChunks: deleted, status: "downloaded" });
}

async function handleDelete(request, env, code) {
  requireAdmin(request, env);
  const row = await getTransfer(env, code);
  if (row.status === "cancelled" || row.status === "expired" || row.status === "downloaded") {
    await deleteTransferChunks(env, code);
    return json({ ok: true, code, status: row.status });
  }
  await expireTransfer(env, code, "cancelled");
  return json({ ok: true, code, status: "cancelled" });
}

async function handleCleanup(request, env) {
  requireAdmin(request, env);
  const now = Date.now();
  const rows = await env.DB.prepare(
    "SELECT code, status, expires_at FROM transfers WHERE (expires_at <= ? AND status IN ('uploading', 'ready', 'downloading')) OR status IN ('cancelled', 'downloaded', 'expired') ORDER BY expires_at ASC LIMIT 50"
  ).bind(now).all();
  let cleaned = 0;
  for (const row of rows.results || []) {
    if (row.status === "uploading" || row.status === "ready" || row.status === "downloading") {
      await expireTransfer(env, row.code, "expired");
    } else {
      await deleteTransferChunks(env, row.code);
    }
    cleaned += 1;
  }
  return json({ ok: true, cleaned, scanned: (rows.results || []).length, serverTime: new Date().toISOString() });
}

async function route(request, env, ctx) {
  const url = new URL(request.url);
  const path = url.pathname;

  if (path === "/v1/status" && request.method === "GET") return handleStatus(env);
  if (path === "/v1/admin/verify" && request.method === "GET") return handleAdminVerify(request, env);
  if (path === "/v1/admin/cleanup" && request.method === "POST") return handleCleanup(request, env);
  if (path === "/v1/transfers" && request.method === "POST") return handleCreate(request, env);

  let match = path.match(/^\/v1\/transfers\/([^/]+)\/files\/([^/]+)\/chunks\/([^/]+)$/);
  if (match) {
    const code = normalizeCode(decodeURIComponent(match[1]));
    const fileId = decodeURIComponent(match[2]);
    const index = parseIndex(match[3]);
    if (request.method === "PUT") return handleUploadChunk(request, env, code, fileId, index);
    if (request.method === "GET") return handleDownloadChunk(request, env, ctx, code, fileId, index);
  }

  match = path.match(/^\/v1\/transfers\/([^/]+)\/complete$/);
  if (match && request.method === "POST") return handleComplete(request, env, normalizeCode(decodeURIComponent(match[1])));

  match = path.match(/^\/v1\/transfers\/([^/]+)\/downloaded$/);
  if (match && request.method === "POST") return handleDownloaded(request, env, normalizeCode(decodeURIComponent(match[1])));

  match = path.match(/^\/v1\/transfers\/([^/]+)$/);
  if (match) {
    const code = normalizeCode(decodeURIComponent(match[1]));
    if (request.method === "GET") return handleMetadata(request, env, code);
    if (request.method === "DELETE") return handleDelete(request, env, code);
  }

  throw new ApiError(404, "not_found", "接口不存在");
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    if (!url.pathname.startsWith("/v1/")) {
      return env.ASSETS ? env.ASSETS.fetch(request) : new Response("Not found", { status: 404 });
    }
    try {
      return await route(request, env, ctx);
    } catch (error) {
      return errorResponse(error);
    }
  },

  async scheduled(_controller, env, ctx) {
    const task = (async () => {
      const now = Date.now();
      const rows = await env.DB.prepare(
        "SELECT code, status FROM transfers WHERE status IN ('uploading', 'ready', 'downloading') AND expires_at <= ? ORDER BY expires_at ASC LIMIT 50"
      ).bind(now).all();
      for (const row of rows.results || []) await expireTransfer(env, row.code, "expired");
      const terminal = await env.DB.prepare(
        "SELECT code FROM transfers WHERE status IN ('cancelled', 'expired', 'downloaded') AND updated_at < ? ORDER BY updated_at ASC LIMIT 30"
      ).bind(now - 24 * 60 * 60 * 1000).all();
      for (const row of terminal.results || []) await deleteTransferChunks(env, row.code);
    })();
    ctx.waitUntil(task);
  },
};
