import { execFileSync } from "node:child_process";
import { cp, mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";
import "./generate-tokens.mjs";
import "./generate-protocol.mjs";
import { buildPresentation, packageApp } from "./build-apps.mjs";
import { staticWebProtocol } from "./static-web-protocol.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const output = path.join(root, "dist/web");
const workspaceWasm = process.argv[2];
if (!workspaceWasm) throw Error("请提供工作区 Wasm 产物");
const protocol = await staticWebProtocol(root);
await buildPresentation(path.join(root, "apps/host/web"), output);
await Promise.all([
    build({
        entryPoints: {
            "host-worker": path.join(
                root,
                "packages/web-host/src/host-worker.ts",
            ),
            "runtime-worker": path.join(
                root,
                "packages/web-host/src/runtime-worker.ts",
            ),
            "app-bootstrap": path.join(root, "apps/host/web/app-bootstrap.ts"),
            "catalog-frame": path.join(root, "apps/host/web/catalog-frame.ts"),
        },
        absWorkingDir: root,
        outdir: output,
        bundle: true,
        platform: "browser",
        format: "iife",
        target: "es2022",
        plugins: [protocol],
    }),
    cp(
        path.join(root, "apps/host/web/catalog-frame.html"),
        path.join(output, "catalog-frame.html"),
    ),
    cp(workspaceWasm, path.join(output, "workspace.wasm")),
]);
const ids = ["agent", "settings", "app-center"];
const builtins = path.join(output, "builtins");
await mkdir(builtins, { recursive: true });
for (const id of ids)
    await packageApp(
        path.join(root, "builtins", id),
        path.join(builtins, id + ".skapp"),
        { runtimePlugins: [protocol] },
    );
await writeFile(
    path.join(builtins, "catalog.json"),
    JSON.stringify(ids) + "\n",
);
execFileSync(
    process.execPath,
    [path.join(root, "tooling/host-version.mjs"), "--platform", "web"],
    { stdio: "inherit" },
);
