import { readFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

export const clientRoot = fileURLToPath(new URL("../../", import.meta.url));
const targets = readFileSync(new URL("./targets.txt", import.meta.url), "utf8")
    .trimEnd()
    .split("\n")
    .map((entry) => entry.split("|"));

export const platforms = Object.fromEntries(
    targets.map(([name, status, host, renderer, , detail]) => [
        name,
        {
            status,
            ...(host ? { host } : {}),
            renderer: renderer || null,
            detail,
        },
    ]),
);

export function defaultPlatform(host = process.platform) {
    return targets.find(
        (target) => target[2] === host && target[4] === "default",
    )?.[0];
}

export function requireBuildPlatform(name, host = process.platform) {
    const target = platforms[name];
    if (!target)
        throw new Error(`未知平台 ${name}；可查询 make client-platforms`);
    if (target.status !== "supported")
        throw new Error(`${name} 尚不可构建：${target.detail}`);
    if (target.host && target.host !== host)
        throw new Error(`${name} 需要 ${target.host} 构建环境，当前为 ${host}`);
    return target;
}

export async function installedVersions() {
    const manifest = JSON.parse(
        await readFile(`${clientRoot}package.json`, "utf8"),
    );
    return Object.fromEntries(
        ["react", "react-dom", "@astryxdesign/core"].map((name) => [
            name,
            manifest.dependencies[name],
        ]),
    );
}
