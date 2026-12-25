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
  hashFile,
  randomBytes,
  sha256Hex,
} from "./crypto.js";

const $ = (selector) => document.querySelector(selector);
const encoder = new TextEncoder();
const MAX_TOTAL_CIPHERTEXT = 512 * 1024 * 1024;
const MAX_FILES = 100;

const state = {
  mode: "send",
  files: [],
  upload: null,
  receive: null,
  expiryTimer: null,
};

class ApiError extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

class CancelledError extends Error {}

function formatBytes(value) {
  if (!Number.isFinite(value) || value < 0) return "0 B";
  if (value < 1024) return `${value} B`;
  if (value < 1024 ** 2) return `${(value / 1024).toFixed(1)} KB`;
  if (value < 1024 ** 3) return `${(value / 1024 ** 2).toFixed(value >= 100 * 1024 ** 2 ? 0 : 1)} MB`;
  return `${(value / 1024 ** 3).toFixed(2)} GB`;
}

function formatRemaining(milliseconds) {
  if (milliseconds <= 0) return "已过期";
  const seconds = Math.floor(milliseconds / 1000);
  const days = Math.floor(seconds / 86400);
  const hours = Math.floor((seconds % 86400) / 3600);
  const minutes = Math.floor((seconds % 3600) / 60);
  const secs = seconds % 60;
  if (days > 0) return `${days} 天 ${hours} 小时`;
  if (hours > 0) return `${hours} 小时 ${minutes} 分`;
  if (minutes > 0) return `${minutes} 分 ${secs} 秒`;
  return `${secs} 秒`;
}

let toastTimer;
function toast(message, kind = "info") {
  const node = $("#toast");
  node.textContent = message;
  node.className = `toast show${kind === "error" ? " error" : ""}`;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { node.className = "toast"; }, 3300);
}

function friendlyError(error) {
  if (error instanceof ApiError) return error.message;
  if (error instanceof CancelledError) return "操作已取消";
  if (error?.name === "AbortError") return "操作已取消";
  if (error instanceof TypeError && /fetch|network/i.test(error.message)) return "网络连接中断，请检查网络后重试";
  return error?.message || "操作失败，请稍后重试";
}

async function api(path, options = {}, retries = 0) {
  let attempt = 0;
  while (true) {
    try {
      const response = await fetch(path, options);
      const type = response.headers.get("Content-Type") || "";
      let body;
      if (type.includes("application/json")) body = await response.json();
      else body = await response.text();
      if (!response.ok) {
        const message = body?.message || `请求失败（${response.status}）`;
        throw new ApiError(response.status, body?.code || "request_failed", message);
      }
      return body;
    } catch (error) {
      if (error instanceof ApiError) {
        if (error.status >= 500 && retries > 0 && attempt < retries) {
          attempt += 1;
          await new Promise((resolve) => setTimeout(resolve, Math.min(5000, 450 * 2 ** attempt)));
          continue;
        }
        throw error;
      }
      if (error?.name === "AbortError") throw error;
      if (attempt >= retries) {
        if (error instanceof TypeError) throw new Error("网络连接中断，请检查网络后重试");
        throw error;
      }
      attempt += 1;
      await new Promise((resolve) => setTimeout(resolve, Math.min(5000, 450 * 2 ** attempt)));
    }
  }
}

function authHeaders(extra = {}) {
  return { Authorization: `Bearer ${$("#admin-token").value.trim()}`, ...extra };
}

function switchMode(mode) {
  state.mode = mode;
  const send = mode === "send";
  $("#send-panel").classList.toggle("active", send);
  $("#receive-panel").classList.toggle("active", !send);
  $("#tab-send").classList.toggle("active", send);
  $("#tab-receive").classList.toggle("active", !send);
  $("#tab-send").setAttribute("aria-selected", String(send));
  $("#tab-receive").setAttribute("aria-selected", String(!send));
  if (!send) history.replaceState(null, "", "#receive");
  else history.replaceState(null, "", location.pathname);
}

