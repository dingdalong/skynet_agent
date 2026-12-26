import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { deflateSync } from "node:zlib";

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const sampleIconPath = new URL(
    "../builtins/agent/store/icon.webp",
    import.meta.url,
);
const sampleScreenshotPath = new URL(
    "../builtins/agent/store/screenshots/01.webp",
    import.meta.url,
);

const CRC32_TABLE = (() => {
    const table = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
        let c = i;
        for (let k = 0; k < 8; k++) {
            c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
        }
        table[i] = c >>> 0;
    }
    return table;
})();

function crc32(buf) {
    let c = 0xffffffff;
    for (let i = 0; i < buf.length; i++) {
        c = CRC32_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
    }
    return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
    const typeBuf = Buffer.from(type, "ascii");
    const lenBuf = Buffer.alloc(4);
    lenBuf.writeUInt32BE(data.length, 0);
    const crcBuf = Buffer.alloc(4);
    crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
    return Buffer.concat([lenBuf, typeBuf, data, crcBuf]);
}

// 生成一张合法 800x600 且体积 > 3*192 KiB（约 680 KiB）的确定性静态 PNG 展示图，用于真实验证分块下载与 SHA-256 校验。
function buildLargeValidPng() {
    const width = 800;
    const height = 600;
    const raw = Buffer.alloc(height * (1 + width * 3));
    let seed = 0x12345678;
    for (let y = 0; y < height; y++) {
        const rowOffset = y * (1 + width * 3);
        raw[rowOffset] = 0;
        if (y < 300) {
            for (let x = 0; x < width * 3; x++) {
                seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
                raw[rowOffset + 1 + x] = (seed >>> 24) & 0xff;
            }
        }
    }
    const ihdr = Buffer.alloc(13);
    ihdr.writeUInt32BE(width, 0);
    ihdr.writeUInt32BE(height, 4);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // RGB
    const idat = deflateSync(raw, { level: 1 });
    return Buffer.concat([
        Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
        pngChunk("IHDR", ihdr),
        pngChunk("IDAT", idat),
        pngChunk("IEND", Buffer.alloc(0)),
    ]);
}

