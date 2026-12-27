#!/usr/bin/env node
/**
 * Liquid Glass tri-party comparison & benchmark runner (A: Formal S1, B: LiquidUI, C: macOS Native).
 *
 * Usage (from repository root):
 *   node client/tooling/liquid-glass-calibration/compare/run.mjs
 *   node client/tooling/liquid-glass-calibration/compare/run.mjs --preview [existing_run_dir]
 *
 * Optional flags:
 *   --out <dir>                    Explicit output directory (default: unique timestamp dir under client/test-artifacts/liquid-glass/compare/)
 *   --liquidui-archive <tar.gz>    Use local tarball (still verified against pinned SHA-256)
 *   --reuse-native <dir>           Reuse existing same-OS normalized sRGB native captures
 *   --skip-wk                      Skip WKWebView capture & benchmark
 *   --skip-chromium                Skip host hardware Chromium capture & benchmark
 *   --skip-native                  Skip macOS NSGlassEffectView native capture
 */
import crypto from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const COMPARE_DIR = path.dirname(fileURLToPath(import.meta.url));
const CALIB_DIR = path.resolve(COMPARE_DIR, "..");
const CLIENT_DIR = path.resolve(CALIB_DIR, "../..");
const REPO_DIR = path.resolve(CLIENT_DIR, "..");
const ARTIFACT_BASE = path.join(
    CLIENT_DIR,
    "test-artifacts",
    "liquid-glass",
    "compare",
);
const CACHE_DIR = path.join(
    CLIENT_DIR,
    "test-artifacts",
    "liquid-glass",
    ".cache",
);
const SWIFT_MODCACHE = "/tmp/swift-modcache";

export const LIQUIDUI_PIN = {
    name: "liquidui",
    repo: "https://github.com/Leo66Gao/Liquid-Glass",
    version: "0.4.0",
    license: "MIT",
    commit: "01f29ff73e0e64cae9b8481ed23d9cc4cb596c75",
    archiveUrl:
        "https://github.com/Leo66Gao/Liquid-Glass/archive/01f29ff73e0e64cae9b8481ed23d9cc4cb596c75.tar.gz",
    sha256: "44341896c0ace1de6aad49a30ac1441bff4322b2ea3e65c0b71dbd4d7f98ac13",
};

const NATIVE_SCENES = [
    { id: "forest-light", appearance: "light", bgFile: "forest-light.webp" },
    { id: "forest-dark", appearance: "dark", bgFile: "forest-dark.webp" },
    { id: "coast-light", appearance: "light", bgFile: "coast-light.webp" },
    { id: "coast-dark", appearance: "dark", bgFile: "coast-dark.webp" },
    { id: "dusk-light", appearance: "light", bgFile: "dusk-light.webp" },
    { id: "dusk-dark", appearance: "dark", bgFile: "dusk-dark.webp" },
    {
        id: "stress-bw-split-light",
        appearance: "light",
        bgFile: "stress-bw-split.png",
    },
    {
        id: "stress-bw-split-dark",
        appearance: "dark",
        bgFile: "stress-bw-split.png",
    },
    { id: "stress-grid-light", appearance: "light", bgFile: "stress-grid.png" },
    { id: "stress-grid-dark", appearance: "dark", bgFile: "stress-grid.png" },
    {
        id: "stress-dense-text-light",
        appearance: "light",
        bgFile: "stress-dense-text.png",
    },
    {
        id: "stress-dense-text-dark",
        appearance: "dark",
        bgFile: "stress-dense-text.png",
    },
];

const MIME = {
    ".html": "text/html; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".mjs": "application/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".webp": "image/webp",
    ".png": "image/png",
    ".svg": "image/svg+xml",
};

function parseArgs(argv) {
    const opts = {
        preview: false,
        previewDir: "",
        outDir: "",
        liquiduiArchive: process.env.COMPARE_LIQUIDUI_ARCHIVE || "",
        reuseNative: "",
        skipWk: false,
        skipChromium: false,
        skipNative: false,
    };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === "--preview") {
            opts.preview = true;
            if (argv[i + 1] && !argv[i + 1].startsWith("--")) {
                opts.previewDir = path.resolve(argv[++i]);
            }
        } else if (arg === "--out" && argv[i + 1]) {
            opts.outDir = path.resolve(argv[++i]);
        } else if (arg === "--liquidui-archive" && argv[i + 1]) {
            opts.liquiduiArchive = path.resolve(argv[++i]);
        } else if (arg === "--reuse-native" && argv[i + 1]) {
            opts.reuseNative = path.resolve(argv[++i]);
        } else if (arg === "--skip-wk") {
            opts.skipWk = true;
        } else if (arg === "--skip-chromium") {
            opts.skipChromium = true;
        } else if (arg === "--skip-native") {
            opts.skipNative = true;
        } else {
            throw new Error(`Unknown option: ${arg}`);
        }
    }
    return opts;
}