async function checkStatus() {
  const pill = $("#network-status");
  try {
    const status = await api("/v1/status");
    pill.className = "status-pill online";
    pill.querySelector("span").textContent = navigator.onLine ? "云端服务正常" : "设备离线";
    return status;
  } catch {
    pill.className = "status-pill offline";
    pill.querySelector("span").textContent = "云端服务不可达";
    return null;
  }
}

function setSelectionMessage(message, ok = false) {
  const node = $("#send-selection-message");
  node.textContent = message || "";
  node.className = `inline-message${ok ? " ok" : ""}`;
}

function selectedCipherEstimate(files) {
  let total = 0;
  for (const file of files) {
    const chunks = Math.max(1, Math.ceil(file.size / PLAINTEXT_CHUNK_BYTES));
    total += file.size + chunks * 16;
  }
  return total;
}

function validateSelection(files) {
  if (files.length > MAX_FILES) return `一次最多选择 ${MAX_FILES} 个文件，请分批发送`;
  if (selectedCipherEstimate(files) > MAX_TOTAL_CIPHERTEXT) return "单次传输总大小不能超过 512 MiB，请分批发送";
  for (const file of files) {
    if (file.size > 512 * 1024 * 1024) return `${file.name} 超过单文件 512 MiB 限制`;
  }
  return "";
}

function setFiles(files) {
  const next = Array.from(files || []);
  if (!next.length) {
    setSelectionMessage("已取消选择文件");
    return;
  }
  const combined = [...state.files];
  for (const file of next) {
    if (!combined.some((item) => item.name === file.name && item.size === file.size && item.lastModified === file.lastModified)) combined.push(file);
  }
  const error = validateSelection(combined);
  if (error) {
    setSelectionMessage(error);
    return;
  }
  state.files = combined;
  setSelectionMessage(`已选择 ${next.length} 个文件`, true);
  $("#send-files").value = "";
  renderSelectedFiles();
}

function renderSelectedFiles() {
  const list = $("#send-file-list");
  list.replaceChildren();
  state.files.forEach((file, index) => {
    const row = document.createElement("div");
    row.className = "file-row";
    const icon = document.createElement("span");
    icon.className = "file-icon";
    icon.textContent = (file.name.split(".").pop() || "F").slice(0, 3).toUpperCase();
    const meta = document.createElement("div");
    meta.className = "file-meta";
    const name = document.createElement("strong");
    name.textContent = file.name;
    const detail = document.createElement("span");
    const chunks = Math.max(1, Math.ceil(file.size / PLAINTEXT_CHUNK_BYTES));
    detail.textContent = `${formatBytes(file.size)} · ${chunks} 个加密分片`;
    meta.append(name, detail);
    const remove = document.createElement("button");
    remove.className = "remove-file";
    remove.type = "button";
    remove.textContent = "移除";
    remove.setAttribute("aria-label", `移除 ${file.name}`);
    remove.addEventListener("click", () => {
      if (state.upload?.running) return toast("上传过程中不能修改文件列表", "error");
      state.files.splice(index, 1);
      renderSelectedFiles();
    });
    row.append(icon, meta, remove);
    list.append(row);
  });
  const hasFiles = state.files.length > 0;
  $("#send-summary").hidden = !hasFiles;
  if (hasFiles) {
    const total = state.files.reduce((sum, file) => sum + file.size, 0);
    $("#send-summary-count").textContent = `${state.files.length} 个文件`;
    $("#send-summary-size").textContent = formatBytes(total);
    $("#send-summary-cipher").textContent = formatBytes(selectedCipherEstimate(state.files));
  }
}

function updateProgress(prefix, percent, title, detail) {
  const value = Math.max(0, Math.min(100, Math.round(percent)));
  $(`#${prefix}-progress-card`).hidden = false;
  $(`#${prefix}-progress-percent`).textContent = `${value}%`;
  $(`#${prefix}-progress-bar`).style.width = `${value}%`;
  if (title) $(`#${prefix}-progress-title`).textContent = title;
  if (detail !== undefined) $(`#${prefix}-progress-detail`).textContent = detail;
}

