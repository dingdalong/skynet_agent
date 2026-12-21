import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
    appendFile,
    mkdir,
    mkdtemp,
    rm,
    symlink,
    writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");

export async function verifyClientPackages({
    coreNs,
    kctl,
    mongo,
    packEchoBundle,
    deployTestBundle,
    submitRelease,
    review,
    request,
    withAccount,
    readerUsername,
    until,
}) {
    const chunkBytes = 192 * 1024;
    const dir = await mkdtemp(join(tmpdir(), "skynet-package-e2e-"));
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
    // 构建器与 crane 导出失败后不能残留 .stage- / .export- / .archive- 暂存目录。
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
        const clientDir = join(dir, "client");
        await mkdir(join(clientDir, "ui"), { recursive: true });
        await Promise.all(
            Object.entries({ "manifest.json": manifestBytes, ...files }).map(
                ([path, bytes]) => writeFile(join(clientDir, path), bytes),
            ),
        );

        // 全部包校验规则已由 app_builder/app_center/platform_sdk 单元测试覆全；
        // K8s E2E 经真实 app-builder 验证代表性非法包（摘要篡改、符号链接）被拒绝且暂存目录零残留。
        const tamperedBundle = await packEchoBundle({
            version: "1.0.1",
            clientDir,
            mutateBundleDir: async (stage) => {
                await appendFile(
                    join(stage, "client/runtime.js"),
                    Buffer.from("changed"),
                );
            },
        });
        await assert.rejects(
            () => deployTestBundle("echo", "Echo", tamperedBundle),
            /摘要不匹配|client/,
            "摘要篡改的客户端包必须被构建器拒绝",
        );
        assert.deepEqual(await leftovers(), []);

        const symlinkBundle = await packEchoBundle({
            version: "1.0.1",
            clientDir,
            mutateBundleDir: async (stage) => {
                await symlink("runtime.js", join(stage, "client/link.js"));
            },
        });
        await assert.rejects(
            () => deployTestBundle("echo", "Echo", symlinkBundle),
            /符号链接/,
            "含符号链接的产物归档必须被构建器拒绝",
        );
        assert.deepEqual(await leftovers(), []);

        const validBundle = await packEchoBundle({
            version: "1.0.1",
            clientDir,
        });
        const deployed = await deployTestBundle("echo", "Echo", validBundle);
        assert.equal(deployed.status, "running");
        assert.deepEqual(await leftovers(), []);

        const pending = await submitRelease("echo", "Echo");
        assert.deepEqual(await leftovers(), []);
        assert.equal(
            (await directory()).services.find((item) => item.app_id === "echo")
                .pending.client.digest,
            digest,
        );
        await withAccount(readerUsername, async (reader) => {
            assert.notEqual(
                (await read(reader, digest, "manifest.json")).ret,
                1,
            );
        });

        // 写入足够多的分页记录后重建 app-center Pod，验证 PVC 持久化与 192 KiB 目录分页。
        await mongo(`
            const client = {version: "1.0.0", description: "目录分页".repeat(24),
                permissions: Array.from({length: 50}, (_, i) => "apps.call:echo:a" + "b".repeat(130) + i)};
            apps.insertMany(Array.from({length: 32}, (_, i) => ({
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
                { length: 32 },
                (_, index) => "page-" + String(index).padStart(2, "0"),
            ),
        );
        assert.equal((await review("echo", pending, true)).ret, 1);
        await withAccount(readerUsername, async (reader) => {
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
            "K8s App Builder + crane 客户端包校验、重启保留、192 KiB 目录分页与分块下载通过",
        );
    } finally {
        await rm(dir, { recursive: true, force: true });
    }
}
