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
import {
    applyOpticsVariantToCoreSource,
    getOpticsVariant,
} from "./opticsVariants.mjs";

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
    {
        id: "optics-ramp-light",
        appearance: "light",
        bgFile: "optics-ramp.png",
    },
    {
        id: "optics-ramp-dark",
        appearance: "dark",
        bgFile: "optics-ramp.png",
    },
    {
        id: "optics-unseen-light",
        appearance: "light",
        bgFile: "optics-unseen.png",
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
        profile: "full",
        skipPerf: false,
        nativeStyles: ["regular", "clear"],
        opticsSweep: [],
        reuseBaseline: "",
        sweepEngines: ["wkwebview", "chromium"],
        withPerf: false,
        withFullAudit: false,
        recommendedVariant: "",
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
        } else if (arg === "--profile" && argv[i + 1]) {
            opts.profile = argv[++i];
        } else if (arg === "--optics-sweep" && argv[i + 1]) {
            opts.opticsSweep = argv[++i]
                .split(",")
                .map((s) => s.trim())
                .filter(Boolean);
        } else if (arg === "--reuse-baseline" && argv[i + 1]) {
            opts.reuseBaseline = path.resolve(argv[++i]);
        } else if (arg === "--engines" && argv[i + 1]) {
            opts.sweepEngines = argv[++i]
                .split(",")
                .map((s) => s.trim())
                .filter((s) => s === "wkwebview" || s === "chromium");
        } else if (arg === "--recommended" && argv[i + 1]) {
            opts.recommendedVariant = argv[++i].trim();
        } else if (arg === "--with-perf") {
            opts.withPerf = true;
        } else if (arg === "--with-full-audit") {
            opts.withFullAudit = true;
        } else if (arg === "--native-styles" && argv[i + 1]) {
            opts.nativeStyles = argv[++i]
                .split(",")
                .map((s) => s.trim())
                .filter((s) => s === "regular" || s === "clear");
        } else if (arg === "--skip-perf") {
            opts.skipPerf = true;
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
    const readOptionalCmd = (bin, args) => {
        try {
            return execFileSync(bin, args, {
                encoding: "utf8",
                stdio: ["ignore", "pipe", "ignore"],
            }).trim();
        } catch {
            return null;
        }
    };
    const gitStatusRaw = readOptionalCmd("git", [
        "-C",
        REPO_DIR,
        "status",
        "--short",
    ]);
    const gitDirtyFiles = gitStatusRaw
        ? gitStatusRaw
              .split("\n")
              .map((l) => l.trim())
              .filter(Boolean)
        : [];
    const s1CorePath = path.join(
        CLIENT_DIR,
        "packages/ui/src/liquidGlassCore.ts",
    );
    const macosDefaults = {
        appleInterfaceStyle:
            readOptionalCmd("defaults", [
                "read",
                "-g",
                "AppleInterfaceStyle",
            ]) ?? "Light",
        reduceTransparency: readOptionalCmd("defaults", [
            "read",
            "com.apple.universalaccess",
            "reduceTransparency",
        ]),
        increaseContrast: readOptionalCmd("defaults", [
            "read",
            "com.apple.universalaccess",
            "increaseContrast",
        ]),
        reduceMotion: readOptionalCmd("defaults", [
            "read",
            "com.apple.universalaccess",
            "reduceMotion",
        ]),
        solariumTinting: readOptionalCmd("defaults", [
            "read",
            "-g",
            "NSGlassEffectTintingEnabled",
        ]),
    };
    return {
        osProduct: readCmd("sw_vers", ["-productName"]),
        osVersion: readCmd("sw_vers", ["-productVersion"]),
        osBuild: readCmd("sw_vers", ["-buildVersion"]),
        arch: os.arch(),
        nodeVersion: process.version,
        gitCommit: readCmd("git", ["-C", REPO_DIR, "rev-parse", "HEAD"]),
        gitDirtyCount: gitDirtyFiles.length,
        gitDirtySummary: gitDirtyFiles.slice(0, 20),
        liquidGlassCoreSha256: fs.existsSync(s1CorePath)
            ? sha256File(s1CorePath)
            : null,
        macosDefaults,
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

async function bundleScenes(webDir, options = {}) {
    const require = createRequire(path.join(CLIENT_DIR, "package.json"));
    const esbuild = require("esbuild");
    const { opticsVariant = null, bundleSlug = null } = options;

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

    const formalCorePath = path.join(
        CLIENT_DIR,
        "packages/ui/src/liquidGlassCore.ts",
    );
    let patchInfo = null;
    const plugins = [inlineWebpPlugin, wallpaperProxyPlugin];
    if (opticsVariant) {
        const formalSrc = await fsp.readFile(formalCorePath, "utf8");
        patchInfo = applyOpticsVariantToCoreSource(formalSrc, opticsVariant);
        plugins.push({
            name: "compare-optics-variant-core",
            setup(build) {
                build.onLoad(
                    { filter: /packages\/ui\/src\/liquidGlassCore\.ts$/ },
                    (args) => {
                        if (path.resolve(args.path) !== formalCorePath) {
                            return null;
                        }
                        return {
                            contents: patchInfo.contents,
                            loader: "ts",
                            resolveDir: path.dirname(formalCorePath),
                        };
                    },
                );
            },
        });
    }

    const outJsName = bundleSlug
        ? `scenes-${bundleSlug}.bundle.js`
        : "scenes.bundle.js";
    await esbuild.build({
        entryPoints: [path.join(COMPARE_DIR, "scenes.tsx")],
        outfile: path.join(webDir, outJsName),
        bundle: true,
        format: "iife",
        loader: { ".webp": "file", ".css": "css" },
        plugins,
        alias,
    });

    await fsp.copyFile(
        path.join(COMPARE_DIR, "index.html"),
        path.join(webDir, "index.html"),
    );

    return {
        bundleFile: outJsName,
        bundleSha256: sha256File(path.join(webDir, outJsName)),
        patchInfo,
    };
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

function parseKeyValueTokens(line) {
    const out = {};
    for (const tok of line.split(/\s+/)) {
        const eq = tok.indexOf("=");
        if (eq > 0) {
            out[tok.slice(0, eq)] = tok.slice(eq + 1);
        }
    }
    return out;
}

async function spawnNativeHost(nativeBin, webDir) {
    const child = spawn(nativeBin, [webDir, "--borderless"], {
        stdio: ["pipe", "pipe", "inherit"],
    });
    let lineBuffer = "";
    const lineWaiters = [];
    let systemPrefs = null;
    child.stdout.on("data", (chunk) => {
        lineBuffer += chunk.toString("utf8");
        let idx;
        while ((idx = lineBuffer.indexOf("\n")) >= 0) {
            const line = lineBuffer.slice(0, idx).trim();
            lineBuffer = lineBuffer.slice(idx + 1);
            if (line.startsWith("SYSTEM_PREFS ")) {
                try {
                    systemPrefs = JSON.parse(
                        line.slice("SYSTEM_PREFS ".length),
                    );
                } catch {
                    // Ignore malformed line
                }
            }
            for (let i = lineWaiters.length - 1; i >= 0; i--) {
                if (lineWaiters[i].match(line)) {
                    const w = lineWaiters.splice(i, 1)[0];
                    w.resolve(line);
                }
            }
        }
    });
    const waitForLine = (matcher, label, timeoutMs = 15000) =>
        new Promise((resolve, reject) => {
            const timer = setTimeout(
                () =>
                    reject(
                        new Error(
                            `Timeout waiting for native line ${label} (${timeoutMs}ms)`,
                        ),
                    ),
                timeoutMs,
            );
            lineWaiters.push({
                match: matcher,
                resolve: (line) => {
                    clearTimeout(timer);
                    resolve(line);
                },
            });
        });
    const winLine = await waitForLine(
        (l) => l.startsWith("WINDOW_ID "),
        "WINDOW_ID",
    );
    const wid = winLine.split(/\s+/)[1];
    if (!wid) {
        throw new Error(`Invalid WINDOW_ID line: ${winLine}`);
    }
    const close = () => {
        try {
            child.stdin.write("QUIT\n");
        } catch {
            // Already closed
        }
        try {
            child.kill("SIGTERM");
        } catch {
            // Already exited
        }
    };
    return {
        child,
        wid,
        getSystemPrefs: () => systemPrefs,
        waitForReady: (expectedTag, timeoutMs = 15000) =>
            waitForLine(
                (l) =>
                    l.startsWith("READY ") && l.includes(`tag=${expectedTag}`),
                `READY(tag=${expectedTag})`,
                timeoutMs,
            ),
        close,
    };
}

async function captureNativeGroundTruth({
    outDir,
    webDir,
    binDir,
    geometry,
    reuseNativeDir,
    screenCaptureAccess,
    nativeStyles = ["regular", "clear"],
}) {
    const nativeDir = path.join(webDir, "native");
    await fsp.mkdir(nativeDir, { recursive: true });

    const expectedFiles = [];
    for (const vpId of ["wide", "narrow"]) {
        for (const sc of NATIVE_SCENES) {
            for (const style of nativeStyles) {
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
            systemPrefs: null,
            narrowOrderCrossCheck: null,
            files: expectedFiles.map((f) => ({
                ...f,
                relPath: `native/${f.filename}`,
                exists: fs.existsSync(path.join(nativeDir, f.filename)),
                active: null,
                key: null,
                consecutiveFrameMae: null,
                interiorGradMean: null,
                qualityValid: null,
                qualityIssues: [],
            })),
        };
    }

    if (!screenCaptureAccess) {
        return {
            status: "skipped-no-screen-recording-permission",
            capturedCount: 0,
            expectedCount: expectedFiles.length,
            systemPrefs: null,
            narrowOrderCrossCheck: null,
            files: [],
        };
    }

    if (!geometry?.wide || !geometry?.narrow) {
        return {
            status: "skipped-missing-geometry",
            capturedCount: 0,
            expectedCount: expectedFiles.length,
            systemPrefs: null,
            narrowOrderCrossCheck: null,
            files: [],
        };
    }

    const reportMod = await import(path.join(COMPARE_DIR, "report.ts"));
    const opticsMod = await import(path.join(COMPARE_DIR, "optics.ts"));
    const loadPng = (p) => reportMod.decodePng(fs.readFileSync(p));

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

    const rawDir = path.join(outDir, "native-raw");
    await fsp.mkdir(rawDir, { recursive: true });

    let host = await spawnNativeHost(nativeBin, webDir);
    const systemPrefs = host.getSystemPrefs();
    let capturedCount = 0;
    const fileRecords = [];

    const captureOnePlate = async (
        activeHost,
        item,
        outPath,
        tagSuffix = "",
    ) => {
        const tag = `${item.vpId}:${item.sceneId}:${item.style}${tagSuffix}`;
        const readyPromise = activeHost.waitForReady(tag, 15000);
        activeHost.child.stdin.write(
            `${item.bgFile} ${item.appearance} ${item.style} custom:${specPaths[item.vpId]} ${tag}\n`,
        );
        const readyLine = await readyPromise;
        const kv = parseKeyValueTokens(readyLine);
        const active = kv.active === "1";
        const key = kv.key === "1";

        await new Promise((r) => setTimeout(r, 340));
        const rawA = path.join(rawDir, `raw-a-${item.filename}`);
        const rawB = path.join(rawDir, `raw-b-${item.filename}`);
        const normA = path.join(rawDir, `norm-a-${item.filename}`);

        let stableMae = 999;
        let lastAudit = null;
        for (let settleAttempt = 0; settleAttempt < 3; settleAttempt++) {
            execFileSync(
                "screencapture",
                ["-x", "-o", "-l", activeHost.wid, rawA],
                {
                    stdio: "inherit",
                },
            );
            execFileSync(normBin, [rawA, normA], { stdio: "inherit" });
            await new Promise((r) => setTimeout(r, 140));
            execFileSync(
                "screencapture",
                ["-x", "-o", "-l", activeHost.wid, rawB],
                {
                    stdio: "inherit",
                },
            );
            execFileSync(normBin, [rawB, outPath], { stdio: "inherit" });

            const imgA = loadPng(normA);
            const imgB = loadPng(outPath);
            const g = geometry[item.vpId];
            lastAudit = opticsMod.auditNativePlateQuality({
                sceneId: item.sceneId,
                viewportId: item.vpId,
                style: item.style,
                img: imgB,
                prevImg: imgA,
                pills: g.pills,
                viewportWidth: g.width,
                dpr: 2,
                active,
                key,
            });
            stableMae = lastAudit.consecutiveFrameMae ?? 0;
            if (stableMae <= 0.5) break;
            await new Promise((r) => setTimeout(r, 260));
        }

        return {
            active,
            key,
            readyLine,
            consecutiveFrameMae: stableMae,
            interiorGradMean: lastAudit?.interiorGradMean ?? null,
            rimEdgeContrast: lastAudit?.rimEdgeContrast ?? null,
            qualityValid: Boolean(lastAudit?.valid),
            qualityIssues: lastAudit?.issues ?? [],
        };
    };

    try {
        console.log(
            `[NATIVE] Capturing ${expectedFiles.length} macOS NSGlassEffectView plates (WID=${host.wid}, prefs=${JSON.stringify(systemPrefs)})...`,
        );

        let lastVpId = null;
        for (const item of expectedFiles) {
            // Re-open a fresh native window on viewport transition (wide -> narrow) to eliminate
            // any AppKit resize/material stale state.
            if (lastVpId !== null && lastVpId !== item.vpId) {
                host.close();
                await new Promise((r) => setTimeout(r, 150));
                host = await spawnNativeHost(nativeBin, webDir);
                console.log(
                    `[NATIVE] Respawned fresh native window for viewport=${item.vpId} (WID=${host.wid})`,
                );
            }
            lastVpId = item.vpId;

            const outPath = path.join(nativeDir, item.filename);
            let meta = await captureOnePlate(host, item, outPath);
            let respawnedRetry = false;
            if (!meta.qualityValid) {
                console.warn(
                    `[NATIVE] WARN ${item.vpId}/${item.sceneId}/${item.style} failed initial quality audit (${meta.qualityIssues.join("; ")}); respawning fresh window to retry...`,
                );
                host.close();
                await new Promise((r) => setTimeout(r, 200));
                host = await spawnNativeHost(nativeBin, webDir);
                meta = await captureOnePlate(host, item, outPath, ":retry");
                respawnedRetry = true;
            }
            capturedCount += 1;
            fileRecords.push({
                ...item,
                relPath: `native/${item.filename}`,
                exists: fs.existsSync(outPath),
                active: meta.active,
                key: meta.key,
                consecutiveFrameMae: meta.consecutiveFrameMae,
                interiorGradMean: meta.interiorGradMean,
                rimEdgeContrast: meta.rimEdgeContrast,
                qualityValid: meta.qualityValid,
                qualityIssues: meta.qualityIssues,
                respawnedRetry,
            });
        }
    } finally {
        host.close();
    }

    // Explicit narrow-first fresh-window cross-check to diagnose/verify narrow-viewport material behavior
    let narrowOrderCrossCheck = null;
    const gridNarrowClear = expectedFiles.find(
        (f) =>
            f.vpId === "narrow" &&
            f.sceneId === "stress-grid-light" &&
            f.style === "clear",
    );
    if (gridNarrowClear) {
        const freshHost = await spawnNativeHost(nativeBin, webDir);
        try {
            const crossPath = path.join(
                nativeDir,
                "srgb-native-narrow-first-stress-grid-light-clear.png",
            );
            const crossMeta = await captureOnePlate(
                freshHost,
                gridNarrowClear,
                crossPath,
                ":narrow-first",
            );
            const mainImg = loadPng(
                path.join(nativeDir, gridNarrowClear.filename),
            );
            const crossImg = loadPng(crossPath);
            const diffMae = opticsMod.computeImageRegionMae(
                mainImg,
                crossImg,
                0,
                0,
                mainImg.width,
                mainImg.height,
                2,
            );
            narrowOrderCrossCheck = {
                sceneId: gridNarrowClear.sceneId,
                style: gridNarrowClear.style,
                relPath:
                    "native/srgb-native-narrow-first-stress-grid-light-clear.png",
                active: crossMeta.active,
                key: crossMeta.key,
                consecutiveFrameMae: crossMeta.consecutiveFrameMae,
                interiorGradMean: crossMeta.interiorGradMean,
                rimEdgeContrast: crossMeta.rimEdgeContrast,
                qualityValid: crossMeta.qualityValid,
                qualityIssues: crossMeta.qualityIssues,
                diffVsMainNarrowMae: diffMae,
            };
            console.log(
                `[NATIVE] Narrow-first cross-check: valid=${crossMeta.qualityValid}, interiorGrad=${crossMeta.interiorGradMean}, diffVsMain=${diffMae}`,
            );
        } finally {
            freshHost.close();
        }
    }

    const invalidCount = fileRecords.filter((r) => !r.qualityValid).length;
    return {
        status:
            capturedCount === expectedFiles.length && invalidCount === 0
                ? "ok"
                : capturedCount === expectedFiles.length
                  ? "ok-with-quality-warnings"
                  : "partial",
        capturedCount,
        expectedCount: expectedFiles.length,
        invalidCount,
        systemPrefs,
        narrowOrderCrossCheck,
        files: fileRecords,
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

async function runOpticsSweepMode(opts) {
    if (!opts.reuseBaseline || !fs.existsSync(opts.reuseBaseline)) {
        throw new Error(
            "--optics-sweep requires --reuse-baseline <optics_task1_dir>",
        );
    }
    const outDir =
        opts.outDir || path.join(ARTIFACT_BASE, `sweep-${makeRunId()}`);
    const webDir = path.join(outDir, "web");
    const binDir = path.join(outDir, "bin");
    const snapDir = path.join(webDir, "snaps");
    await fsp.mkdir(webDir, { recursive: true });
    await fsp.mkdir(binDir, { recursive: true });
    await fsp.mkdir(snapDir, { recursive: true });

    const systemMeta = getSystemMeta();
    const baseWebDir = path.join(opts.reuseBaseline, "web");
    // Copy static charts, wallpapers, LiquidUI vendor, and native ground-truth plates from baseline
    for (const entry of await fsp.readdir(baseWebDir)) {
        if (
            entry === "snaps" ||
            entry === "crops" ||
            entry === "report.html" ||
            entry.endsWith(".bundle.js") ||
            entry.endsWith(".bundle.css")
        ) {
            continue;
        }
        await fsp.cp(path.join(baseWebDir, entry), path.join(webDir, entry), {
            recursive: true,
        });
    }

    // Build unmodified formal A bundle for preview & shared CSS
    await bundleScenes(webDir);

    const variantRecords = [];
    for (const vid of opts.opticsSweep) {
        const spec = getOpticsVariant(vid);
        const slug = vid.replace(/[^a-z0-9-]/gi, "_");
        const built = await bundleScenes(webDir, {
            opticsVariant: vid,
            bundleSlug: slug,
        });
        variantRecords.push({
            id: spec.id,
            bundleSlug: slug,
            stage: spec.stage,
            label: spec.label,
            description: spec.description,
            factors: spec.factors,
            sourceSha256: built.patchInfo.sourceSha256,
            patchedSha256: built.patchInfo.patchedSha256,
            bundleSha256: built.bundleSha256,
            appliedPatches: built.patchInfo.appliedPatches,
            recommended:
                opts.recommendedVariant !== "" &&
                opts.recommendedVariant === spec.id,
        });
        console.log(
            `[SWEEP] Built isolated bundle ${built.bundleFile} (${built.patchInfo.appliedPatches.length} exact patches)`,
        );
    }

    // Write preview-manifest.json so `--preview` opens straight into Blind Selection across A / B / C / E
    // (exclude e-identity control since formal A is already in the blind lineup)
    await fsp.writeFile(
        path.join(webDir, "preview-manifest.json"),
        JSON.stringify(
            {
                runId: path.basename(outDir),
                createdAt: new Date().toISOString(),
                variants: variantRecords
                    .filter((v) => v.id !== "e-identity")
                    .map((v) => ({
                        id: v.id,
                        bundleSlug: v.bundleSlug,
                        label: v.label,
                        description: v.description,
                        stage: v.stage,
                        recommended: v.recommended,
                    })),
            },
            null,
            2,
        ),
    );

    const wkBin = path.join(binDir, "wk-compare");
    if (opts.sweepEngines.includes("wkwebview")) {
        swiftCompile(path.join(COMPARE_DIR, "wk-compare.swift"), wkBin, [
            "AppKit",
            "CoreGraphics",
            "ImageIO",
            "UniformTypeIdentifiers",
            "WebKit",
        ]);
    }

    const { server, port } = await startLoopbackServer(webDir);
    const baseUrl = `http://127.0.0.1:${port}/index.html`;
    const variantResults = [];
    const extraFlags = `${opts.withPerf ? "&withPerf=1" : ""}${opts.withFullAudit ? "&withFullAudit=1" : ""}`;

    try {
        // Interleave engines/variants cleanly: run variant-by-variant per engine so A (e-identity)
        // and experimental candidates share the same thermal/system window when --with-perf is set.
        for (const engine of opts.sweepEngines) {
            for (const vr of variantRecords) {
                const outJson = path.join(
                    outDir,
                    `variant-${engine}-${vr.bundleSlug}.json`,
                );
                const url = `${baseUrl}?mode=optics-variant&engine=${engine}&variantId=${encodeURIComponent(vr.id)}&bundle=${encodeURIComponent(vr.bundleSlug)}${extraFlags}`;
                console.log(
                    `[SWEEP] Running isolated variant ${vr.id} on ${engine}...`,
                );
                if (engine === "wkwebview") {
                    await runAsyncChild(wkBin, [url, outJson, snapDir]);
                } else {
                    await runAsyncChild(process.execPath, [
                        path.join(COMPARE_DIR, "chromium-compare.mjs"),
                        url,
                        outJson,
                        snapDir,
                    ]);
                }
                variantResults.push(
                    JSON.parse(await fsp.readFile(outJson, "utf8")),
                );
            }
        }
    } finally {
        await new Promise((resolve) => server.close(resolve));
    }

    const sweepMod = await import(path.join(COMPARE_DIR, "opticsSweep.ts"));
    await sweepMod.generateOpticsSweepReport({
        outDir,
        baselineDir: opts.reuseBaseline,
        system: systemMeta,
        variants: variantRecords,
        variantResults,
    });
    console.log(
        `\n[SWEEP] DONE -> ${outDir} (web/optics-sweep.html & web/index.html?mode=preview)`,
    );
}

async function main() {
    const opts = parseArgs(process.argv.slice(2));
    if (opts.preview) {
        await runPreviewMode(opts.previewDir, opts);
        return;
    }
    if (opts.opticsSweep.length > 0) {
        await runOpticsSweepMode(opts);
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
    const bundleMeta = await bundleScenes(webDir);
    systemMeta.bundleSha256 = bundleMeta.bundleSha256;
    systemMeta.profile = opts.profile;

    const { server, port } = await startLoopbackServer(webDir);
    const baseUrl = `http://127.0.0.1:${port}/index.html`;
    const querySuffix = `&profile=${encodeURIComponent(opts.profile)}${opts.skipPerf ? "&skipPerf=1" : ""}`;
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
                `${baseUrl}?mode=capture&engine=wkwebview${querySuffix}`,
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
                `${baseUrl}?mode=capture&engine=chromium${querySuffix}`,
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
            nativeStyles: opts.nativeStyles,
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