export async function verifyClientPackages({
    coreNs,
    kctl,
    mongo,
    prepareEchoSourceTree,
    buildEchoClientSource,
    deployTestBundle,
    submitRelease,
    review,
    request,
    withAccount,
    readerUsername,
    until,
}) {
    const chunkBytes = 192 * 1024;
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

    const iconBytes = await readFile(sampleIconPath);
    const screenshotBytes = await readFile(sampleScreenshotPath);
    const largePngBytes = buildLargeValidPng();
    assert.ok(
        largePngBytes.length > 3 * chunkBytes &&
            largePngBytes.length < 2 * 1024 * 1024,
        `大展示图体积不符合分块测试区间: ${largePngBytes.length}`,
    );

    // 1. 先验证测试槽允许暂缺上架资料（可正常封闭编译并运行），但正式提审（submit_release）必被服务端 fail-closed 拦截。
    const incompleteClient = buildEchoClientSource({
        version: "1.0.0",
        description: "缺少完整上架资料的测试包",
        permissions: ["storage", "network"],
        networkOrigins: ["wss://echo.example.test"],
        store: {
            category: "utilities",
            introduction: "",
            releaseNotes: "",
            icon: "",
            screenshots: [],
        },
    });
    const incompleteSource = await prepareEchoSourceTree({
        version: "1.0.0",
        clientFiles: incompleteClient,
    });
    const incompleteDeployed = await deployTestBundle(
        "echo",
        "Echo",
        incompleteSource,
    );
    assert.equal(incompleteDeployed.status, "running");
    await assert.rejects(
        () => submitRelease("echo", "Echo"),
        /正式上架|分类|图标|展示图|详细介绍|更新说明/,
        "缺少正式上架资料的客户端包必须被 submit_release 拦截",
    );

    // 2. 完整客户端源码（同时故意携带被篡改的 client/tsconfig.json 与 client/src/protocol.json，验证平台忽略并重生成覆盖）
    const validClient = buildEchoClientSource({
        version: "1.0.1",
        description: "客户端分块下载验收包",
        permissions: ["storage", "network"],
        networkOrigins: ["wss://echo.example.test"],
        store: {
            category: "developer",
            introduction:
                "用于 K8s 跨应用验收的 Echo 示例应用，支持客户端分块下载、完整性校验与商店展示图预览。",
            releaseNotes: "1.0.1：补齐标准上架资料、应用图标与展示图。",
            icon: "store/icon.webp",
            screenshots: [
                "store/screenshots/01.webp",
                "store/screenshots/02.png",
            ],
        },
        storeAssets: {
            "client/store/icon.webp": iconBytes,
            "client/store/screenshots/01.webp": screenshotBytes,
            "client/store/screenshots/02.png": largePngBytes,
        },
        extraFiles: {
            "client/tsconfig.json": Buffer.from(
                '{"compilerOptions":{"paths":{"*":["/etc/passwd"]}}}\n',
            ),
            "client/src/protocol.json": Buffer.from('{"tampered":true}\n'),
        },
    });

    // 3. 经真实 app-builder 验证代表性非法源码（夹带 package.json、Git 符号链接、违反 Astryx 原生标签审计）被拒绝且暂存目录零残留。
    const smuggledSource = await prepareEchoSourceTree({
        version: "1.0.1",
        clientFiles: validClient,
        extraFiles: {
            "client/package.json": Buffer.from(
                '{"scripts":{"postinstall":"id"}}\n',
            ),
        },
    });
    await assert.rejects(
        () => deployTestBundle("echo", "Echo", smuggledSource),
        /不允许|白名单|package\.json/,
        "夹带 client/package.json 的仓库提交必须被构建器拒绝",
    );
    assert.deepEqual(await leftovers(), []);

    const symlinkSource = await prepareEchoSourceTree({
        version: "1.0.1",
        clientFiles: validClient,
        symlinks: {
            "client/src/link.ts": "runtime.ts",
        },
    });
    await assert.rejects(
        () => deployTestBundle("echo", "Echo", symlinkSource),
        /符号链接|120000/,
        "含 Git 符号链接的提交必须被构建器拒绝",
    );
    assert.deepEqual(await leftovers(), []);

    const badAstryxClient = buildEchoClientSource({
        version: "1.0.1",
        description: "包含非法原生标签的客户端",
        permissions: ["storage", "network"],
        networkOrigins: ["wss://echo.example.test"],
        store: {
            category: "developer",
            introduction: "用于验证封闭编译阶段拦截原生 HTML 标签。",
            releaseNotes: "1.0.1：非法标签负面验证。",
            icon: "store/icon.webp",
            screenshots: ["store/screenshots/01.webp"],
        },
        storeAssets: {
            "client/store/icon.webp": iconBytes,
            "client/store/screenshots/01.webp": screenshotBytes,
        },
        invalidView: true,
    });
    const badAstryxSource = await prepareEchoSourceTree({
        version: "1.0.1",
        clientFiles: badAstryxClient,
    });
    await assert.rejects(
        () => deployTestBundle("echo", "Echo", badAstryxSource),
        /原生标签|@astryxdesign\/core|编译/,
        "使用原生 HTML 标签的客户端源码必须被封闭构建器拒绝",
    );
    assert.deepEqual(await leftovers(), []);

    // 4. 合法源码封闭编译并部署（包含被平台忽略并覆盖的 tsconfig.json 与 protocol.json）
    const validSource = await prepareEchoSourceTree({
        version: "1.0.1",
        clientFiles: validClient,
    });
    const deployed = await deployTestBundle("echo", "Echo", validSource);
    assert.equal(deployed.status, "running");
    assert.deepEqual(await leftovers(), []);

    const pending = await submitRelease("echo", "Echo");
    assert.deepEqual(await leftovers(), []);
    const pendingClient = (await directory()).services.find(
        (item) => item.app_id === "echo",
    ).pending.client;
    const digest = pendingClient.digest;
    assert.match(digest, /^[0-9a-f]{64}$/, `客户端包摘要无效: ${digest}`);
    assert.equal(pendingClient.category, "developer");
    assert.equal(pendingClient.icon, "store/icon.webp");
    assert.deepEqual(pendingClient.screenshots, [
        "store/screenshots/01.webp",
        "store/screenshots/02.png",
    ]);

    // 管理员可预览待审申请的 store 图标与展示图，但不得经此路径读取待审 runtime.js；普通用户一律被拒。
    assert.equal(
        (await read(ask, digest, "store/icon.webp")).ret,
        1,
        "管理员应能预览待审应用图标",
    );
    assert.equal(
        (await read(ask, digest, "store/screenshots/01.webp")).ret,
        1,
        "管理员应能预览待审展示图",
    );
    assert.notEqual(
        (await read(ask, digest, "runtime.js")).ret,
        1,
        "待审预览通道不得放行非声明素材文件",
    );
    await withAccount(readerUsername, async (reader) => {
        assert.notEqual((await read(reader, digest, "manifest.json")).ret, 1);
        assert.notEqual((await read(reader, digest, "store/icon.webp")).ret, 1);
    });

    // 5. 写入足够多的分页记录后重建 app-center Pod，验证 PVC 持久化与 192 KiB 目录分页。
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
        "--timeout=180s",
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
        const echoEntry = approved.catalog.find(
            ({ app_id }) => app_id === "echo",
        );
        const client = echoEntry.client;
        assert.ok(
            typeof echoEntry.developer === "string" &&
                echoEntry.developer.length > 0,
            "已上架业务应用必须带服务端可信开发者名",
        );
        assert.equal(client.digest, digest);
        assert.equal(client.version, "1.0.1");
        assert.equal(client.build, digest.slice(0, 12));
        assert.equal(client.category, "developer");
        assert.equal(client.icon, "store/icon.webp");
        assert.deepEqual(client.screenshots, [
            "store/screenshots/01.webp",
            "store/screenshots/02.png",
        ]);
        assert.deepEqual(client.network_origins, ["wss://echo.example.test"]);

        const downloadAll = async (filePath) => {
            let offset = 0;
            const parts = [];
            let declaredSize = 0;
            do {
                const response = await read(reader, digest, filePath, offset);
                assert.equal(response.ret, 1);
                declaredSize = response.size;
                const bytes = Buffer.from(response.data, "base64");
                assert.ok(bytes.length > 0 && bytes.length <= chunkBytes);
                parts.push(bytes);
                offset += bytes.length;
            } while (offset < declaredSize);
            return { bytes: Buffer.concat(parts), chunks: parts.length };
        };

        const manifestDl = await downloadAll("manifest.json");
        assert.equal(sha(manifestDl.bytes), digest);
        const compiledManifest = JSON.parse(manifestDl.bytes.toString("utf8"));
        assert.equal(compiledManifest.version, "1.0.1");
        assert.ok(compiledManifest.files["runtime.js"]);
        assert.ok(compiledManifest.files["ui/index.html"]);

        for (const [filePath, expectedHash] of [
            ["runtime.js", compiledManifest.files["runtime.js"]],
            ["ui/index.html", compiledManifest.files["ui/index.html"]],
            ["store/icon.webp", sha(iconBytes)],
            ["store/screenshots/01.webp", sha(screenshotBytes)],
            ["store/screenshots/02.png", sha(largePngBytes)],
        ]) {
            const dl = await downloadAll(filePath);
            assert.equal(
                sha(dl.bytes),
                expectedHash,
                `${filePath} 分块下载后摘要不匹配`,
            );
            if (filePath === "store/screenshots/02.png") {
                assert.ok(
                    dl.chunks > 3,
                    `大展示图分块数应 > 3，实际=${dl.chunks}`,
                );
            }
        }
        assert.notEqual(
            (await read(reader, digest, "../manifest.json")).ret,
            1,
        );
    });
    console.log(
        "K8s 封闭构建客户端包校验、忽略篡改 tsconfig/protocol、重启保留、192 KiB 目录分页与分块下载通过",
    );
}