function makeRunId() {
    const d = new Date();
    const pad = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}-${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}-${process.pid}`;
}

function sha256File(filePath) {
    const hash = crypto.createHash("sha256");
    hash.update(fs.readFileSync(filePath));
    return hash.digest("hex");
}

function swiftCompile(srcPath, outPath, frameworks) {
    fs.mkdirSync(SWIFT_MODCACHE, { recursive: true });
    const env = { ...process.env };
    delete env.SDKROOT;
    env.DEVELOPER_DIR =
        env.DEVELOPER_DIR || "/Applications/Xcode.app/Contents/Developer";
    const args = ["-module-cache-path", SWIFT_MODCACHE, "-O"];
    for (const fw of frameworks) {
        args.push("-framework", fw);
    }
    args.push(srcPath, "-o", outPath);
    execFileSync("swiftc", args, { env, stdio: "inherit" });
}

function getSystemMeta() {
    const readCmd = (bin, args) => {
        try {
            return execFileSync(bin, args, { encoding: "utf8" }).trim();
        } catch {
            return "unknown";
        }
    };
    let screenCaptureAccess = false;
    try {
        fs.mkdirSync(SWIFT_MODCACHE, { recursive: true });
        const out = execFileSync(
            "swift",
            [
                "-module-cache-path",
                SWIFT_MODCACHE,
                "-e",
                "import CoreGraphics; print(CGPreflightScreenCaptureAccess())",
            ],
            { encoding: "utf8" },
        ).trim();
        screenCaptureAccess = out === "true";
    } catch {
        screenCaptureAccess = false;
    }
    return {
        osProduct: readCmd("sw_vers", ["-productName"]),
        osVersion: readCmd("sw_vers", ["-productVersion"]),
        osBuild: readCmd("sw_vers", ["-buildVersion"]),
        arch: os.arch(),
        nodeVersion: process.version,
        gitCommit: readCmd("git", ["-C", REPO_DIR, "rev-parse", "HEAD"]),
        screenCaptureAccess,
    };
}

async function prepareLiquidUI(webDir, archiveOverride) {
    const vendorDir = path.join(webDir, "vendor", "liquidui");
    await fsp.mkdir(vendorDir, { recursive: true });
    await fsp.mkdir(CACHE_DIR, { recursive: true });

    const cachedTar = path.join(
        CACHE_DIR,
        `liquidui-${LIQUIDUI_PIN.commit.slice(0, 8)}.tar.gz`,
    );
    const sourceCandidates = [archiveOverride, cachedTar].filter(Boolean);
    let archivePath = sourceCandidates.find((p) => fs.existsSync(p)) || "";

    if (!archivePath) {
        console.log(
            `[COMPARE] Fetching pinned LiquidUI archive (${LIQUIDUI_PIN.commit.slice(0, 8)})...`,
        );
        try {
            execFileSync(
                "curl",
                ["-fsSL", LIQUIDUI_PIN.archiveUrl, "-o", cachedTar],
                { stdio: "inherit", timeout: 60000 },
            );
            archivePath = cachedTar;
        } catch (err) {
            return {
                available: false,
                reason: `Failed to download LiquidUI archive: ${String(err)}`,
                pin: LIQUIDUI_PIN,
                verifiedSha256: null,
            };
        }
    }

    const actualSha = sha256File(archivePath);
    if (actualSha !== LIQUIDUI_PIN.sha256) {
        return {
            available: false,
            reason: `SHA-256 mismatch for LiquidUI archive: expected ${LIQUIDUI_PIN.sha256}, got ${actualSha}`,
            pin: LIQUIDUI_PIN,
            verifiedSha256: actualSha,
        };
    }

    // Extract ONLY prebuilt dist/ and LICENSE — zero install scripts, zero third-party builds.
    const tmpExtract = path.join(webDir, ".liquidui-extract-tmp");
    await fsp.rm(tmpExtract, { recursive: true, force: true });
    await fsp.mkdir(tmpExtract, { recursive: true });
    const rootFolder = `Liquid-Glass-${LIQUIDUI_PIN.commit}`;
    execFileSync(
        "tar",
        [
            "-xzf",
            archivePath,
            "-C",
            tmpExtract,
            `${rootFolder}/dist`,
            `${rootFolder}/LICENSE`,
            `${rootFolder}/package.json`,
        ],
        { stdio: "inherit" },
    );

    const extractedDist = path.join(tmpExtract, rootFolder, "dist");
    for (const entry of await fsp.readdir(extractedDist)) {
        const src = path.join(extractedDist, entry);
        const dst = path.join(vendorDir, entry);
        await fsp.cp(src, dst, { recursive: true });
    }
    await fsp.copyFile(
        path.join(tmpExtract, rootFolder, "LICENSE"),
        path.join(vendorDir, "LICENSE"),
    );
    await fsp.copyFile(
        path.join(tmpExtract, rootFolder, "package.json"),
        path.join(vendorDir, "package.json"),
    );
    await fsp.rm(tmpExtract, { recursive: true, force: true });

    const indexExists = fs.existsSync(path.join(vendorDir, "index.js"));
    return {
        available: indexExists,
        reason: indexExists ? null : "Prebuilt dist/index.js missing",
        pin: LIQUIDUI_PIN,
        verifiedSha256: actualSha,
        vendorDir,
    };
}

async function bundleScenes(webDir) {
    const require = createRequire(path.join(CLIENT_DIR, "package.json"));
    const esbuild = require("esbuild");

    const inlineWebpPlugin = {
        name: "inline-webp",
        setup(build) {
            build.onResolve({ filter: /\.webp\?inline$/ }, (args) => ({
                path: path.resolve(
                    args.resolveDir,
                    args.path.replace(/\?inline$/, ""),
                ),
                namespace: "inline-webp",
            }));
            build.onLoad(
                { filter: /.*/, namespace: "inline-webp" },
                async (args) => {
                    const buf = await fsp.readFile(args.path);
                    return {
                        contents: `export default ${JSON.stringify(
                            "data:image/webp;base64," + buf.toString("base64"),
                        )};`,
                        loader: "js",
                    };
                },
            );
        },
    };

    // Zero-mutation test proxy for packages/workspace/src/wallpaper.ts so formal <Launchers />
    // renders formal 1920x1080 wallpapers normally and accepts stress charts when overridden.
    const formalWallpaperPath = path.join(
        CLIENT_DIR,
        "packages/workspace/src/wallpaper.ts",
    );
    const wallpaperProxyPlugin = {
        name: "compare-wallpaper-proxy",
        setup(build) {
            build.onLoad(
                { filter: /packages\/workspace\/src\/wallpaper\.ts$/ },
                async (args) => {
                    if (path.resolve(args.path) !== formalWallpaperPath) {
                        return null;
                    }
                    const contents = `
