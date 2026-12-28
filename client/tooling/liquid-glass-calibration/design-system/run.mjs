#!/usr/bin/env node
/**
 * Builds and serves the lightweight Skynet Liquid Glass Design System workbench
 * strictly on loopback (127.0.0.1). Writes outputs into gitignored
 * `client/test-artifacts/liquid-glass/design-system/preview/`.
 */
import fs from "node:fs/promises";
import http from "node:http";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const CLIENT_DIR = path.resolve(SCRIPT_DIR, "../../..");
const OUT_DIR = path.join(
    CLIENT_DIR,
    "test-artifacts/liquid-glass/design-system/preview",
);

const args = process.argv.slice(2);
const buildOnly = args.includes("--build-only");
const portIdx = args.indexOf("--port");
const port =
    portIdx >= 0 && args[portIdx + 1]
        ? Number.parseInt(args[portIdx + 1], 10)
        : 18795;

if (!Number.isInteger(port) || port < 1 || port > 65535) {
    console.error(`无效端口：${args[portIdx + 1]}`);
    process.exit(2);
}

const esbuild = createRequire(path.join(CLIENT_DIR, "package.json"))("esbuild");

const inlineWebpPlugin = {
    name: "inline-webp",
    setup(build) {
        build.onResolve({ filter: /\.webp\?inline$/ }, (resolveArgs) => ({
            path: path.resolve(
                resolveArgs.resolveDir,
                resolveArgs.path.replace(/\?inline$/, ""),
            ),
            namespace: "inline-webp",
        }));
        build.onLoad({ filter: /.*/, namespace: "inline-webp" }, async (a) => {
            const buf = await fs.readFile(a.path);
            return {
                contents: `export default ${JSON.stringify(`data:image/webp;base64,${buf.toString("base64")}`)};`,
                loader: "js",
            };
        });
    },
};

async function buildWorkbench() {
    await fs.mkdir(OUT_DIR, { recursive: true });
    await fs.copyFile(
        path.join(SCRIPT_DIR, "index.html"),
        path.join(OUT_DIR, "index.html"),
    );

    const t0 = performance.now();
    await esbuild.build({
        entryPoints: [path.join(SCRIPT_DIR, "workbench.tsx")],
        outfile: path.join(OUT_DIR, "workbench.bundle.js"),
        bundle: true,
        format: "iife",
        jsx: "automatic",
        loader: { ".webp": "file", ".css": "css", ".woff2": "file" },
        plugins: [inlineWebpPlugin],
        alias: {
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
                "packages/app-sdk/src/bridge.ts",
            ),
            "@skynet/ui/s1": path.join(CLIENT_DIR, "packages/ui/src/s1.ts"),
            "@skynet/ui": path.join(CLIENT_DIR, "packages/ui/src/index.ts"),
        },
    });
    const ms = Math.round(performance.now() - t0);
    console.log(`[design-system] 构建完成（${ms}ms）-> ${OUT_DIR}`);
}

const MIME = {
    ".html": "text/html; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".webp": "image/webp",
    ".png": "image/png",
    ".svg": "image/svg+xml",
    ".woff2": "font/woff2",
};

await buildWorkbench();
if (buildOnly) {
    process.exit(0);
}

const server = http.createServer(async (req, res) => {
    const rawPath = (req.url || "/").split("?")[0];
    const rel = rawPath === "/" ? "index.html" : rawPath.replace(/^\/+/, "");
    const abs = path.resolve(OUT_DIR, rel);
    if (!abs.startsWith(OUT_DIR + path.sep) && abs !== OUT_DIR) {
        res.writeHead(403);
        res.end("Forbidden");
        return;
    }
    try {
        const data = await fs.readFile(abs);
        const ext = path.extname(abs).toLowerCase();
        res.writeHead(200, {
            "Content-Type": MIME[ext] || "application/octet-stream",
            "Cache-Control": "no-store",
        });
        res.end(data);
    } catch {
        res.writeHead(404);
        res.end("Not Found");
    }
});

const shutdown = () => {
    server.close(() => process.exit(0));
};
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);

server.listen(port, "127.0.0.1", () => {
    console.log(
        `[design-system] 交互展示台已启动：http://127.0.0.1:${port}/ （按 Ctrl+C 停止）`,
    );
});
