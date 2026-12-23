#!/usr/bin/env node
/**
 * Runs the formal <Launchers /> + S1 dynamic verification bundle in headless Chromium
 * (Playwright) and writes verify-dock-motion-chromium.json.
 *
 * Usage: node chromium-verify-dock.mjs <work_dir> <out_json>
 */
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire("/opt/skynet/client/package.json");
const { chromium } = require("playwright-core");

const workDir = process.argv[2];
const outJson = process.argv[3];
if (!workDir || !outJson) {
    console.error("Usage: node chromium-verify-dock.mjs <work_dir> <out_json>");
    process.exit(2);
}

const MIME = {
    ".html": "text/html; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".webp": "image/webp",
    ".png": "image/png",
};

const server = http.createServer((req, res) => {
    const clean = (req.url || "/").split("?")[0];
    const rel =
        clean === "/" ? "wk-verify-dock.html" : clean.replace(/^\/+/, "");
    const full = path.join(workDir, rel);
    if (!fs.existsSync(full) || !fs.statSync(full).isFile()) {
        res.writeHead(404);
        res.end("not found");
        return;
    }
    const ext = path.extname(full);
    res.writeHead(200, {
        "Content-Type": MIME[ext] || "application/octet-stream",
    });
    fs.createReadStream(full).pipe(res);
});

await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const port = server.address().port;

const browser = await chromium.launch({
    headless: true,
    args: ["--use-gl=angle", "--use-angle=swiftshader", "--enable-webgl"],
});
try {
    const context = await browser.newContext({
        viewport: { width: 1280, height: 800 },
        deviceScaleFactor: 2,
    });
    const page = await context.newPage();
    page.on("console", (msg) => {
        const text = msg.text();
        if (text.startsWith("FATAL:")) console.error(text);
    });
    await page.goto(`http://127.0.0.1:${port}/wk-verify-dock.html`, {
        waitUntil: "load",
    });
    await page.waitForFunction(
        () => Boolean(window.__verifyDockResult || window.__verifyDockError),
        undefined,
        { timeout: 180000 },
    );
    const err = await page.evaluate(() => window.__verifyDockError ?? null);
    if (err) throw new Error(err);
    const result = await page.evaluate(() => window.__verifyDockResult);
    fs.writeFileSync(outJson, JSON.stringify(result, null, 2));
    console.log(`[CHROMIUM] Saved ${outJson}`);
} finally {
    await browser.close();
    server.close();
}