async function checkpointUpload(job) {
  if (job.cancelled) throw new CancelledError();
  if (job.paused) {
    $("#send-stage").textContent = "已暂停";
    $("#send-progress-title").textContent = "上传已暂停，可继续或取消";
    while (job.paused && !job.cancelled) await new Promise((resolve) => setTimeout(resolve, 120));
    $("#send-stage").textContent = "正在上传";
    if (job.cancelled) throw new CancelledError();
  }
}

function buildUploadManifest(files, hashes) {
  return {
    version: 1,
    completionToken: bytesToBase64(randomBytes(32)),
    files: files.map((file, fileIndex) => {
      const fileId = bytesToHex(randomBytes(16));
      const chunkCount = Math.max(1, Math.ceil(file.size / PLAINTEXT_CHUNK_BYTES));
      const chunks = [];
      for (let index = 0; index < chunkCount; index += 1) {
        const offset = index * PLAINTEXT_CHUNK_BYTES;
        const plaintextSize = Math.min(PLAINTEXT_CHUNK_BYTES, Math.max(0, file.size - offset));
        chunks.push({
          index,
          offset,
          plaintextSize,
          ciphertextSize: plaintextSize + 16,
          iv: bytesToBase64(randomBytes(12)),
        });
      }
      return {
        id: fileId,
        index: fileIndex,
        name: file.name,
        mime: file.type || "application/octet-stream",
        size: file.size,
        lastModified: file.lastModified,
        sha256: hashes[fileIndex],
        chunks,
      };
    }),
  };
}

