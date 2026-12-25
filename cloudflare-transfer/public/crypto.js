const encoder = new TextEncoder();
const decoder = new TextDecoder();

export const PBKDF2_ITERATIONS = 250_000;
export const PLAINTEXT_CHUNK_BYTES = 12 * 1024 * 1024;
export const MANIFEST_AAD = "SUICHUAN-CLOUDRANSFER-MANIFEST-V1";

export function randomBytes(length) {
  const bytes = new Uint8Array(length);
  const stride = 65_536;
  for (let offset = 0; offset < bytes.length; offset += stride) {
    crypto.getRandomValues(bytes.subarray(offset, Math.min(bytes.length, offset + stride)));
  }
  return bytes;
}

export function bytesToHex(bytes) {
  return Array.from(new Uint8Array(bytes), (value) => value.toString(16).padStart(2, "0")).join("");
}

export function bytesToBase64(bytes) {
  const data = new Uint8Array(bytes);
  let binary = "";
  const stride = 0x8000;
  for (let offset = 0; offset < data.length; offset += stride) {
    binary += String.fromCharCode(...data.subarray(offset, offset + stride));
  }
  return btoa(binary);
}

export function base64ToBytes(value) {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

export async function sha256Hex(bytes) {
  const input = typeof bytes === "string" ? encoder.encode(bytes) : bytes;
  return bytesToHex(await crypto.subtle.digest("SHA-256", input));
}

export async function deriveTransferKey(password, saltBase64, iterations = PBKDF2_ITERATIONS) {
  if (typeof password !== "string" || password.length < 6) throw new Error("传输密码至少需要 6 位");
  const material = await crypto.subtle.importKey("raw", encoder.encode(password), "PBKDF2", false, ["deriveKey"]);
  return crypto.subtle.deriveKey(
    { name: "PBKDF2", hash: "SHA-256", salt: base64ToBytes(saltBase64), iterations },
    material,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

export function chunkAad(fileId, index, plaintextSize) {
  return encoder.encode(`SUICHUAN-CLOUDRANSFER-CHUNK-V1|${fileId}|${index}|${plaintextSize}`);
}

export async function encryptBytes(key, bytes, iv, additionalData) {
  const encrypted = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData, tagLength: 128 },
    key,
    bytes,
  );
  return new Uint8Array(encrypted);
}

export async function decryptBytes(key, bytes, iv, additionalData) {
  try {
    const decrypted = await crypto.subtle.decrypt(
      { name: "AES-GCM", iv, additionalData, tagLength: 128 },
      key,
      bytes,
    );
    return new Uint8Array(decrypted);
  } catch {
    throw new Error("密码不正确，或文件密文已损坏");
  }
}

export async function encryptManifest(key, manifest, { salt, iterations = PBKDF2_ITERATIONS } = {}) {
  const iv = randomBytes(12);
  const plaintext = encoder.encode(JSON.stringify(manifest));
  const ciphertext = await encryptBytes(key, plaintext, iv, encoder.encode(MANIFEST_AAD));
  return {
    version: 1,
    kdf: "PBKDF2-SHA256",
    cipher: "AES-256-GCM",
    iterations,
    salt,
    iv: bytesToBase64(iv),
    ciphertext: bytesToBase64(ciphertext),
  };
}

export async function decryptManifest(key, envelope) {
  try {
    const plaintext = await decryptBytes(
      key,
      base64ToBytes(envelope.ciphertext),
      base64ToBytes(envelope.iv),
      encoder.encode(MANIFEST_AAD),
    );
    return JSON.parse(decoder.decode(plaintext));
  } catch {
    throw new Error("传输密码不正确");
  }
}

const K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

function rotateRight(value, count) {
  return (value >>> count) | (value << (32 - count));
}

export class Sha256 {
  constructor() {
    this.state = new Uint32Array([
      0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]);
    this.buffer = new Uint8Array(64);
    this.bufferLength = 0;
    this.totalBytes = 0;
    this.words = new Uint32Array(64);
    this.finished = false;
  }

  update(input) {
    if (this.finished) throw new Error("SHA-256 已完成");
    const data = input instanceof Uint8Array ? input : new Uint8Array(input);
    this.totalBytes += data.length;
    let offset = 0;
    if (this.bufferLength > 0) {
      const needed = Math.min(64 - this.bufferLength, data.length);
      this.buffer.set(data.subarray(0, needed), this.bufferLength);
      this.bufferLength += needed;
      offset += needed;
      if (this.bufferLength === 64) {
        this.#compress(this.buffer, 0);
        this.bufferLength = 0;
      }
    }
    while (offset + 64 <= data.length) {
      this.#compress(data, offset);
      offset += 64;
    }
    if (offset < data.length) {
      this.buffer.set(data.subarray(offset), 0);
      this.bufferLength = data.length - offset;
    }
    return this;
  }

  digestHex() {
    if (!this.finished) {
      const bitLength = BigInt(this.totalBytes) * 8n;
      const paddingLength = this.bufferLength < 56 ? 56 - this.bufferLength : 120 - this.bufferLength;
      const padding = new Uint8Array(paddingLength);
      padding[0] = 0x80;
      const lengthBytes = new Uint8Array(8);
      for (let index = 0; index < 8; index += 1) {
        lengthBytes[7 - index] = Number((bitLength >> BigInt(index * 8)) & 0xffn);
      }
      this.update(padding);
      this.update(lengthBytes);
      this.finished = true;
    }
    return Array.from(this.state, (value) => (value >>> 0).toString(16).padStart(8, "0")).join("");
  }

  #compress(data, offset) {
    const w = this.words;
    for (let index = 0; index < 16; index += 1) {
      const position = offset + index * 4;
      w[index] = ((data[position] << 24) | (data[position + 1] << 16) | (data[position + 2] << 8) | data[position + 3]) >>> 0;
    }
    for (let index = 16; index < 64; index += 1) {
      const s0 = rotateRight(w[index - 15], 7) ^ rotateRight(w[index - 15], 18) ^ (w[index - 15] >>> 3);
      const s1 = rotateRight(w[index - 2], 17) ^ rotateRight(w[index - 2], 19) ^ (w[index - 2] >>> 10);
      w[index] = (w[index - 16] + s0 + w[index - 7] + s1) >>> 0;
    }
    let [a, b, c, d, e, f, g, h] = this.state;
    for (let index = 0; index < 64; index += 1) {
      const s1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25);
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + s1 + ch + K[index] + w[index]) >>> 0;
      const s0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22);
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (s0 + maj) >>> 0;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }
    this.state[0] = (this.state[0] + a) >>> 0;
    this.state[1] = (this.state[1] + b) >>> 0;
    this.state[2] = (this.state[2] + c) >>> 0;
    this.state[3] = (this.state[3] + d) >>> 0;
    this.state[4] = (this.state[4] + e) >>> 0;
    this.state[5] = (this.state[5] + f) >>> 0;
    this.state[6] = (this.state[6] + g) >>> 0;
    this.state[7] = (this.state[7] + h) >>> 0;
  }
}

export async function hashFile(file, onProgress) {
  const hash = new Sha256();
  const step = 2 * 1024 * 1024;
  let processed = 0;
  while (processed < file.size) {
    const end = Math.min(file.size, processed + step);
    hash.update(new Uint8Array(await file.slice(processed, end).arrayBuffer()));
    processed = end;
    if (onProgress) onProgress(processed / Math.max(1, file.size));
  }
  if (file.size === 0) hash.update(new Uint8Array(0));
  return hash.digestHex();
}
