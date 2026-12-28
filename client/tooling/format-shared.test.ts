import { execFileSync } from "node:child_process";
import {
    mkdir,
    mkdtemp,
    readFile,
    rm,
    symlink,
    writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

describe("shared formatter", () => {
    it("formats unstaged, staged and untracked files without touching ignored or linked files", async () => {
        const repository = await mkdtemp(join(tmpdir(), "skynet-format-"));
        try {
            const workspace = join(repository, "client");
            const tooling = join(workspace, "tooling");
            await mkdir(tooling, { recursive: true });
            const put = (name: string, data: string) =>
                writeFile(join(tooling, name), data);
            const read = (name: string) =>
                readFile(join(tooling, name), "utf8");
            const git = (...args: string[]) =>
                execFileSync(
                    "git",
                    ["-c", "core.hooksPath=/dev/null", ...args],
                    {
                        cwd: repository,
                        stdio: "pipe",
                    },
                );
            git("init", "--quiet");
            await writeFile(join(repository, ".gitignore"), "ignored.ts\n");
            const messy = "export const demo={enabled:true}\n";
            await put("unchanged.ts", messy);
            await put("unstaged.ts", "export const base = true;\n");
            git("add", ".");
            git(
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "commit",
                "--quiet",
                "-m",
                "fixture",
            );
            await put("staged.ts", messy);
            git("add", "client/tooling/staged.ts");
            await put("unstaged.ts", messy);
            await put("one revision.ts", messy);
            await put("ignored.ts", messy);
            await symlink(
                join(tooling, "unchanged.ts"),
                join(tooling, "link.ts"),
            );
            const originalIndex = git("diff", "--cached");
            const script = fileURLToPath(
                new URL("./format-shared.mjs", import.meta.url),
            );
            const run = (...args: string[]) =>
                execFileSync(process.execPath, [script, ...args], {
                    env: { ...process.env, SKYNET_CLIENT_WORKSPACE: workspace },
                    stdio: "pipe",
                });
            const formatted = "export const demo = { enabled: true };\n";

            // --check must fail on unformatted changed files without modifying any file on disk.
            expect(() => run("changed", "--check")).toThrow();
            for (const name of ["staged.ts", "unstaged.ts", "one revision.ts"])
                expect(await read(name)).toBe(messy);

            // Unknown flags and extra positional args fail fast instead of silently running --write.
            expect(() => run("changed", "--unknown")).toThrow(/不支持的参数/);
            expect(() => run("changed", "all")).toThrow(/多余的位置参数/);
            expect(await read("unstaged.ts")).toBe(messy);

            run("changed");
            for (const name of ["staged.ts", "unstaged.ts", "one revision.ts"])
                expect(await read(name)).toBe(formatted);
            expect(await read("unchanged.ts")).toBe(messy);
            expect(await read("ignored.ts")).toBe(messy);
            expect(git("diff", "--cached")).toEqual(originalIndex);
            expect(() => run("changed", "--check")).not.toThrow();

            // --check on "all" catches unchanged committed unformatted files without modifying them.
            expect(() => run("all", "--check")).toThrow();
            expect(await read("unchanged.ts")).toBe(messy);

            run("all");
            expect(await read("unchanged.ts")).toBe(formatted);
            expect(await read("ignored.ts")).toBe(messy);
            expect(() => run("all", "--check")).not.toThrow();
        } finally {
            await rm(repository, { recursive: true, force: true });
        }
    });
});