async function startUpload() {
  if (state.upload?.running) return;
  const adminToken = $("#admin-token").value.trim();
  const password = $("#send-password").value;
  if (!adminToken) return toast("请输入发送权限密钥", "error");
  if (password.length < 6) return toast("传输密码至少需要 6 位", "error");
  if (!state.files.length) return toast("请先选择要发送的文件", "error");
  const selectionError = validateSelection(state.files);
  if (selectionError) return toast(selectionError, "error");

  sessionStorage.setItem("suichuan_admin_token", adminToken);
  const job = { running: true, paused: false, cancelled: false, code: "", controller: new AbortController() };
  state.upload = job;
  $("#start-upload").disabled = true;
  $("#send-code-box").hidden = true;
  $("#send-progress-actions").hidden = false;
  $("#pause-upload").textContent = "暂停上传";
  $("#send-stage").textContent = "准备中";
  updateProgress("send", 0, "正在验证发送权限", "检查 Cloudflare Worker 与独立中转空间");
  try {
    await api("/v1/admin/verify", { headers: authHeaders() });
    $("#send-stage").textContent = "本地处理";
    const hashes = [];
    const files = state.files.slice();
    let totalPlain = files.reduce((sum, file) => sum + file.size, 0) || 1;
    let hashedBytes = 0;
    for (const file of files) {
      updateProgress("send", (hashedBytes / totalPlain) * 8, `计算 SHA-256 · ${file.name}`, `${formatBytes(hashedBytes)} / ${formatBytes(totalPlain)}`);
      const digest = await hashFile(file, (ratio) => {
        updateProgress("send", ((hashedBytes + ratio * file.size) / totalPlain) * 8, `计算 SHA-256 · ${file.name}`, "明文只在本机读取，不上传服务器");
      });
      hashes.push(digest);
      hashedBytes += file.size;
    }
    await checkpointUpload(job);
    const manifest = buildUploadManifest(files, hashes);
    const salt = bytesToBase64(randomBytes(16));
    $("#send-stage").textContent = "本地加密";
    updateProgress("send", 9, "派生 AES-256 密钥", "PBKDF2-SHA256 · 250,000 次迭代");
    const key = await deriveTransferKey(password, salt, PBKDF2_ITERATIONS);
    const manifestEnvelope = await encryptManifest(key, manifest, { salt, iterations: PBKDF2_ITERATIONS });
    const proofHash = await sha256Hex(manifest.completionToken);
    const response = await api("/v1/transfers", {
      method: "POST",
      headers: authHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({
        expiresInSeconds: Number($("#send-expiry").value),
        oneTime: $("#one-time").checked,
        completionProofHash: proofHash,
        manifest: manifestEnvelope,
        files: manifest.files.map((file) => ({ id: file.id, chunks: file.chunks.map((chunk) => chunk.ciphertextSize) })),
      }),
    });
    job.code = response.code;
    localStorage.setItem("suichuan_cloud_last_code", response.code);
    $("#send-code").textContent = response.code;
    $("#send-code-box").hidden = false;
    $("#show-last-code").hidden = false;
    const totalCipher = response.totalCiphertextBytes;
    let uploaded = 0;
    $("#send-stage").textContent = "正在上传";
    for (const file of manifest.files) {
      const source = files[file.index];
      for (const chunk of file.chunks) {
        await checkpointUpload(job);
        const plain = new Uint8Array(await source.slice(chunk.offset, chunk.offset + chunk.plaintextSize).arrayBuffer());
        const encrypted = await encryptBytes(key, plain, base64ToBytes(chunk.iv), chunkAad(file.id, chunk.index, chunk.plaintextSize));
        if (encrypted.length !== chunk.ciphertextSize) throw new Error("本地加密分片大小异常");
        await api(`/v1/transfers/${job.code}/files/${file.id}/chunks/${chunk.index}`, {
          method: "PUT",
          headers: authHeaders({ "Content-Type": "application/octet-stream" }),
          body: encrypted,
          signal: job.controller.signal,
        }, 4);
        uploaded += encrypted.length;
        updateProgress("send", 10 + (uploaded / totalCipher) * 88, `正在上传 · ${file.name}`, `已上传 ${formatBytes(uploaded)} / ${formatBytes(totalCipher)} · 分片 ${chunk.index + 1}/${file.chunks.length}`);
      }
    }
    await checkpointUpload(job);
    $("#send-stage").textContent = "确认完成";
    updateProgress("send", 99, "正在确认云端分片", "等待全部密文分片写入完成");
    await api(`/v1/transfers/${job.code}/complete`, { method: "POST", headers: authHeaders() }, 3);
    updateProgress("send", 100, "加密上传完成", "接收方现在可以使用传输码和密码取回文件");
    $("#send-stage").textContent = "已完成";
    job.running = false;
    $("#send-progress-actions").hidden = true;
    state.files = [];
    renderSelectedFiles();
    toast("上传完成，传输码已生成");
  } catch (error) {
    job.running = false;
    if (error instanceof CancelledError || error?.name === "AbortError") {
      $("#send-stage").textContent = "已取消";
      $("#send-progress-title").textContent = "上传已取消";
      $("#send-progress-detail").textContent = "正在尽力删除已上传的加密分片";
      try {
        if (job.code) await api(`/v1/transfers/${job.code}`, { method: "DELETE", headers: authHeaders() }, 3);
        $("#send-progress-detail").textContent = "任务已取消，云端分片已请求销毁";
      } catch {
        $("#send-progress-detail").textContent = "任务已取消；网络恢复后可在管理清理接口中销毁残留分片";
      }
      toast("上传已取消");
    } else {
      $("#send-stage").textContent = "上传中断";
      $("#send-progress-title").textContent = "上传未完成";
      $("#send-progress-detail").textContent = friendlyError(error);
      toast(friendlyError(error), "error");
    }
    $("#send-progress-actions").hidden = true;
  } finally {
    $("#start-upload").disabled = false;
  }
}

function abortUploadForDelete() {
  const job = state.upload;
  if (!job?.running) return;
  job.cancelled = true;
  job.paused = false;
  job.controller.abort();
}

async function togglePause() {
  const job = state.upload;
  if (!job?.running) return;
  job.paused = !job.paused;
  $("#pause-upload").textContent = job.paused ? "继续上传" : "暂停上传";
  if (!job.paused) $("#send-stage").textContent = "正在上传";
}

async function copyText(value, successMessage) {
  try {
    await navigator.clipboard.writeText(value);
    toast(successMessage);
  } catch {
    toast("浏览器未允许自动复制，请长按传输码复制", "error");
  }
}

