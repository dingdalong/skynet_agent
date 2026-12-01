import { createHash } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { fileHashes } from "./file-hashes.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));

async function hostVersion() {
    const { version } = JSON.parse(
        await readFile(path.join(root, "apps/host/package.json"), "utf8"),
    );
    const hash = createHash("sha256");
    if (process.argv[2] === "--platform" && process.argv[3] === "web") {
        const folder = path.join(root, "dist/web");
        hash.update(
            JSON.stringify(
                await fileHashes(
                    folder,
                    (name) => name === "host-version.json",
                ),
            ),
        );
        const build = hash.digest("hex").slice(0, 12);
        await writeFile(
            path.join(folder, "host-version.json"),
            JSON.stringify({ version, build }) + "\n",
        );
        return;
    }
    for (const folder of [
        "dist/workspace",
        "apps/host/apple",
        "apps/host/macos",
        "apps/host/ios",
        "native/apple/Sources",
        "native/core",
        "../common/native/agent_runtime",
    ]) {
        const files = await fileHashes(
            path.join(root, folder),
            (name) =>
                name.startsWith(".") ||
                [
                    "build",
                    "DerivedData",
                    "xcuserdata",
                    "Tests",
                    "tests",
                ].includes(name),
        );
        hash.update(JSON.stringify([folder, files]));
    }
    for (const file of ["dist/builtins/gateway.js", "native/Package.swift"]) {
        hash.update(await readFile(path.join(root, file)));
    }
    const build = hash.digest("hex").slice(0, 12);
    await writeFile(
        path.join(root, "dist/host-version.xcconfig"),
        `MARKETING_VERSION = ${version}\nSKYNET_BUILD_ID = ${build}\n`,
    );
}

await hostVersion();
