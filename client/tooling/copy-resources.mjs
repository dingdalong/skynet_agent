import { execFileSync } from "node:child_process";
import { cp, mkdir, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = fileURLToPath(new URL("../", import.meta.url));
const contents = process.argv[2];
if (!contents) throw new Error("App Contents path required");
await mkdir(path.join(contents, "Helpers"), { recursive: true });
await rm(path.join(contents, "Resources/workspace"), {
    recursive: true,
    force: true,
});
await cp(`${root}dist/workspace`, path.join(contents, "Resources/workspace"), {
    recursive: true,
});
await rm(path.join(contents, "Resources/builtins"), {
    recursive: true,
    force: true,
});
await cp(`${root}dist/builtins`, path.join(contents, "Resources/builtins"), {
    recursive: true,
});
const helpers = [
    [
        `${root}native/.build/c-core/process_launcher`,
        path.join(contents, "Helpers/process_launcher"),
    ],
    [
        `${root}native/.build/c-core/agent_worker`,
        path.join(contents, "Helpers/agent_worker"),
    ],
    [
        `${root}native/.build/out/Products/${process.env.CONFIGURATION ?? "Release"}/SkynetAppRuntime`,
        path.join(contents, "Helpers/SkynetAppRuntime"),
    ],
];
for (const [source, destination] of helpers) {
    await cp(source, destination);
}
const identity = process.env.EXPANDED_CODE_SIGN_IDENTITY;
if (identity && identity !== "-") {
    for (const [, destination] of helpers) {
        execFileSync("codesign", ["--force", "--sign", identity, destination], {
            stdio: "inherit",
        });
    }
}
