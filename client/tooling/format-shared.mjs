import { execFileSync } from "node:child_process";
import { lstat, realpath } from "node:fs/promises";
import { createRequire } from "node:module";
import { dirname, resolve } from "node:path";
import { clientWorkspace } from "./generated-file.mjs";

const scope = process.argv[2] ?? "changed";
if (!["changed", "all"].includes(scope))
    throw new Error(`无效的格式化范围：${scope}`);

const workspace = await realpath(clientWorkspace);
const paths = [
    "apps/host/src",
    "apps/host/web",
    "builtins",
    "packages",
    "tooling",
    "vitest.config.mts",
];
const git = (...args) =>
    execFileSync("git", [...args, "-z", "--", ...paths], { cwd: workspace })
        .toString("utf8")
        .split("\0")
        .filter(Boolean);
const changed =
    scope === "all"
        ? git("ls-files", "--cached", "--others", "--exclude-standard")
        : [
              ...git(
                  "diff",
                  "--cached",
                  "--name-only",
                  "--no-renames",
                  "--diff-filter=AMT",
                  "--relative",
              ),
              ...git(
                  "ls-files",
                  "--modified",
                  "--others",
                  "--exclude-standard",
              ),
          ];
const ignored = new Set(
    git("ls-files", "--cached", "--ignored", "--exclude-standard"),
);
const files = [];
for (const entry of [...new Set(changed)].sort()) {
    if (ignored.has(entry)) continue;
    const path = resolve(workspace, entry);
    if (
        path.startsWith(workspace + "/") &&
        (await lstat(path).catch(() => null))?.isFile() &&
        (await realpath(path)) === path
    )
        files.push(path);
}

const require = createRequire(import.meta.url);
const prettier = resolve(
    dirname(require.resolve("prettier/package.json")),
    "bin/prettier.cjs",
);
for (let index = 0; index < files.length; index += 100) {
    execFileSync(
        process.execPath,
        [
            prettier,
            "--write",
            "--ignore-unknown",
            "--",
            ...files.slice(index, index + 100),
        ],
        { cwd: workspace, stdio: "inherit" },
    );
}