import coastDark from "./artwork/coast-dark.webp";
import coastLight from "./artwork/coast-light.webp";
import duskDark from "./artwork/dusk-dark.webp";
import duskLight from "./artwork/dusk-light.webp";
import forestDark from "./artwork/forest-dark.webp";
import forestLight from "./artwork/forest-light.webp";

const WALLPAPER_ARTWORK = {
    coast: { light: coastLight, dark: coastDark },
    dusk: { light: duskLight, dark: duskDark },
    forest: { light: forestLight, dark: forestDark },
};

export function wallpaperArtworkSrc(wallpaper, dark) {
    const override = typeof window !== "undefined" ? window.__compareWallpaperOverride : null;
    if (override) return override;
    const entry = WALLPAPER_ARTWORK[wallpaper] ?? WALLPAPER_ARTWORK.coast;
    return dark ? entry.dark : entry.light;
}

export function wallpaperBackgroundStyle(wallpaper, dark) {
    const src = wallpaperArtworkSrc(wallpaper, dark);
    return {
        backgroundColor: "var(--color-background-body)",
        backgroundImage: \`url("\${src}"), var(--wallpaper-\${wallpaper})\`,
        backgroundSize: "cover",
        backgroundPosition: "center",
        backgroundRepeat: "no-repeat",
    };
}
`;
                    return {
                        contents,
                        loader: "ts",
                        resolveDir: path.dirname(formalWallpaperPath),
                    };
                },
            );
        },
    };

    const alias = {
        "@skynet/contracts": path.join(
            CLIENT_DIR,
            "packages/contracts/src/index.ts",
        ),
        "@skynet/tokens": path.join(CLIENT_DIR, "packages/tokens/theme.ts"),
        "@skynet/app-sdk/react": path.join(
            CLIENT_DIR,
            "packages/app-sdk/src/react.tsx",
        ),
        "@skynet/app-sdk": path.join(
            CLIENT_DIR,
            "packages/app-sdk/src/index.ts",
        ),
        "@skynet/ui/s1": path.join(CLIENT_DIR, "packages/ui/src/s1.ts"),
        "@skynet/ui": path.join(CLIENT_DIR, "packages/ui/src/index.ts"),
    };

    await esbuild.build({
        entryPoints: [path.join(COMPARE_DIR, "scenes.tsx")],
        outfile: path.join(webDir, "scenes.bundle.js"),
        bundle: true,
        format: "iife",
        loader: { ".webp": "file", ".css": "css" },
        plugins: [inlineWebpPlugin, wallpaperProxyPlugin],
        alias,
    });

    await fsp.copyFile(
        path.join(COMPARE_DIR, "index.html"),
        path.join(webDir, "index.html"),
    );
}