function normalizeCode(value) {
  return String(value || "").toUpperCase().replace(/[^A-Z2-9]/g, "").slice(0, 12);
}

function setReceiveError(message) {
  const node = $("#receive-code")?.parentElement?.parentElement;
  let line = $("#receive-error");
  if (!line) {
    line = document.createElement("p");
    line.id = "receive-error";
    line.className = "inline-message";
    node?.append(line);
  }
  line.textContent = message || "";
}

function updateExpiryBadge() {
  if (!state.receive?.metadata) return;
  const remaining = Number(state.receive.metadata.expiresAt) - Date.now();
  $("#receive-expiry-badge").textContent = remaining > 0 ? `剩余 ${formatRemaining(remaining)}` : "传输已过期";
}

async function validateTransferCode(rawCode, { restore = false } = {}) {
  const code = normalizeCode(rawCode);
  $("#receive-code").value = code;
  setReceiveError("");
  if (code.length !== 12) {
    setReceiveError("请输入完整的 12 位传输码");
    return;
  }
  $("#validate-code").disabled = true;
  $("#validate-code").textContent = "正在查找…";
  try {
    const metadata = await api(`/v1/transfers/${code}`, {}, 2);
    state.receive = { code, metadata, key: null, manifest: null, downloading: false, cancelled: false, controller: null };
    sessionStorage.setItem("suichuan_receive_code", code);
    history.replaceState(null, "", `?code=${code}#receive`);
    $("#code-entry").hidden = true;
    $("#change-code").hidden = false;
    $("#transfer-preview").hidden = false;
    $("#receive-manifest").hidden = true;
    $("#unlock-box").hidden = false;
    $("#receive-progress-card").hidden = true;
    $("#receive-actions-mobile").hidden = true;
    $("#receive-status-badge").textContent = metadata.oneTime && metadata.status === "downloading" ? "一次性传输 · 下载中" : "已找到加密传输";
    $("#receive-one-time-badge").textContent = metadata.oneTime ? "一次性下载 · 完成后销毁" : "有效期内可重复下载";
    updateExpiryBadge();
    clearInterval(state.expiryTimer);
    state.expiryTimer = setInterval(updateExpiryBadge, 1000);
    if (restore) toast("已恢复传输状态，请重新输入密码解锁");
    else toast("传输码验证成功");
  } catch (error) {
    state.receive = null;
    setReceiveError(friendlyError(error));
    toast(friendlyError(error), "error");
  } finally {
    $("#validate-code").disabled = false;
    $("#validate-code").textContent = "查找传输";
  }
}

function resetReceive() {
  clearInterval(state.expiryTimer);
  state.receive = null;
  sessionStorage.removeItem("suichuan_receive_code");
  history.replaceState(null, "", "#receive");
  $("#receive-code").value = "";
  $("#change-code").hidden = true;
  $("#code-entry").hidden = false;
  $("#transfer-preview").hidden = true;
  $("#receive-progress-card").hidden = true;
  setReceiveError("");
}

function validateManifestMatchesMetadata(manifest, metadata) {
  if (!Array.isArray(manifest.files) || manifest.files.length !== metadata.files.length) throw new Error("加密文件清单与云端清单不一致");
  for (let index = 0; index < manifest.files.length; index += 1) {
    const file = manifest.files[index];
    const serverFile = metadata.files[index];
    if (file.id !== serverFile.id || file.index !== index || !Array.isArray(file.chunks) || file.chunks.length !== serverFile.chunks.length) {
      throw new Error("加密文件清单与云端清单不一致");
    }
    for (let chunkIndex = 0; chunkIndex < file.chunks.length; chunkIndex += 1) {
      const chunk = file.chunks[chunkIndex];
      const serverChunk = serverFile.chunks[chunkIndex];
      if (chunk.index !== serverChunk.index || chunk.ciphertextSize !== serverChunk.size) {
        throw new Error("加密分片信息与云端不一致");
      }
    }
  }
  return manifest;
}

