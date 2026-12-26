import { execFileSync } from "node:child_process";
import { realpathSync } from "node:fs";
import { mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { transform } from "esbuild";
import { clientRoot, tsconfigPaths } from "./app-aliases.mjs";
import { packageApp } from "./build-apps.mjs";
import {
    auditCssTypography,
    auditJsxTypography,
    auditSubappThemeAndLocale,
} from "./check-boundaries.mjs";
import { createAppScaffold, validateAppId } from "./create-app.mjs";
import { loadProtocol } from "./load-protocol.mjs";
import { staticAppProtocol } from "./static-web-protocol.mjs";
import { validateStoreManifest } from "./store-assets.mjs";

const ALLOWED_PERMISSIONS = new Set([
    "storage",
    "network",
    "gateway",
    "user.identity",
]);

function validPermission(permission) {
    if (
        typeof permission !== "string" ||
        permission.length === 0 ||
        permission.length > 160
    ) {
        return false;
    }
    if (ALLOWED_PERMISSIONS.has(permission)) return true;
    return /^apps\.call:[a-z][a-z0-9]*(?:-[a-z0-9]+)*:[a-z][a-zA-Z0-9.]*$/.test(
        permission,
    );
}

function validOrigin(origin) {
    if (
        typeof origin !== "string" ||
        origin.length === 0 ||
        origin.length > 255
    ) {
        return false;
    }
    try {
        const parsed = new URL(origin);
        if (
            parsed.username ||
            parsed.password ||
            parsed.search ||
            parsed.hash
        ) {
            return false;
        }
        if (parsed.pathname !== "" && parsed.pathname !== "/") return false;
        if (parsed.protocol === "wss:") return true;
        return (
            parsed.protocol === "ws:" &&
            ["localhost", "127.0.0.1", "[::1]"].includes(parsed.hostname)
        );
    } catch {
        return false;
    }
}

export function formatStoreReadinessHint(readiness) {
    return `提示：当前尚未补齐正式上架必填资料（测试槽可先部署跑通后再补齐）：${readiness.missing.join("、")}`;
}

export async function validateManifest(clientDir, { strict = false } = {}) {
    const raw = await readFile(path.join(clientDir, "manifest.json"), "utf8");
    const manifest = JSON.parse(raw);
    if (!manifest || typeof manifest !== "object" || Array.isArray(manifest)) {
        throw new Error("client/manifest.json 必须是 JSON 对象");
    }
    validateAppId(manifest.id);
    if (
        manifest.schemaVersion !== 1 ||
        manifest.minimumHostVersion !== 1 ||
        manifest.stateVersion !== 1
    ) {
        throw new Error(
            "client/manifest.json 的 schemaVersion / minimumHostVersion / stateVersion 必须均为 1",
        );
    }
    if (
        typeof manifest.name !== "string" ||
        !manifest.name.trim() ||
        [...manifest.name].length > 64
    ) {
        throw new Error("client/manifest.json 的 name 无效");
    }
    if (
        typeof manifest.version !== "string" ||
        !/^\d+\.\d+\.\d+$/.test(manifest.version)
    ) {
        throw new Error(
            "client/manifest.json 的 version 必须是 X.Y.Z 语义化版本",
        );
    }
    if (
        manifest.description !== undefined &&
        (typeof manifest.description !== "string" ||
            [...manifest.description].length > 120 ||
            /[\x00-\x1f\x7f]/.test(manifest.description))
    ) {
        throw new Error(
            "client/manifest.json 的 description 不能超过 120 字符且不含控制字符",
        );
    }
    if (
        !Array.isArray(manifest.permissions) ||
        manifest.permissions.length > 64 ||
        !manifest.permissions.every(validPermission)
    ) {
        throw new Error(
            "client/manifest.json 包含非法或宿主保留权限（普通应用禁止声明 host.*）",
        );
    }
    if (
        !Array.isArray(manifest.networkOrigins) ||
        manifest.networkOrigins.length > 16 ||
        !manifest.networkOrigins.every(validOrigin)
    ) {
        throw new Error("client/manifest.json 的 networkOrigins 无效");
    }
    if (
        !manifest.actions ||
        typeof manifest.actions !== "object" ||
        Array.isArray(manifest.actions)
    ) {
        throw new Error("client/manifest.json 的 actions 必须是对象");
    }
    const storeResult = await validateStoreManifest(manifest, clientDir, {
        strict,
    });
    return { manifest, storeResult };
}

async function auditClientSources(clientDir) {
    const srcDir = path.join(clientDir, "src");
    const failures = [];
    async function walk(dir) {
        for (const entry of await readdir(dir, { withFileTypes: true })) {
            const full = path.join(dir, entry.name);
            if (entry.isDirectory()) {
                await walk(full);
                continue;
            }
            const rel = path.relative(clientDir, full);
            const source = await readFile(full, "utf8");
            if (entry.name.endsWith(".css")) {
                failures.push(...auditCssTypography(source, rel));
                continue;
            }
            let transformedCode = "";
            if (entry.name.endsWith(".tsx")) {
                const { code } = await transform(source, {
                    loader: "tsx",
                    jsx: "transform",
                    jsxFactory: "auditElement",
                });
                transformedCode = code;
                const nativeTags = [
                    ...code.matchAll(/\bauditElement\(\s*"([^"]+)"/g),
                ].map((m) => m[1]);
                if (nativeTags.length > 0) {
                    failures.push(
                        `${rel}: 禁止手写原生标签 ${[...new Set(nativeTags)].join(", ")}，请改用 @astryxdesign/core 组件`,
                    );
                }
                failures.push(...auditJsxTypography(code, rel));
            }
            if (/\.(tsx?|jsx?)$/.test(entry.name)) {
                failures.push(
                    ...auditSubappThemeAndLocale(source, transformedCode, rel),
                );
            }
            if (rel === path.join("src", "runtime.ts")) {
                if (
                    /\b(window|document|navigator|setTimeout|setInterval|fetch|WebSocket|Worker|XMLHttpRequest)\b/.test(
                        source,
                    )
                ) {
                    failures.push(
                        `${rel}: runtime.ts 必须是纯同步无副作用状态机，禁止使用浏览器/网络/定时器 API`,
                    );
                }
            }
            if (
                /\.(tsx?|jsx?)$/.test(entry.name) &&
                /\b(fetch\s*\(|new\s+(?:WebSocket|Worker|SharedWorker)\s*\(|XMLHttpRequest|window\.webkit)/.test(
                    source,
                )
            ) {
                failures.push(
                    `${rel}: 禁止在子应用中直接调用 fetch/WebSocket/Worker，请改用 @skynet/app-sdk 与 gateway.request 效果`,
                );
            }
        }
    }
    await walk(srcDir);
    if (failures.length > 0) {
        throw new Error(failures.join("\n"));
    }
}

function buildTsconfigContent() {
    const tsconfig = {
        compilerOptions: {
            target: "ES2022",
            lib: ["ES2022", "DOM", "DOM.Iterable"],
            module: "ESNext",
            moduleResolution: "Bundler",
            allowImportingTsExtensions: true,
            strict: true,
            jsx: "react-jsx",
            skipLibCheck: true,
            esModuleInterop: true,
            resolveJsonModule: true,
            noEmit: true,
            paths: tsconfigPaths(clientRoot),
        },
        include: ["src", `${clientRoot}packages/contracts/src/assets.d.ts`],
    };
    return `${JSON.stringify(tsconfig, null, 2)}\n`;
}

function runTool(binRelative, args, cwd) {
    const bin = path.join(clientRoot, binRelative);
    execFileSync(bin, args, {
        cwd,
        stdio: "inherit",
        env: {
            ...process.env,
            NODE_PATH: path.join(clientRoot, "node_modules"),
        },
    });
}

function parseProtoArgs(args) {
    const positional = [];
    let protoDir = null;
    let mainSchema = null;
    let release = false;
    for (let i = 0; i < args.length; i += 1) {
        if (args[i] === "--proto") {
            protoDir = args[i + 1] ?? null;
            mainSchema = args[i + 2] ?? null;
            if (!protoDir || !mainSchema) {
                throw new Error(
                    "--proto 需要同时提供 <proto-dir> 与 <main-schema>",
                );
            }
            i += 2;
        } else if (args[i] === "--release") {
            release = true;
        } else {
            positional.push(args[i]);
        }
    }
    return { positional, protoDir, mainSchema, release };
}

function canonicalJson(value) {
    if (Array.isArray(value)) return value.map(canonicalJson);
    if (value && typeof value === "object") {
        return Object.fromEntries(
            Object.keys(value)
                .sort()
                .map((key) => [key, canonicalJson(value[key])]),
        );
    }
    return value;
}

async function syncProtocol(clientDir, protoDir, mainSchema) {
    const root = await loadProtocol(mainSchema, path.resolve(protoDir));
    const outPath = path.join(clientDir, "src", "protocol.json");
    await writeFile(
        outPath,
        `${JSON.stringify(canonicalJson(root.toJSON()), null, 2)}\n`,
    );
    return outPath;
}

async function resolveRuntimePlugins(clientDir) {
    const protocolPath = path.join(clientDir, "src", "protocol.json");
    try {
        await readFile(protocolPath, "utf8");
    } catch {
        return [];
    }
    return [await staticAppProtocol(protocolPath)];
}

async function cmdInit(args) {
    const { positional, protoDir, mainSchema } = parseProtoArgs(args);
    const [id, name, rawDir] = positional;
    if (!id || !name || !rawDir) {
        throw new Error(
            "用法: skynet-client-toolchain init <app-id> <name> <client-dir> [--proto <proto-dir> <main-schema>]",
        );
    }
    const clientDir = path.resolve(rawDir);
    await createAppScaffold({
        id,
        name,
        destination: clientDir,
        withProtocol: Boolean(protoDir && mainSchema),
    });
    if (protoDir && mainSchema) {
        await syncProtocol(clientDir, protoDir, mainSchema);
    }
    await writeFile(
        path.join(clientDir, "tsconfig.json"),
        buildTsconfigContent(),
        { flag: "wx" },
    );
}

async function cmdCheck(args) {
    const { positional, protoDir, mainSchema, release } = parseProtoArgs(args);
    const [rawDir] = positional;
    if (!rawDir) {
        throw new Error(
            "用法: skynet-client-toolchain check [--release] <client-dir> [--proto <proto-dir> <main-schema>]",
        );
    }
    const clientDir = path.resolve(rawDir);
    const { storeResult } = await validateManifest(clientDir, {
        strict: release,
    });
    if (!release && !storeResult.readiness.ready) {
        console.log(formatStoreReadinessHint(storeResult.readiness));
    }
    if (protoDir && mainSchema) {
        await syncProtocol(clientDir, protoDir, mainSchema);
    }
    await auditClientSources(clientDir);

    const tsconfigPath = path.join(clientDir, "tsconfig.json");
    let tempTsconfig = null;
    try {
        await readFile(tsconfigPath, "utf8");
    } catch {
        tempTsconfig = path.join(
            await mkdtemp(path.join(tmpdir(), "skynet-tsconfig-")),
            "tsconfig.json",
        );
        const generated = JSON.parse(buildTsconfigContent());
        generated.include = [
            path.join(clientDir, "src"),
            `${clientRoot}packages/contracts/src/assets.d.ts`,
        ];
        await writeFile(
            tempTsconfig,
            `${JSON.stringify(generated, null, 2)}\n`,
        );
    }
    const tempOut = await mkdtemp(path.join(tmpdir(), "skynet-skapp-check-"));
    try {
        runTool(
            "node_modules/.bin/tsc",
            ["--noEmit", "-p", tempTsconfig ?? tsconfigPath],
            clientDir,
        );
        const runtimePlugins = await resolveRuntimePlugins(clientDir);
        await packageApp(clientDir, tempOut, { runtimePlugins });
        runTool(
            "node_modules/.bin/astryx",
            ["doctor", "--built", path.join(tempOut, "ui")],
            clientRoot,
        );
    } finally {
        await rm(tempOut, { recursive: true, force: true });
        if (tempTsconfig) {
            await rm(path.dirname(tempTsconfig), {
                recursive: true,
                force: true,
            });
        }
    }
}

async function cmdBuild(args) {
    const { positional, protoDir, mainSchema } = parseProtoArgs(args);
    const [rawDir, rawOut] = positional;
    if (!rawDir || !rawOut) {
        throw new Error(
            "用法: skynet-client-toolchain build <client-dir> <output-skapp-dir> [--proto <proto-dir> <main-schema>]",
        );
    }
    const clientDir = path.resolve(rawDir);
    const outDir = path.resolve(rawOut);
    await validateManifest(clientDir);
    if (protoDir && mainSchema) {
        await syncProtocol(clientDir, protoDir, mainSchema);
    }
    await auditClientSources(clientDir);
    const runtimePlugins = await resolveRuntimePlugins(clientDir);
    await packageApp(clientDir, outDir, { runtimePlugins });
    runTool(
        "node_modules/.bin/astryx",
        ["doctor", "--built", path.join(outDir, "ui")],
        clientRoot,
    );
}

function isDirectExecution() {
    if (!process.argv[1]) return false;
    try {
        return (
            realpathSync(process.argv[1]) ===
            realpathSync(fileURLToPath(import.meta.url))
        );
    } catch {
        return false;
    }
}

if (isDirectExecution()) {
    const [command, ...rest] = process.argv.slice(2);
    switch (command) {
        case "init":
            await cmdInit(rest);
            break;
        case "check":
            await cmdCheck(rest);
            break;
        case "build":
            await cmdBuild(rest);
            break;
        default:
            console.error(
                "用法: skynet-client-toolchain <init|check|build> [参数...]",
            );
            process.exit(2);
    }
}