function startLoopbackServer(rootDir) {
    const server = http.createServer((req, res) => {
        const clean = (req.url || "/").split("?")[0];
        const rel = clean === "/" ? "index.html" : clean.replace(/^\/+/, "");
        const resolved = path.resolve(rootDir, rel);
        if (!resolved.startsWith(path.resolve(rootDir))) {
            res.writeHead(403);
            res.end("forbidden");
            return;
        }
        if (!fs.existsSync(resolved) || !fs.statSync(resolved).isFile()) {
            res.writeHead(404);
            res.end("not found");
            return;
        }
        const ext = path.extname(resolved).toLowerCase();
        res.writeHead(200, {
            "Content-Type": MIME[ext] || "application/octet-stream",
            "Cache-Control": "no-store",
        });
        fs.createReadStream(resolved).pipe(res);
    });
    return new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", () => {
            const addr = server.address();
            resolve({ server, port: addr.port });
        });
    });
}

function runAsyncChild(bin, args, opts = {}) {
    return new Promise((resolve, reject) => {
        const child = spawn(bin, args, {
            stdio: ["ignore", "inherit", "inherit"],
            ...opts,
        });
        child.once("error", reject);
        child.once("close", (code, signal) => {
            if (code === 0) resolve();
            else
                reject(
                    new Error(
                        `${path.basename(bin)} exited with code=${code} signal=${signal}`,
                    ),
                );
        });
    });
}

