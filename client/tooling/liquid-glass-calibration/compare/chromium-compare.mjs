#!/usr/bin/env node
/**
 * Runs the formal A (S1) vs B (LiquidUI) full-viewport capture & performance suite
 * on the local macOS host using hardware-accelerated Google Chrome / Chromium via Playwright
 * (explicitly NOT Docker SwiftShader). Records UNMASKED_RENDERER_WEBGL and forces sRGB color profile.
 *
 * Usage: node chromium-compare.mjs <url> <out_json> <snap_dir>
 */
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { chromium } = require("../../../node_modules/playwright-core");

const [url, outJson, snapDir] = process.argv.slice(2);
if (!url || !outJson || !snapDir) {
    console.error(
        "Usage: node chromium-compare.mjs <url> <out_json> <snap_dir>",
    );
    process.exit(2);
}

fs.mkdirSync(snapDir, { recursive: true });

function resolveLocalChromeExecutable() {
    const candidates = [
        process.env.COMPARE_CHROME_BIN,
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ].filter(Boolean);
    for (const candidate of candidates) {
        if (fs.existsSync(candidate)) return candidate;
    }
    return undefined;
}

const executablePath = resolveLocalChromeExecutable();
const launchArgs = [
    "--use-gl=angle",
    "--use-angle=metal",
    "--enable-webgl",
    "--ignore-gpu-blocklist",
    "--force-color-profile=srgb",
];

const browser = await chromium.launch({
    executablePath,
    headless: true,
    args: launchArgs,
});

try {
    const context = await browser.newContext({
        viewport: { width: 1280, height: 800 },
        deviceScaleFactor: 2,
    });
    const page = await context.newPage();

    const pageErrors = [];
    page.on("pageerror", (err) => {
        pageErrors.push(String(err));
        console.error("[CHROMIUM-COMPARE] pageerror:", err);
    });
    page.on("console", (msg) => {
        const text = msg.text();
        if (
            text.startsWith("[COMPARE]") ||
            text.startsWith("[PERF]") ||
            msg.type() === "error"
        ) {
            console.log(`[CHROMIUM] ${text}`);
        }
    });

    await page.exposeFunction("__chromiumHostResize", async (width, height) => {
        await page.setViewportSize({ width, height });
        return true;
    });

    await page.exposeFunction(
        "__chromiumHostSnapshot",
        async (relPath, width, height) => {
            const fullPath = path.join(snapDir, relPath);
            fs.mkdirSync(path.dirname(fullPath), { recursive: true });
            await page.screenshot({
                path: fullPath,
                clip: { x: 0, y: 0, width, height },
                type: "png",
                animations: "allow",
            });
            return fullPath;
        },
    );

    await page.goto(url, { waitUntil: "load", timeout: 60000 });
    await page.waitForFunction(
        () =>
            Boolean(window.__compareSuiteResult || window.__compareSuiteError),
        undefined,
        { timeout: 600000 },
    );

    const err = await page.evaluate(() => window.__compareSuiteError ?? null);
    if (err) {
        throw new Error(String(err));
    }
    const result = await page.evaluate(() => window.__compareSuiteResult);
    result.hostExecutable = executablePath ?? "playwright-bundled";
    result.launchArgs = launchArgs;
    result.pageErrors = pageErrors;

    fs.mkdirSync(path.dirname(outJson), { recursive: true });
    fs.writeFileSync(outJson, JSON.stringify(result, null, 2));
    console.log(`[CHROMIUM-COMPARE] Saved ${outJson}`);
    await context.close();
} finally {
    await browser.close();
}
