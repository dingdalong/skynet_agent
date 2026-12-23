#!/usr/bin/env node
/**
 * Runs BOTH the formal shared S1 verification bundle AND the real opaque-origin sandboxed Web iframe
 * (`app-bootstrap.ts` + `@skynet/app-sdk` + `AppBoundary` + `<LiquidGlass>` + `<LiquidGlassRegion>`)
 * inside headless Chromium (Playwright).
 *
 * Usage: node chromium-verify-shared.mjs <work_dir> <out_shared_json> <out_sandbox_json>
 */
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire("/opt/skynet/client/package.json");
const { chromium } = require("playwright-core");

const [workDir, outSharedJson, outSandboxJson] = process.argv.slice(2);
if (!workDir || !outSharedJson || !outSandboxJson) {
    console.error(
        "Usage: node chromium-verify-shared.mjs <work_dir> <out_shared_json> <out_sandbox_json>",
    );
    process.exit(2);
}

const MIME = {
    ".html": "text/html; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".webp": "image/webp",
    ".png": "image/png",
};

const bootstrapJs = fs.readFileSync(
    path.join(workDir, "app-bootstrap.bundle.js"),
    "utf8",
);

const server = http.createServer((req, res) => {
    const clean = (req.url || "/").split("?")[0];
    const hostOrigin = `http://127.0.0.1:${server.address().port}`;
    if (clean === "/sandbox-host.html") {
        const policy = [
            "default-src 'none'",
            `script-src ${hostOrigin} 'unsafe-inline'`,
            `style-src ${hostOrigin} 'unsafe-inline'`,
            `img-src ${hostOrigin} data: blob:`,
            `font-src ${hostOrigin} data:`,
            "connect-src 'none'",
            `base-uri ${hostOrigin}`,
            "form-action 'none'",
            "frame-src 'none'",
            "object-src 'none'",
        ].join("; ");
        const initialSnapshot = {
            generation: 1,
            revision: 1,
            appId: "demo-sandbox",
            apps: [
                {
                    id: "demo-sandbox",
                    name: "演示",
                    version: "1.0.0",
                    source: "builtin",
                    size: 0,
                    networkOrigins: [],
                    permissions: [],
                    status: "running",
                    pid: 1,
                },
            ],
            preferences: {
                appearance: "light",
                wallpaper: "forest",
                reduceMotion: false,
                glassIntensity: 35,
            },
            capabilities: {
                platform: "web",
                canSplit: true,
                canInstall: false,
            },
            state: {},
        };
        const bootData = JSON.stringify({
            presentationId: "sb-pres-1",
            snapshot: initialSnapshot,
            hostOrigin,
        }).replaceAll("<", "\\u003c");
        const iframeSrcdoc = `<!doctype html><html lang="zh-CN"><head>
<meta charset="UTF-8" />
<meta http-equiv="Content-Security-Policy" content="${policy}" />
<link rel="stylesheet" href="${hostOrigin}/verify-web-sandbox.bundle.css" />
<style>html,body,#root{margin:0;padding:0;width:760px;height:640px;overflow:hidden;}</style>
</head><body>
<div id="root"></div>
<script id="skynet-bootstrap-data" type="application/json">${bootData}</script>
<script>${bootstrapJs.replaceAll("</script>", "<\\/script>")}</script>
<script src="${hostOrigin}/verify-web-sandbox.bundle.js"></script>
</body></html>`;
        const escaped = iframeSrcdoc
            .replaceAll("&", "&amp;")
            .replaceAll('"', "&quot;");
        res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
        res.end(`<!doctype html><html><body>
<iframe id="child" sandbox="allow-scripts allow-forms" srcdoc="${escaped}" style="width:760px;height:640px;border:0;"></iframe>
<script>
const initial = ${JSON.stringify(initialSnapshot)};
let rev = 1;
const frame = document.getElementById("child");
window.addEventListener("message", (e) => {
    if (!e.data) return;
    if (e.data.channel === "skynet-view" && typeof e.data.requestId === "string") {
        const reply = e.data.kind === "snapshot" ? { ...initial, revision: rev } : {};
        frame.contentWindow.postMessage({
            channel: "skynet-host",
            presentationId: "sb-pres-1",
            kind: "message",
            value: { requestId: e.data.requestId, value: reply },
        }, "*");
        return;
    }
    if (e.data.kind === "request-snapshot") {
        rev += 1;
        const nextSnap = {
            ...initial,
            revision: rev,
            preferences: { ...initial.preferences, glassIntensity: e.data.intensity },
        };
        frame.contentWindow.postMessage({
            channel: "skynet-host",
            presentationId: "sb-pres-1",
            kind: "message",
            value: { kind: "snapshot", value: nextSnap },
        }, "*");
        return;
    }
    if (e.data.kind === "sandbox-result") window.__sandboxResult = e.data.payload;
    if (e.data.kind === "sandbox-error") window.__sandboxError = e.data.error;
});
</script>
</body></html>`);
        return;
    }
    const rel = clean === "/" ? "wk-shared.html" : clean.replace(/^\/+/, "");
    const full = path.join(workDir, rel);
    if (!fs.existsSync(full) || !fs.statSync(full).isFile()) {
        res.writeHead(404);
        res.end("not found");
        return;
    }
    const ext = path.extname(full);
    res.writeHead(200, {
        "Content-Type": MIME[ext] || "application/octet-stream",
        "Access-Control-Allow-Origin": "*",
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
    // Part 1: Formal shared component fixture suite
    const ctx1 = await browser.newContext({
        viewport: { width: 1280, height: 800 },
        deviceScaleFactor: 2,
    });
    const page1 = await ctx1.newPage();
    page1.on("console", (msg) => {
        if (msg.text().startsWith("FATAL:")) console.error(msg.text());
    });
    await page1.goto(`http://127.0.0.1:${port}/wk-shared.html`, {
        waitUntil: "load",
    });
    await page1.waitForFunction(
        () => Boolean(window.__sharedGlassResult || window.__sharedGlassError),
        undefined,
        { timeout: 180000 },
    );
    const err1 = await page1.evaluate(() => window.__sharedGlassError ?? null);
    if (err1) throw new Error(err1);
    const res1 = await page1.evaluate(() => window.__sharedGlassResult);
    fs.writeFileSync(outSharedJson, JSON.stringify(res1, null, 2));
    console.log(`[CHROMIUM-SHARED] Saved ${outSharedJson}`);
    await ctx1.close();

    // Part 2: Real opaque-origin sandboxed Web iframe with formal app-bootstrap + SDK + AppBoundary
    const ctx2 = await browser.newContext({
        viewport: { width: 900, height: 720 },
        deviceScaleFactor: 2,
    });
    const page2 = await ctx2.newPage();
    const consoleErrors = [];
    page2.on("pageerror", (err) => consoleErrors.push(String(err)));
    page2.on("console", (msg) => {
        if (msg.type() === "error") consoleErrors.push(msg.text());
    });
    await page2.goto(`http://127.0.0.1:${port}/sandbox-host.html`, {
        waitUntil: "load",
    });
    await page2.waitForFunction(
        () => Boolean(window.__sandboxResult || window.__sandboxError),
        undefined,
        { timeout: 90000 },
    );
    const err2 = await page2.evaluate(() => window.__sandboxError ?? null);
    if (err2) throw new Error(err2);
    const res2 = await page2.evaluate(() => window.__sandboxResult);
    res2.consoleErrors = consoleErrors;
    fs.writeFileSync(outSandboxJson, JSON.stringify(res2, null, 2));
    console.log(`[CHROMIUM-SANDBOX] Saved ${outSandboxJson}`);
    await ctx2.close();
} finally {
    await browser.close();
    server.close();
}