async function captureNativeGroundTruth({
    outDir,
    webDir,
    binDir,
    geometry,
    reuseNativeDir,
    screenCaptureAccess,
}) {
    const nativeDir = path.join(webDir, "native");
    await fsp.mkdir(nativeDir, { recursive: true });

    const expectedFiles = [];
    for (const vpId of ["wide", "narrow"]) {
        for (const sc of NATIVE_SCENES) {
            for (const style of ["regular", "clear"]) {
                expectedFiles.push({
                    vpId,
                    sceneId: sc.id,
                    appearance: sc.appearance,
                    bgFile: sc.bgFile,
                    style,
                    filename: `srgb-native-${vpId}-${sc.id}-${style}.png`,
                });
            }
        }
    }

    if (reuseNativeDir) {
        let copied = 0;
        for (const item of expectedFiles) {
            const src = path.join(reuseNativeDir, item.filename);
            if (fs.existsSync(src)) {
                await fsp.copyFile(src, path.join(nativeDir, item.filename));
                copied += 1;
            }
        }
        return {
            status: copied === expectedFiles.length ? "reused" : "partial",
            capturedCount: copied,
            expectedCount: expectedFiles.length,
            files: expectedFiles.map((f) => ({
                ...f,
                relPath: `native/${f.filename}`,
                exists: fs.existsSync(path.join(nativeDir, f.filename)),
            })),
        };
    }

    if (!screenCaptureAccess) {
        return {
            status: "skipped-no-screen-recording-permission",
            capturedCount: 0,
            expectedCount: expectedFiles.length,
            files: [],
        };
    }

    if (!geometry?.wide || !geometry?.narrow) {
        return {
            status: "skipped-missing-geometry",
            capturedCount: 0,
            expectedCount: expectedFiles.length,
            files: [],
        };
    }

    // Write custom layout specs derived directly from measured formal <Launchers /> DOM rects
    const specPaths = {};
    for (const vpId of ["wide", "narrow"]) {
        const g = geometry[vpId];
        const spec = {
            width: g.width,
            height: g.height,
            pills: g.pills.map((p) => ({
                x: p.x,
                y: p.y,
                w: p.w,
                h: p.h,
                radius: p.radius,
                iconMode: "none", // Backdrop-only native optical plate for fair comparison
            })),
        };
        const sp = path.join(outDir, `native-spec-${vpId}.json`);
        await fsp.writeFile(sp, JSON.stringify(spec, null, 2));
        specPaths[vpId] = sp;
    }

    const nativeBin = path.join(binDir, "native-optical");
    const normBin = path.join(binDir, "normalize-srgb");
    swiftCompile(path.join(CALIB_DIR, "native-optical.swift"), nativeBin, [
        "AppKit",
        "ImageIO",
    ]);
    swiftCompile(path.join(CALIB_DIR, "normalize-srgb.swift"), normBin, [
        "CoreGraphics",
        "ImageIO",
        "UniformTypeIdentifiers",
    ]);

    // Launch borderless keyable NSGlassEffectView window
    const child = spawn(nativeBin, [webDir, "--borderless"], {
        stdio: ["pipe", "pipe", "inherit"],
    });

    let lineBuffer = "";
    const lineWaiters = [];
    child.stdout.on("data", (chunk) => {
        lineBuffer += chunk.toString("utf8");
        let idx;
        while ((idx = lineBuffer.indexOf("\n")) >= 0) {
            const line = lineBuffer.slice(0, idx).trim();
            lineBuffer = lineBuffer.slice(idx + 1);
            for (let i = lineWaiters.length - 1; i >= 0; i--) {
                if (lineWaiters[i].match(line)) {
                    const w = lineWaiters.splice(i, 1)[0];
                    w.resolve(line);
                }
            }
        }
    });

    const waitForLine = (prefix, timeoutMs = 15000) =>
        new Promise((resolve, reject) => {
            const timer = setTimeout(
                () =>
                    reject(
                        new Error(`Timeout waiting for native line ${prefix}`),
                    ),
                timeoutMs,
            );
            lineWaiters.push({
                match: (line) => line.startsWith(prefix),
                resolve: (line) => {
                    clearTimeout(timer);
                    resolve(line);
                },
            });
        });

    let capturedCount = 0;
    try {
        const winLine = await waitForLine("WINDOW_ID ");
        const wid = winLine.split(/\s+/)[1];
        if (!wid) {
            throw new Error(`Invalid WINDOW_ID line: ${winLine}`);
        }
        console.log(
            `[NATIVE] Capturing ${expectedFiles.length} macOS NSGlassEffectView plates (WID=${wid})...`,
        );

        const rawDir = path.join(outDir, "native-raw");
        await fsp.mkdir(rawDir, { recursive: true });

        for (const item of expectedFiles) {
            const readyPromise = waitForLine("READY ");
            child.stdin.write(
                `${item.bgFile} ${item.appearance} ${item.style} custom:${specPaths[item.vpId]}\n`,
            );
            await readyPromise;
            await new Promise((r) => setTimeout(r, 320));

            const rawPath = path.join(rawDir, `raw-${item.filename}`);
            const outPath = path.join(nativeDir, item.filename);
            execFileSync("screencapture", ["-x", "-o", "-l", wid, rawPath], {
                stdio: "inherit",
            });
            execFileSync(normBin, [rawPath, outPath], { stdio: "inherit" });
            capturedCount += 1;
        }
        child.stdin.write("QUIT\n");
    } finally {
        try {
            child.kill("SIGTERM");
        } catch {
            // Already exited.
        }
    }

    return {
        status: capturedCount === expectedFiles.length ? "ok" : "partial",
        capturedCount,
        expectedCount: expectedFiles.length,
        files: expectedFiles.map((f) => ({
            ...f,
            relPath: `native/${f.filename}`,
            exists: fs.existsSync(path.join(nativeDir, f.filename)),
        })),
    };
}

