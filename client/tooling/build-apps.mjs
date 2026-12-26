import { build as buildWeb } from "vite";
import react from "@vitejs/plugin-react";
import { build } from "esbuild";
import { createRequire } from "node:module";
import { copyFile, readFile, writeFile, mkdir, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { fileHashes } from "./file-hashes.mjs";
import { appAliases, clientRoot } from "./app-aliases.mjs";
import { validateStoreManifest } from "./store-assets.mjs";

const root = clientRoot;
const aliases = appAliases(root);
const toolchainRequire = createRequire(import.meta.url);

function toolchainResolvePlugin() {
    return {
        name: "skynet-toolchain-resolve",
        resolveId(source) {
            if (
                source.startsWith("@astryxdesign/") ||
                source.startsWith("@heroicons/") ||
                source === "protobufjs" ||
                source.startsWith("protobufjs/")
            ) {
                try {
                    return toolchainRequire.resolve(source);
                } catch {
                    return null;
                }
            }
            return null;
        },
    };
}

export async function buildPresentation(source, output) {
    const insideClient = path.resolve(source).startsWith(path.resolve(root));
    await buildWeb({
        configFile: false,
        envDir: false,
        publicDir: false,
        css: {
            postcss: {
                plugins: [],
            },
        },
        root: source,
        base: "./",
        cacheDir: insideClient
            ? undefined
            : path.join(tmpdir(), "skynet-vite-cache"),
        plugins: [toolchainResolvePlugin(), react()],
        resolve: {
            alias: [
                {
                    find: /^@astryxdesign\/core$/,
                    replacement: toolchainRequire.resolve("@astryxdesign/core"),
                },
                ...Object.entries(aliases).map(([find, replacement]) => ({
                    find,
                    replacement,
                })),
            ],
        },
        build: {
            outDir: output,
            emptyOutDir: true,
            modulePreload: false,
            cssCodeSplit: false,
            rolldownOptions: { output: { format: "iife" } },
        },
    });
    const html = path.join(output, "index.html");
    // Static IIFE bundles work on WebKit's private custom URL scheme.
    await writeFile(
        html,
        (await readFile(html, "utf8")).replaceAll('type="module"', "defer"),
    );
}

export async function packageApp(source, output, { runtimePlugins = [] } = {}) {
    const manifest = JSON.parse(
        await readFile(path.join(source, "manifest.json"), "utf8"),
    );
    const { assetPaths } = await validateStoreManifest(manifest, source, {
        strict: false,
    });
    await rm(output, { force: true, recursive: true });
    await mkdir(output, { recursive: true });
    await buildPresentation(source, path.join(output, "ui"));
    await build({
        entryPoints: [path.join(source, "src/runtime.ts")],
        outfile: path.join(output, "runtime.js"),
        bundle: true,
        platform: "neutral",
        format: "iife",
        globalName: "SkynetRuntime",
        target: "es2020",
        plugins: runtimePlugins,
        inject: [`${root}packages/app-runtime/src/text-codec.ts`],
        alias: aliases,
        nodePaths: [`${root}node_modules`],
        footer: { js: "globalThis.SkynetApp = SkynetRuntime.default;" },
    });
    for (const relPath of assetPaths) {
        const dest = path.join(output, relPath);
        await mkdir(path.dirname(dest), { recursive: true });
        await copyFile(path.join(source, relPath), dest);
    }
    const files = await fileHashes(output);
    await writeFile(
        path.join(output, "manifest.json"),
        `${JSON.stringify({ ...manifest, files }, null, 2)}\n`,
    );
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
    await import("./generate-tokens.mjs");
    await import("./generate-protocol.mjs");
    if (process.argv[2]) {
        const source = path.resolve(process.argv[2]);
        const manifest = JSON.parse(
            await readFile(path.join(source, "manifest.json"), "utf8"),
        );
        await packageApp(
            source,
            path.resolve(
                process.argv[3] ?? `${root}dist/packages/${manifest.id}.skapp`,
            ),
        );
    } else {
        await buildPresentation(`${root}apps/host`, `${root}dist/workspace`);
        await build({
            entryPoints: [`${root}packages/app-sdk/src/platform.ts`],
            outfile: `${root}dist/builtins/gateway.js`,
            bundle: true,
            platform: "neutral",
            format: "iife",
            globalName: "GatewayProtocol",
            target: "es2020",
            inject: [`${root}packages/app-runtime/src/text-codec.ts`],
        });
        for (const name of ["settings", "agent", "app-center"]) {
            await packageApp(
                `${root}builtins/${name}`,
                `${root}dist/builtins/${name}.skapp`,
            );
        }
    }
}
