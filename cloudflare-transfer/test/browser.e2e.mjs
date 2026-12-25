import { chromium } from "playwright-core";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";

const baseUrl = process.env.TRANSFER_TEST_BASE_URL || "http://127.0.0.1:8788";
const adminToken = process.env.FILE_TRANSFER_ADMIN_TOKEN;
const edgePath = process.env.EDGE_PATH || "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
if (!adminToken) throw new Error("FILE_TRANSFER_ADMIN_TOKEN is required");

const browser = await chromium.launch({ executablePath: edgePath, headless: true });
const context = await browser.newContext({
  viewport: { width: 390, height: 844 },
  acceptDownloads: true,
  locale: "zh-CN",
});
const page = await context.newPage();
const consoleErrors = [];
const pageErrors = [];
let expectingDestroyedProbe = false;
page.on("console", (message) => {
  if (message.type() === "error" && !(expectingDestroyedProbe && message.text().includes("410"))) {
    consoleErrors.push(message.text());
  }
});
page.on("pageerror", (error) => pageErrors.push(error.message));

async function waitForUpload() {
  await page.waitForFunction(() => document.querySelector("#send-stage")?.textContent === "已完成", null, { timeout: 120_000 });
  const code = await page.locator("#send-code").textContent();
  assert.match(code, /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{12}$/);
  return code;
}

async function enterTransfer(code) {
  await page.locator("#tab-receive").click();
  if (await page.locator("#receive-code").isHidden()) {
    await page.locator("#change-code").click();
  }
  await page.locator("#receive-code").fill(code);
  await page.locator("#validate-code").click();
  await page.locator("#unlock-box").waitFor({ state: "visible", timeout: 20_000 });
}

async function downloadSingleAndCompare(expectedBytes) {
  const downloadPromise = page.waitForEvent("download", { timeout: 120_000 });
  await page.locator("#download-all-mobile").click();
  const download = await downloadPromise;
  const downloadedPath = await download.path();
  const actual = await readFile(downloadedPath);
  assert.deepEqual(actual, expectedBytes);
  return download;
}

try {
  await page.goto(baseUrl, { waitUntil: "networkidle" });
  await page.waitForFunction(() => document.querySelector("#network-status")?.classList.contains("online"));
  assert.equal(await page.locator("#network-status span").textContent(), "云端服务正常");

  // 普通文档：一次性下载、错误密码、刷新恢复、销毁后失效。
  const documentBytes = Buffer.from("Cloudflare 外网传输浏览器验收\n普通文档内容保持不变。\n", "utf8");
  await page.locator("#admin-token").fill(adminToken);
  await page.locator("#send-password").fill("browser-test-password");
  await page.locator("#send-expiry").selectOption("3600");
  await page.locator("#one-time").check();
  await page.locator("#send-files").setInputFiles({
    name: "验收文档.txt",
    mimeType: "text/plain",
    buffer: documentBytes,
  });
  await page.locator("#start-upload").click();
  const oneTimeCode = await waitForUpload();
  await enterTransfer(oneTimeCode);
  await page.reload({ waitUntil: "networkidle" });
  await page.locator("#unlock-box").waitFor({ state: "visible", timeout: 20_000 });
  assert.equal(await page.locator("#receive-code").inputValue(), oneTimeCode);

  await page.locator("#receive-password").fill("wrong-password");
  await page.locator("#unlock-transfer").click();
  await page.waitForFunction(() => document.querySelector("#toast")?.textContent.includes("传输密码不正确"));
  assert.equal(await page.locator("#receive-manifest").isHidden(), true);
  await page.locator("#receive-password").fill("browser-test-password");
  await page.locator("#unlock-transfer").click();
  await page.locator("#receive-manifest").waitFor({ state: "visible" });
  assert.ok((await page.locator("#receive-file-list").textContent()).includes("验收文档.txt"));
  await downloadSingleAndCompare(documentBytes);
  await page.waitForFunction(() => document.querySelector("#receive-status-badge")?.textContent.includes("云端已销毁"), null, { timeout: 30_000 });
  expectingDestroyedProbe = true;
  const destroyedLookupStatus = await page.evaluate(async (code) => (await fetch(`/v1/transfers/${code}`)).status, oneTimeCode);
  expectingDestroyedProbe = false;
  assert.equal(destroyedLookupStatus, 410);

  // 多文件与超过 25 MiB 的文件：全部经浏览器 Web Crypto 加密、上传、下载、解密、校验。
  const largeBytes = Buffer.alloc(27 * 1024 * 1024 + 321);
  for (let index = 0; index < largeBytes.length; index += 1) largeBytes[index] = (index * 13 + 7) & 255;
  const secondBytes = Buffer.from("第二个文件：顺序必须保持不变。", "utf8");
  await page.locator("#tab-send").click();
  await page.locator("#send-password").fill("browser-test-password");
  await page.locator("#send-files").setInputFiles([
    { name: "01-说明.txt", mimeType: "text/plain", buffer: secondBytes },
    { name: "02-large-27MiB.bin", mimeType: "application/octet-stream", buffer: largeBytes },
    { name: "03-结尾.txt", mimeType: "text/plain", buffer: Buffer.from("last") },
  ]);
  await page.locator("#one-time").uncheck();
  await page.locator("#start-upload").click();
  const multiCode = await waitForUpload();
  await enterTransfer(multiCode);
  await page.locator("#receive-password").fill("browser-test-password");
  await page.locator("#unlock-transfer").click();
  await page.locator("#receive-manifest").waitFor({ state: "visible" });
  const receivedNames = await page.locator("#receive-file-list .file-meta strong").allTextContents();
  assert.deepEqual(receivedNames, ["01-说明.txt", "02-large-27MiB.bin", "03-结尾.txt"]);

  const downloads = [];
  page.on("download", (download) => downloads.push(download));
  await page.locator("#download-all-mobile").click();
  await page.waitForFunction(() => document.querySelector("#receive-progress-title")?.textContent === "下载完成", null, { timeout: 180_000 });
  const deadline = Date.now() + 30_000;
  while (downloads.length < 3 && Date.now() < deadline) await page.waitForTimeout(100);
  assert.equal(downloads.length, 3);
  const expected = [secondBytes, largeBytes, Buffer.from("last")];
  for (let index = 0; index < downloads.length; index += 1) {
    const actual = await readFile(await downloads[index].path());
    assert.deepEqual(actual, expected[index], `download ${index + 1}`);
  }
  assert.ok((await page.locator("#receive-status-badge").textContent()).includes("可重复下载"));

  assert.deepEqual(pageErrors, [], `page errors: ${pageErrors.join("\n")}`);
  assert.deepEqual(consoleErrors, [], `console errors: ${consoleErrors.join("\n")}`);
  console.log(JSON.stringify({
    ok: true,
    viewport: "390x844",
    oneTimeCode,
    multiCode,
    filesVerified: 4,
    largeFileBytes: largeBytes.length,
    consoleErrors: 0,
    pageErrors: 0,
  }));
} finally {
  await browser.close();
}