async function runPreviewMode(previewDirArg, opts) {
    let targetDir = previewDirArg;
    if (!targetDir) {
        // Pick latest run dir if available, otherwise build a fresh web bundle for interactive preview
        if (fs.existsSync(ARTIFACT_BASE)) {
            const runs = (await fsp.readdir(ARTIFACT_BASE))
                .filter((name) => !name.startsWith("."))
                .sort()
                .reverse();
            for (const r of runs) {
                const candidate = path.join(ARTIFACT_BASE, r, "web");
                if (fs.existsSync(path.join(candidate, "index.html"))) {
                    targetDir = path.join(ARTIFACT_BASE, r);
                    break;
                }
            }
        }
    }

    if (!targetDir) {
        targetDir =
            opts.outDir || path.join(ARTIFACT_BASE, `preview-${makeRunId()}`);
        const webDir = path.join(targetDir, "web");
        const binDir = path.join(targetDir, "bin");
        await fsp.mkdir(webDir, { recursive: true });
        await fsp.mkdir(binDir, { recursive: true });
        await copyAssetsAndBuildCharts(webDir, binDir);
        await prepareLiquidUI(webDir, opts.liquiduiArchive);
        await bundleScenes(webDir);
    }

    const webDir = path.join(targetDir, "web");
    const { server, port } = await startLoopbackServer(webDir);
    const url = `http://127.0.0.1:${port}/index.html?mode=preview`;
    console.log(`\n[COMPARE PREVIEW] Serving ${webDir}`);
    console.log(`[COMPARE PREVIEW] Open in browser: ${url}`);
    console.log("[COMPARE PREVIEW] Press Ctrl+C to stop.\n");

    await new Promise((resolve) => {
        const stop = () => {
            server.close(() => resolve());
        };
        process.once("SIGINT", stop);
        process.once("SIGTERM", stop);
    });
}

async function copyAssetsAndBuildCharts(webDir, binDir) {
    const wpSrcDir = path.join(CLIENT_DIR, "packages/workspace/src/artwork");
    for (const file of await fsp.readdir(wpSrcDir)) {
        if (file.endsWith(".webp")) {
            await fsp.copyFile(
                path.join(wpSrcDir, file),
                path.join(webDir, file),
            );
        }
    }
    const iconSrcDir = path.join(CLIENT_DIR, "packages/tokens/artwork");
    for (const icon of ["agent.webp", "settings.webp", "app-center.webp"]) {
        await fsp.copyFile(
            path.join(iconSrcDir, icon),
            path.join(webDir, icon),
        );
    }

    const chartsBin = path.join(binDir, "make-compare-charts");
    swiftCompile(
        path.join(COMPARE_DIR, "make-compare-charts.swift"),
        chartsBin,
        ["AppKit", "CoreGraphics", "ImageIO"],
    );
    execFileSync(chartsBin, [webDir], { stdio: "inherit" });
}