async function unlockTransfer() {
  const receive = state.receive;
  if (!receive) return;
  const password = $("#receive-password").value;
  if (password.length < 6) return toast("请输入完整传输密码", "error");
  $("#unlock-transfer").disabled = true;
  $("#unlock-transfer").textContent = "正在本地解锁…";
  try {
    const envelope = receive.metadata.manifest;
    if (envelope.kdf !== "PBKDF2-SHA256" || envelope.cipher !== "AES-256-GCM") throw new Error("不支持的加密格式");
    const key = await deriveTransferKey(password, envelope.salt, Number(envelope.iterations));
    const manifest = validateManifestMatchesMetadata(await decryptManifest(key, envelope), receive.metadata);
    receive.key = key;
    receive.manifest = manifest;
    $("#receive-password").value = "";
    $("#unlock-box").hidden = true;
    $("#receive-manifest").hidden = false;
    renderReceiveManifest();
    $("#receive-actions-mobile").hidden = false;
    $("#download-all-mobile").hidden = false;
    $("#download-all-mobile").disabled = false;
    $("#download-all-mobile").textContent = "下载全部并校验";
    toast("文件清单已在本机解锁");
  } catch (error) {
    toast(friendlyError(error), "error");
  } finally {
    $("#unlock-transfer").disabled = false;
    $("#unlock-transfer").textContent = "解锁文件清单";
  }
}

function renderReceiveManifest() {
  const receive = state.receive;
  const list = $("#receive-file-list");
  list.replaceChildren();
  const total = receive.manifest.files.reduce((sum, file) => sum + file.size, 0);
  $("#receive-file-summary").textContent = `${receive.manifest.files.length} 个文件`;
  $("#receive-size-summary").textContent = formatBytes(total);
  receive.manifest.files.forEach((file) => {
    const row = document.createElement("div");
    row.className = "file-row";
    const icon = document.createElement("span");
    icon.className = "file-icon";
    icon.textContent = (file.name.split(".").pop() || "F").slice(0, 3).toUpperCase();
    const meta = document.createElement("div");
    meta.className = "file-meta";
    const name = document.createElement("strong");
    name.textContent = file.name;
    const detail = document.createElement("span");
    detail.textContent = `${formatBytes(file.size)} · ${file.chunks.length} 个分片 · SHA-256 ${file.sha256.slice(0, 12)}…`;
    meta.append(name, detail);
    const button = document.createElement("button");
    button.className = "row-download";
    button.type = "button";
    button.textContent = "下载此文件";
    button.addEventListener("click", () => runDownload([file], false));
    row.append(icon, meta, button);
    list.append(row);
  });
}

