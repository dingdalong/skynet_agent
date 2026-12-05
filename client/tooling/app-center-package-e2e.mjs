import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");

export async function verifyClientPackages({
    project,
    docker,
    compose,
    mongo,
    submit,
    review,
    request,
    withAccount,
    until,
    maximum,
}) {
    assert.equal(maximum, 65_536);
    const dir = await mkdtemp(join(tmpdir(), "skynet-package-e2e-"));
    const tags = [];
    const image = async (name, base, instructions, context = "-") => {
        const tag = `${project}-echo:client-${name}`;
        tags.push(tag);
        const args = context === "-" ? ["-"] : ["-f", "-", context];
        const build = docker("build", "-t", tag, ...args);
        build.child.stdin.end(`FROM ${base}\n${instructions}\n`);
        await build;
        return tag;
    };
    const ask = async (name, fields) => (await request(name, fields)).body;
    const directory = async (send = ask) => {
        const catalog = [];
        const services = [];
        let pages = 0;
        let after = "";
        do {
            const page = await send("AppCenterListReq", {
                after_app_id: after,
            });
            assert.equal(page.ret, 1);
            catalog.push(...page.catalog);
            services.push(...page.services);
            pages += 1;
            assert.ok(!page.next_app_id || page.next_app_id > after);
            after = page.next_app_id;
        } while (after);
        return { catalog, services, pages };
    };
    const read = (send, digest, path, offset = 0) =>
        send("AppCenterClientPackageFileReq", {
            app_id: "echo",
            digest,
            path,
            offset,
            max_bytes: maximum - 64,
        });
    const extractionContainers = async () => {
        const result = await docker(
            "ps",
            "-aq",
            "--filter",
            `label=io.skynet.project=${project}`,
            "--filter",
            "label=io.skynet.extract-client=true",
        );
        return result.stdout.trim().split("\n").filter(Boolean);
    };
    // 提取失败后包目录与暂存目录中均不能残留暂存目录或归档文件。
    const leftovers = async () => {
        const result = await compose(
            "exec",
            "-T",
            "app-center",
            "sh",
            "-c",
            'ls -A "$CLIENT_PACKAGE_ROOT/echo" "$CLIENT_PACKAGE_ROOT/.tmp" 2>/dev/null || true',
        );
        return result.stdout
            .split("\n")
            .filter((name) => /^\.(stage|archive)-/.test(name));
    };
    try {
        await compose(
            "exec",
            "-T",
            "app-center",
            "sh",
            "-ec",
            `work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
head -c 4096 /dev/zero > "$work/full"
tar -C "$work" -cf "$work/full.tar" full
head -c 700 "$work/full.tar" > "$work/truncated.tar"
truncate -s 4194304 "$work/sparse"
tar --format=gnu --sparse -C "$work" -cf "$work/sparse.tar" sparse
../server_template/bin/lua - "$work" <<'LUA'
package.cpath = "./luaclib/?.so;../server_template/luaclib/?.so;" .. package.cpath
local open = require "package_archive"
local path = arg[1]
local function read(name)
    local r <close> = open(path .. "/" .. name .. ".tar")
    local _, directory, size = r:next()
    assert(not directory and size > 0)
    assert(#r:read(size) == size and r:next() == nil)
end
read("full")
local ok, message = pcall(read, "truncated")
assert(not ok and message:find("提前结束", 1, true), message)
ok, message = pcall(read, "sparse")
assert(not ok and message:find("稀疏文件", 1, true), message)
LUA`,
        );
        const files = {
            "ui/index.html": Buffer.from("<!doctype html><title>Echo</title>"),
            "runtime.js": Buffer.from("globalThis.SkynetApp = {};"),
            "sample.bin": Buffer.alloc(3 * maximum + 11, 0xa7),
        };
        // 合并批量 sha256sum 后小文件极快完成，用多份中等载荷确保真实提取过程可被并发观测。
        for (let index = 0; index < 12; index++)
            files["ui/file-" + index] = Buffer.alloc(2 * 1024 * 1024, 0x5a);
        const manifest = {
            id: "echo",
            name: "Echo",
            version: "1.0.1",
            description: "客户端分块下载验收包",
            schemaVersion: 1,
            stateVersion: 1,
            minimumHostVersion: 1,
            permissions: ["storage", "network"],
            networkOrigins: ["wss://echo.example.test"],
            actions: {},
            files: Object.fromEntries(
                Object.entries(files).map(([path, bytes]) => [
                    path,
                    sha(bytes),
                ]),
            ),
        };
        const manifestBytes = Buffer.from(JSON.stringify(manifest));
        const digest = sha(manifestBytes);
        await mkdir(join(dir, "client/ui"), { recursive: true });
        await Promise.all(
            Object.entries({ "manifest.json": manifestBytes, ...files }).map(
                ([path, bytes]) => writeFile(join(dir, "client", path), bytes),
            ),
        );
        const valid = await image(
            "valid",
            `${project}-echo:test`,
            'COPY client /opt/skynet/client\nVOLUME ["/package-extraction-fixture"]',
            dir,
        );
        for (const [name, invalid] of [
            ["digest", "RUN printf changed >> /opt/skynet/client/runtime.js"],
            ["link", "RUN ln -s runtime.js /opt/skynet/client/link.js"],
            [
                "oversize",
                "RUN truncate -s 16777217 /opt/skynet/client/sample.bin",
            ],
            ["undeclared", "RUN touch /opt/skynet/client/extra"],
        ]) {
            const tag = await image(name, valid, invalid);
            await assert.rejects(submit("echo", "Echo", tag));
            assert.deepEqual(await extractionContainers(), []);
            assert.deepEqual(await leftovers(), []);
        }
        // 清单类缺陷在宿主侧写出变体包，确保服务端拒绝宿主必然拒绝的包。
        const declare = (pkg) => {
            pkg.manifest.files = Object.fromEntries(
                Object.entries(pkg.files).map(([path, bytes]) => [
                    path,
                    sha(bytes),
                ]),
            );
        };
        const variant = async (name, change, instructions = "") => {
            const pkg = {
                manifest: structuredClone(manifest),
                files: { ...files },
            };
            change(pkg);
            const context = join(dir, "variant-" + name);
            const entries = {
                "manifest.json": Buffer.from(JSON.stringify(pkg.manifest)),
                ...pkg.files,
            };
            for (const [path, bytes] of Object.entries(entries)) {
                const target = join(context, "client", path);
                await mkdir(dirname(target), { recursive: true });
                await writeFile(target, bytes);
            }
            return image(
                name,
                `${project}-echo:test`,
                "COPY client /opt/skynet/client\n" + instructions,
                context,
            );
        };
        for (const [name, change, instructions] of [
            ["id", (pkg) => (pkg.manifest.id = "other")],
            ["name", (pkg) => (pkg.manifest.name = "Other")],
            [
                "host-permission",
                (pkg) => (pkg.manifest.permissions = ["storage", "host.apps"]),
            ],
            [
                "missing-entry",
                (pkg) => {
                    delete pkg.files["runtime.js"];
                    declare(pkg);
                },
            ],
            [
                "manifest-size",
                (pkg) =>
                    (pkg.manifest.sessionDefaults = {
                        padding: "x".repeat(70 * 1024),
                    }),
            ],
            [
                "entries",
                (pkg) => {
                    for (let index = 0; index < 520; index++)
                        pkg.files["ui/many-" + index] = Buffer.from("x");
                    declare(pkg);
                },
            ],
            ["actions-array", (pkg) => (pkg.manifest.actions = [])],
            [
                "action-schema",
                (pkg) =>
                    (pkg.manifest.actions = {
                        run: {
                            title: "运行",
                            input: { type: "object" },
                            output: { type: "null" },
                        },
                    }),
            ],
            [
                "case",
                (pkg) =>
                    (pkg.manifest.files["RUNTIME.js"] =
                        pkg.manifest.files["runtime.js"]),
                "RUN cp /opt/skynet/client/runtime.js /opt/skynet/client/RUNTIME.js",
            ],
            [
                "total",
                () => {},
                "RUN for index in 1 2 3 4 5; do head -c 15728640 /dev/zero > /opt/skynet/client/big-$index; done",
            ],
        ]) {
            const tag = await variant(name, change, instructions);
            await assert.rejects(submit("echo", "Echo", tag), name);
            assert.deepEqual(await extractionContainers(), []);
            assert.deepEqual(await leftovers(), []);
        }
        const volume = async (id) => {
            const inspect = await docker(
                "inspect",
                "-f",
                "{{range .Mounts}}{{.Name}}{{end}}",
                id,
            ).catch(() => null);
            return inspect?.stdout.trim();
        };
        const submission = submit("echo", "Echo", valid);
        // Keep the rejection handled while concurrently inspecting and querying.
        submission.catch(() => {});
        try {
            const instance = await (async () => {
                const end = Date.now() + 30_000;
                while (Date.now() < end) {
                    const [id] = await extractionContainers();
                    const found = id && (await volume(id));
                    if (found) return found;
                    await new Promise((resolve) => setTimeout(resolve, 25));
                }
                throw Error("等待超时 提取容器与匿名卷存在");
            })();
            const page = await ask("AppCenterListReq");
            assert.equal(page.ret, 1);
            assert.notEqual(
                page.services.find(({ app_id }) => app_id === "echo")?.pending
                    ?.client?.digest,
                digest,
                "目录请求被阻塞至包提取完成",
            );
            await submission;
            assert.deepEqual(await extractionContainers(), []);
            await assert.rejects(docker("volume", "inspect", instance));
        } finally {
            await submission.catch(() => {});
        }
        const pending = await submission;
        assert.equal(
            (await directory()).services.find((item) => item.app_id === "echo")
                .pending.client.digest,
            digest,
        );
        await withAccount("docker-reader", async (reader, login) => {
            assert.equal(login.max_message_bytes, maximum);
            assert.notEqual(
                (await read(reader, digest, "manifest.json")).ret,
                1,
            );
        });

        // Persist enough legitimate-sized version records to require a second
        // directory frame. Restart while Echo is pending to exercise startup pruning.
        await mongo(`
            const client = {version: "1.0.0", description: "目录分页".repeat(24),
                permissions: Array.from({length: 50}, (_, i) => "apps.call:echo:a" + "b".repeat(130) + i)};
            apps.insertMany(Array.from({length: 12}, (_, i) => ({
                _id: "page-" + String(i).padStart(2, "0"),
                pending: {name: "分页测试", client}
            })));
        `);
        await compose("restart", "app-center");
        await until(
            async () => (await ask("AppCenterListReq")).ret === 1,
            "重启后的应用中心目录",
        );
        const paged = await directory();
        assert.ok(paged.pages > 1);
        assert.deepEqual(
            paged.services
                .filter(({ app_id }) => app_id.startsWith("page-"))
                .map(({ app_id }) => app_id),
            Array.from(
                { length: 12 },
                (_, index) => "page-" + String(index).padStart(2, "0"),
            ),
        );
        assert.equal((await review("echo", pending, true)).ret, 1);
        await withAccount("docker-reader", async (reader) => {
            const approved = await directory(reader);
            assert.deepEqual(approved.services, []);
            const client = approved.catalog.find(
                ({ app_id }) => app_id === "echo",
            ).client;
            assert.equal(client.digest, digest);
            assert.equal(client.version, manifest.version);
            assert.equal(client.build, digest.slice(0, 12));
            assert.deepEqual(client.network_origins, manifest.networkOrigins);
            for (const [path, expected] of [
                ["manifest.json", manifestBytes],
                ...Object.entries(files).filter(
                    ([path]) => !path.startsWith("ui/file-"),
                ),
            ]) {
                let offset = 0;
                const parts = [];
                do {
                    const response = await read(reader, digest, path, offset);
                    assert.equal(response.ret, 1);
                    assert.equal(response.size, expected.length);
                    const bytes = Buffer.from(response.data, "base64");
                    assert.ok(bytes.length > 0 && bytes.length <= maximum - 64);
                    parts.push(bytes);
                    offset += bytes.length;
                } while (offset < expected.length);
                assert.equal(sha(Buffer.concat(parts)), sha(expected));
                if (path === "sample.bin") assert.ok(parts.length > 3);
            }
            assert.notEqual(
                (await read(reader, digest, "../manifest.json")).ret,
                1,
            );
        });
        console.log(
            "Docker 客户端包校验、重启保留、64 KiB 目录分页与分块下载通过",
        );
    } finally {
        await rm(dir, { recursive: true, force: true });
        for (const tag of tags.reverse())
            await docker("image", "rm", tag).catch(() => {});
    }
}