async function main() {
    const opts = parseArgs(process.argv.slice(2));
    if (opts.preview) {
        await runPreviewMode(opts.previewDir, opts);
        return;
    }

    const outDir = opts.outDir || path.join(ARTIFACT_BASE, makeRunId());
    const webDir = path.join(outDir, "web");
    const binDir = path.join(outDir, "bin");
    const snapDir = path.join(webDir, "snaps");
    await fsp.mkdir(webDir, { recursive: true });
    await fsp.mkdir(binDir, { recursive: true });
    await fsp.mkdir(snapDir, { recursive: true });

    console.log(`[COMPARE] Run output directory: ${outDir}`);
    const systemMeta = getSystemMeta();
    console.log(
        `[COMPARE] Host: ${systemMeta.osProduct} ${systemMeta.osVersion} (${systemMeta.osBuild}), Node ${systemMeta.nodeVersion}, ScreenCapture=${systemMeta.screenCaptureAccess}`,
    );

    console.log(
        "[1/6] Preparing assets & explicit sRGB topbar+Dock stress charts",
    );
    await copyAssetsAndBuildCharts(webDir, binDir);

    console.log("[2/6] Verifying pinned LiquidUI prebuilt artifacts");
    const liquidUiMeta = await prepareLiquidUI(webDir, opts.liquiduiArchive);
    if (!liquidUiMeta.available) {
        console.warn(
            `[COMPARE] WARN: LiquidUI unavailable: ${liquidUiMeta.reason}`,
        );
    }

    console.log("[3/6] Bundling formal comparison harness (esbuild)");
    await bundleScenes(webDir);

    const { server, port } = await startLoopbackServer(webDir);
    const baseUrl = `http://127.0.0.1:${port}/index.html`;
    let wkResult = null;
    let chromiumResult = null;

    try {
        if (!opts.skipWk) {
            console.log(
                "[4/6] Running WKWebView full-viewport capture & benchmark",
            );
            const wkBin = path.join(binDir, "wk-compare");
            swiftCompile(path.join(COMPARE_DIR, "wk-compare.swift"), wkBin, [
                "AppKit",
                "CoreGraphics",
                "ImageIO",
                "UniformTypeIdentifiers",
                "WebKit",
            ]);
            const wkOutJson = path.join(outDir, "wk-result.json");
            await runAsyncChild(wkBin, [
                `${baseUrl}?mode=capture&engine=wkwebview`,
                wkOutJson,
                snapDir,
            ]);
            wkResult = JSON.parse(await fsp.readFile(wkOutJson, "utf8"));
        }

        if (!opts.skipChromium) {
            console.log(
                "[5/6] Running host hardware Chromium full-viewport capture & benchmark",
            );
            const chOutJson = path.join(outDir, "chromium-result.json");
            await runAsyncChild(process.execPath, [
                path.join(COMPARE_DIR, "chromium-compare.mjs"),
                `${baseUrl}?mode=capture&engine=chromium`,
                chOutJson,
                snapDir,
            ]);
            chromiumResult = JSON.parse(await fsp.readFile(chOutJson, "utf8"));
        }
    } finally {
        await new Promise((resolve) => server.close(resolve));
    }

    let nativeSummary = {
        status: "skipped-by-flag",
        capturedCount: 0,
        expectedCount: 0,
        files: [],
    };
    if (!opts.skipNative) {
        console.log(
            "[6/6] Capturing macOS NSGlassEffectView ground-truth plates",
        );
        const geom = wkResult?.geometry ?? chromiumResult?.geometry ?? null;
        nativeSummary = await captureNativeGroundTruth({
            outDir,
            webDir,
            binDir,
            geometry: geom,
            reuseNativeDir: opts.reuseNative,
            screenCaptureAccess: systemMeta.screenCaptureAccess,
        });
    }

    const manifest = {
        runId: path.basename(outDir),
        createdAt: new Date().toISOString(),
        system: systemMeta,
        liquidUi: liquidUiMeta,
        engines: {
            wkwebview: wkResult
                ? {
                      status: "ok",
                      env: wkResult.env,
                      captures: wkResult.captures.length,
                      benchmarks: wkResult.benchmarks.length,
                      zeroLeak: wkResult.teardownZeroLeakVerified,
                  }
                : { status: opts.skipWk ? "skipped" : "missing" },
            chromium: chromiumResult
                ? {
                      status: "ok",
                      env: chromiumResult.env,
                      captures: chromiumResult.captures.length,
                      benchmarks: chromiumResult.benchmarks.length,
                      zeroLeak: chromiumResult.teardownZeroLeakVerified,
                  }
                : { status: opts.skipChromium ? "skipped" : "missing" },
            native: nativeSummary,
        },
        triPartyComplete: Boolean(
            wkResult &&
            chromiumResult &&
            liquidUiMeta.available &&
            (nativeSummary.status === "ok" ||
                nativeSummary.status === "reused"),
        ),
    };
    await fsp.writeFile(
        path.join(outDir, "manifest.json"),
        JSON.stringify(manifest, null, 2),
    );

    // Invoke report generator when present (Stage 2)
    const reportModulePath = path.join(COMPARE_DIR, "report.ts");
    if (fs.existsSync(reportModulePath)) {
        const reportMod = await import(reportModulePath);
        if (typeof reportMod.generateComparisonReport === "function") {
            await reportMod.generateComparisonReport({ outDir });
        }
    }

    console.log(
        `\n[COMPARE] DONE -> ${outDir} (triPartyComplete=${manifest.triPartyComplete})`,
    );
}

if (
    process.argv[1] &&
    path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
    main().catch((err) => {
        console.error("[COMPARE] FATAL:", err);
        process.exit(1);
    });
}