function saveBlob(parts, file) {
  const blob = new Blob(parts, { type: file.mime || "application/octet-stream" });
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = String(file.name || "download.bin").replace(/[\\/:*?"<>|]/g, "_");
  link.rel = "noopener";
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

async function fetchEncryptedChunk(receive, fileId, index, controller) {
  let lastError;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    try {
      const response = await fetch(`/v1/transfers/${receive.code}/files/${fileId}/chunks/${index}`, {
        cache: "no-store",
        signal: controller.signal,
      });
      if (!response.ok) {
        let body = null;
        try { body = await response.json(); } catch {}
        throw new ApiError(response.status, body?.code || "chunk_failed", body?.message || "分片下载失败");
      }
      return new Uint8Array(await response.arrayBuffer());
    } catch (error) {
      if (error instanceof CancelledError || error?.name === "AbortError") throw new CancelledError();
      if (error instanceof ApiError && error.status < 500) throw error;
      lastError = error;
      if (attempt < 3) {
        $("#receive-progress-detail").textContent = `网络中断，正在重试分片（${attempt + 1}/3）…`;
        await new Promise((resolve) => setTimeout(resolve, 600 * 2 ** attempt));
      }
    }
  }
  throw new Error(lastError?.message || "分片下载多次失败，请检查网络后重试");
}

async function downloadSelectedFiles(files, fullTransfer) {
  const receive = state.receive;
  if (!receive?.manifest || receive.downloading) return;
  receive.downloading = true;
  receive.cancelled = false;
  receive.controller = new AbortController();
  $("#receive-progress-actions").hidden = false;
  $("#receive-progress-card").hidden = false;
  $("#download-all-mobile").disabled = true;
  const totalBytes = files.reduce((sum, file) => sum + file.size, 0) || 1;
  let completedBytes = 0;
  updateProgress("receive", 0, fullTransfer ? "准备下载全部文件" : `准备下载 · ${files[0].name}`, "加密分片将逐个下载并在本机解密");
  try {
    for (const file of files) {
      const parts = [];
      const hash = new Sha256();
      const sortedChunks = file.chunks.slice().sort((a, b) => a.index - b.index);
      for (const chunk of sortedChunks) {
        if (receive.cancelled) throw new CancelledError();
        $("#receive-progress-title").textContent = `下载并解密 · ${file.name}`;
        $("#receive-progress-detail").textContent = `分片 ${chunk.index + 1}/${sortedChunks.length} · 已还原 ${formatBytes(completedBytes)} / ${formatBytes(totalBytes)}`;
        const encrypted = await fetchEncryptedChunk(receive, file.id, chunk.index, receive.controller);
        if (encrypted.length !== chunk.ciphertextSize) throw new Error("下载到的加密分片大小异常");
        const plain = await decryptBytes(
          receive.key,
          encrypted,
          base64ToBytes(chunk.iv),
          chunkAad(file.id, chunk.index, chunk.plaintextSize),
        );
        if (plain.length !== chunk.plaintextSize) throw new Error("解密后的分片大小异常");
        hash.update(plain);
        parts.push(plain);
        completedBytes += plain.length;
        updateProgress("receive", (completedBytes / totalBytes) * 100, `下载并解密 · ${file.name}`, `已还原 ${formatBytes(completedBytes)} / ${formatBytes(totalBytes)}`);
      }
      const digest = hash.digestHex();
      if (digest !== file.sha256) throw new Error(`${file.name} 的 SHA-256 校验失败，文件未保存`);
      saveBlob(parts, file);
      toast(`${file.name} 已校验并交给浏览器保存`);
    }
    if (fullTransfer) {
      $("#receive-progress-title").textContent = "正在确认完整下载";
      $("#receive-progress-detail").textContent = receive.metadata.oneTime ? "正在销毁一次性云端分片" : "所有文件已通过 SHA-256 校验";
      updateProgress("receive", 100, "正在确认完整下载", receive.metadata.oneTime ? "正在销毁一次性云端分片" : "正在记录下载完成状态");
      const result = await api(`/v1/transfers/${receive.code}/downloaded`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ completionToken: receive.manifest.completionToken }),
      }, 3);
      if (result.destroyed) {
        $("#receive-status-badge").textContent = result.alreadyDestroyed ? "一次性传输已销毁" : "下载完成 · 云端已销毁";
        $("#receive-one-time-badge").textContent = "传输码已失效";
        $("#receive-download-note").textContent = "一次性传输已完整下载，Cloudflare KV 中的全部分片已销毁。";
        sessionStorage.removeItem("suichuan_receive_code");
        $("#download-all-mobile").hidden = true;
      } else {
        $("#receive-status-badge").textContent = "下载完成 · 可重复下载";
        $("#download-all-mobile").disabled = false;
        $("#download-all-mobile").textContent = "重新下载全部文件";
      }
      updateProgress("receive", 100, "下载完成", result.destroyed ? "文件已保存；一次性传输已销毁" : "全部文件已通过 SHA-256 校验并保存");
      toast(result.destroyed ? "下载完成，一次性传输已销毁" : "下载完成，文件校验一致");
    } else {
      $("#download-all-mobile").disabled = false;
    }
  } catch (error) {
    if (error instanceof CancelledError) {
      updateProgress("receive", 0, "下载已取消", "未完成校验的文件不会保存，也不会触发一次性销毁");
      toast("下载已取消");
    } else {
      $("#receive-progress-title").textContent = "下载失败";
      $("#receive-progress-detail").textContent = friendlyError(error);
      toast(friendlyError(error), "error");
    }
    $("#download-all-mobile").disabled = false;
  } finally {
    receive.downloading = false;
    receive.controller = null;
    $("#receive-progress-actions").hidden = true;
  }
}

