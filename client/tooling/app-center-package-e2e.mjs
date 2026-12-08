import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");

export async function verifyClientPackages({
    project,
    coreNs,
    registry,
    pushRegistry,
    echoBasePush,
    docker,
    kctl,
    mongo,
    submit,
    review,
    request,
    withAccount,
    until,
}) {
    const chunkBytes = 192 * 1024;
    const dir = await mkdtemp(join(tmpdir(), "skynet-package-e2e-"));
    const pushedTags = [];
    const image = async (name, base, instructions, context = "-") => {
        const pushTag = `${pushRegistry}/${project}-echo:client-${name}`;
        const pullRef = `${registry}/${project}-echo:client-${name}`;
        pushedTags.push(pushTag);
        const args = context === "-" ? ["-"] : ["-f", "-", context];
        const build = docker("build", "-t", pushTag, ...args);
        build.child.stdin.end(`FROM ${base}\n${instructions}\n`);
        await build;
        await docker("push", pushTag);
        return pullRef;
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
            max_bytes: chunkBytes,
        });
    // crane 导出失败后不能残留 .stage- 或 .export- 暂存目录。
    const leftovers = async () => {
        const result = await kctl(
            "-n",
            coreNs,
            "exec",
            "deploy/app-center",
            "--",
            "sh",
            "-c",
            'ls -A "$CLIENT_PACKAGE_ROOT/echo" "$CLIENT_PACKAGE_ROOT/.tmp" 2>/dev/null || true',
        );
        return result.stdout
            .split("\n")
            .filter((name) => /^\.(stage|export|archive)-/.test(name));
    };
    try {
        const files = {
            "ui/index.html": Buffer.from("<!doctype html><title>Echo</title>"),
            "runtime.js": Buffer.from("globalThis.SkynetApp = {};"),
            "sample.bin": Buffer.alloc(3 * chunkBytes + 11, 0xa7),
        };
        for (let index = 0; index < 8; index++)
            files["ui/file-" + index] = Buffer.alloc(1024 * 1024, 0x5a);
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
        const validPush = `${pushRegistry}/${project}-echo:client-valid`;
        const valid = await image(
            "valid",
            echoBasePush,
            "COPY client /opt/skynet/client",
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
            const ref = await image(name, validPush, invalid);
            await assert.rejects(submit("echo", "Echo", ref), name);
            assert.deepEqual(await leftovers(), []);
        }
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
                echoBasePush,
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
            const ref = await variant(name, change, instructions);
            await assert.rejects(submit("echo", "Echo", ref), name);
            assert.deepEqual(await leftovers(), []);
        }

        const pending = await submit("echo", "Echo", valid);
        assert.deepEqual(await leftovers(), []);
        assert.equal(
            (await directory()).services.find((item) => item.app_id === "echo")
                .pending.client.digest,
            digest,
        );
        await withAccount("k8s-reader", async (reader) => {
            assert.notEqual(
                (await read(reader, digest, "manifest.json")).ret,
                1,
            );
        });

        // 写入足够多的分页记录后重建 app-center Pod，验证 PVC 持久化与 64 KiB 目录分页。
        await mongo(`
            const client = {version: "1.0.0", description: "目录分页".repeat(24),
                permissions: Array.from({length: 50}, (_, i) => "apps.call:echo:a" + "b".repeat(130) + i)};
            apps.insertMany(Array.from({length: 12}, (_, i) => ({
                _id: "page-" + String(i).padStart(2, "0"),
                pending: {name: "分页测试", client}
            })));
        `);
        await kctl("-n", coreNs, "rollout", "restart", "deployment/app-center");
        await kctl(
            "-n",
            coreNs,
            "rollout",
            "status",
            "deployment/app-center",
            "--timeout=90s",
        );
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
        await withAccount("k8s-reader", async (reader) => {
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
                    assert.ok(bytes.length > 0 && bytes.length <= chunkBytes);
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
            "K8s crane 客户端包校验、重启保留、64 KiB 目录分页与分块下载通过",
        );
    } finally {
        await rm(dir, { recursive: true, force: true });
        for (const tag of pushedTags.reverse())
            await docker("image", "rm", tag).catch(() => {});
    }
}
