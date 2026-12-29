// All requests are intercepted. No deployed Worker or credentials are used.
import { chromium } from "playwright-core";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

const browser = await chromium.launch({
  executablePath: process.env.CHROME_PATH || "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
  headless: true
});
try {
  const page = await browser.newPage();
  const api = [], errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.route("**/*", async route => {
    const path = new URL(route.request().url()).pathname;
    if (path.startsWith("/v1/")) api.push(path);
    if (!["/", "/app.js", "/styles.css", "/crypto.js"].includes(path)) return route.abort();
    const file = path === "/" ? "/index.html" : path;
    await route.fulfill({path: fileURLToPath(new URL("../public"+file,import.meta.url))});
  });
  await page.goto("https://local.test/");
  await page.evaluate(()=>sessionStorage.setItem("suichuan_receive_code","ABCDEFGHJKLM"));
  await page.reload();
  await page.locator("#tab-receive").click();
  await page.locator("#tab-send").click();
  await page.context().setOffline(true);
  await page.getByText("设备离线",{exact:true}).waitFor({timeout:3000});
  await page.context().setOffline(false);
  await page.getByText("设备联网",{exact:true}).waitFor({timeout:3000});
  await page.waitForTimeout(1100);
  assert.deepEqual(errors,[]);
  assert.deepEqual(api,[]);
  console.log("Chrome", browser.version(), "idle API requests:",api.length);
} finally {
  await browser.close();
}