function runDownload(files, fullTransfer) {
  downloadSelectedFiles(files, fullTransfer).catch((error) => toast(friendlyError(error), "error"));
}

function cancelDownload() {
  if (!state.receive?.downloading) return;
  state.receive.cancelled = true;
  state.receive.controller?.abort();
}

async function showLastCode() {
  const code = localStorage.getItem("suichuan_cloud_last_code");
  if (!code) return toast("当前浏览器没有上次传输码");
  switchMode("receive");
  await validateTransferCode(code);
}

function bindEvents() {
  $("#tab-send").addEventListener("click", () => switchMode("send"));
  $("#tab-receive").addEventListener("click", () => switchMode("receive"));
  $("#send-drop").addEventListener("click", () => $("#send-files").click());
  $("#send-drop").addEventListener("keydown", (event) => {
    if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      $("#send-files").click();
    }
  });
  $("#send-files").addEventListener("change", (event) => setFiles(event.target.files));
  $("#send-files").addEventListener("cancel", () => setSelectionMessage("已取消选择文件"));
  for (const name of ["dragenter", "dragover"]) {
    $("#send-drop").addEventListener(name, (event) => {
      event.preventDefault();
      $("#send-drop").classList.add("dragging");
    });
  }
  $("#send-drop").addEventListener("dragleave", () => $("#send-drop").classList.remove("dragging"));
  $("#send-drop").addEventListener("drop", (event) => {
    event.preventDefault();
    $("#send-drop").classList.remove("dragging");
    setFiles(event.dataTransfer.files);
  });
  $("#start-upload").addEventListener("click", () => startUpload().catch((error) => toast(friendlyError(error), "error")));
  $("#pause-upload").addEventListener("click", togglePause);
  $("#cancel-upload").addEventListener("click", abortUploadForDelete);
  $("#copy-send-code").addEventListener("click", () => copyText($("#send-code").textContent, "传输码已复制"));
  $("#show-last-code").addEventListener("click", () => showLastCode().catch((error) => toast(friendlyError(error), "error")));
  $("#validate-code").addEventListener("click", () => validateTransferCode($("#receive-code").value));
  $("#receive-code").addEventListener("input", (event) => { event.target.value = normalizeCode(event.target.value); });
  $("#receive-code").addEventListener("keydown", (event) => { if (event.key === "Enter") validateTransferCode(event.target.value); });
  $("#change-code").addEventListener("click", resetReceive);
  $("#unlock-transfer").addEventListener("click", () => unlockTransfer().catch((error) => toast(friendlyError(error), "error")));
  $("#receive-password").addEventListener("keydown", (event) => { if (event.key === "Enter") unlockTransfer(); });
  $("#download-all-mobile").addEventListener("click", () => {
    if (state.receive?.manifest) runDownload(state.receive.manifest.files.slice(), true);
  });
  $("#cancel-download").addEventListener("click", cancelDownload);
  window.addEventListener("online", checkStatus);
  window.addEventListener("offline", checkStatus);
  window.addEventListener("beforeunload", () => {
    if (state.receive?.downloading) state.receive.controller?.abort();
  });
}

async function restore() {
  const savedAdmin = sessionStorage.getItem("suichuan_admin_token");
  if (savedAdmin) $("#admin-token").value = savedAdmin;
  $("#admin-token").addEventListener("input", (event) => {
    const value = event.target.value.trim();
    if (value) sessionStorage.setItem("suichuan_admin_token", value);
    else sessionStorage.removeItem("suichuan_admin_token");
  });
  if (localStorage.getItem("suichuan_cloud_last_code")) $("#show-last-code").hidden = false;
  const queryCode = new URLSearchParams(location.search).get("code");
  const savedCode = sessionStorage.getItem("suichuan_receive_code");
  const code = normalizeCode(queryCode || savedCode || "");
  if (location.hash === "#receive" || queryCode || savedCode) {
    switchMode("receive");
    if (code.length === 12) await validateTransferCode(code, { restore: true });
  }
}

bindEvents();
checkStatus();
restore().catch(() => {});
