import { execFile } from "node:child_process";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { describe, expect, it } from "vitest";
import {
    formatStoreReadinessHint,
    validateManifest,
} from "./client-toolchain.mjs";
import {
    checkReleaseReadiness,
    ICON_MAX_BYTES,
    inspectImageBuffer,
    isValidStorePath,
    validateIconBuffer,
    validateScreenshotBuffer,
    validateStoreManifest,
} from "./store-assets.mjs";
import { TEST_TIMEOUTS } from "./web-test-support.mjs";

const clientDirRoot = fileURLToPath(new URL("../", import.meta.url));
const execFileAsync = promisify(execFile);

function makePng(width: number, height: number): Buffer {
    const buf = Buffer.alloc(29);
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(buf, 0);
    buf.writeUInt32BE(13, 8);
    buf.write("IHDR", 12, "ascii");
    buf.writeUInt32BE(width, 16);
    buf.writeUInt32BE(height, 20);
    return buf;
}

function makeWebpVp8l(width: number, height: number): Buffer {
    const buf = Buffer.alloc(30);
    buf.write("RIFF", 0, "ascii");
    buf.writeUInt32LE(22, 4);
    buf.write("WEBP", 8, "ascii");
    buf.write("VP8L", 12, "ascii");
    buf.writeUInt32LE(5, 16);
    buf[20] = 0x2f;
    const bits = ((width - 1) & 0x3fff) | (((height - 1) & 0x3fff) << 14);
    buf.writeUInt32LE(bits >>> 0, 21);
    return buf;
}

function makeWebpVp8x(width: number, height: number, flags = 0): Buffer {
    const buf = Buffer.alloc(30);
    buf.write("RIFF", 0, "ascii");
    buf.writeUInt32LE(22, 4);
    buf.write("WEBP", 8, "ascii");
    buf.write("VP8X", 12, "ascii");
    buf.writeUInt32LE(10, 16);
    buf[20] = flags;
    const w = width - 1;
    const h = height - 1;
    buf[24] = w & 0xff;
    buf[25] = (w >> 8) & 0xff;
    buf[26] = (w >> 16) & 0xff;
    buf[27] = h & 0xff;
    buf[28] = (h >> 8) & 0xff;
    buf[29] = (h >> 16) & 0xff;
    return buf;
}

function makeJpeg(width: number, height: number): Buffer {
    const buf = Buffer.alloc(23);
    buf[0] = 0xff;
    buf[1] = 0xd8;
    buf[2] = 0xff;
    buf[3] = 0xc0;
    buf.writeUInt16BE(11, 4);
    buf[6] = 8;
    buf.writeUInt16BE(height, 7);
    buf.writeUInt16BE(width, 9);
    buf[11] = 3;
    buf[21] = 0xff;
    buf[22] = 0xd9;
    return buf;
}

describe("store-assets image and manifest validation", () => {
    it("inspects real repository WebP icons and covers accurately", async () => {
        const icon = await readFile(
            path.join(clientDirRoot, "packages/tokens/artwork/agent.webp"),
        );
        expect(validateIconBuffer(icon, "store/icon.webp")).toEqual({
            format: "webp",
            mime: "image/webp",
            width: 256,
            height: 256,
        });

        const cover = await readFile(
            path.join(
                clientDirRoot,
                "builtins/agent/store/screenshots/01.webp",
            ),
        );
        expect(
            validateScreenshotBuffer(cover, "store/screenshots/01.webp"),
        ).toEqual({
            format: "webp",
            mime: "image/webp",
            width: 1080,
            height: 720,
        });
    });

    it("parses PNG, WebP (VP8L/VP8X), and JPEG and rejects animated WebP or spoofed SVG", () => {
        expect(inspectImageBuffer(makePng(512, 512))).toEqual({
            format: "png",
            mime: "image/png",
            width: 512,
            height: 512,
        });
        expect(inspectImageBuffer(makeWebpVp8l(256, 256))).toEqual({
            format: "webp",
            mime: "image/webp",
            width: 256,
            height: 256,
        });
        expect(inspectImageBuffer(makeWebpVp8x(1280, 800, 0x10))).toEqual({
            format: "webp",
            mime: "image/webp",
            width: 1280,
            height: 800,
        });
        expect(inspectImageBuffer(makeJpeg(1440, 900))).toEqual({
            format: "jpeg",
            mime: "image/jpeg",
            width: 1440,
            height: 900,
        });
        expect(() => inspectImageBuffer(makeWebpVp8x(512, 512, 0x02))).toThrow(
            /动态 WebP/,
        );
        expect(() =>
            inspectImageBuffer(
                Buffer.from("<svg xmlns='http://www.w3.org/2000/svg'/>"),
            ),
        ).toThrow(/不支持的图片格式/);
    });

    it("enforces icon and screenshot size, ratio, and format rules", () => {
        expect(() =>
            validateIconBuffer(makeJpeg(512, 512), "store/icon.jpg"),
        ).toThrow(/PNG 或 WebP/);
        expect(() =>
            validateIconBuffer(makePng(512, 256), "store/icon.png"),
        ).toThrow(/正方形/);
        expect(() =>
            validateIconBuffer(makePng(128, 128), "store/icon.png"),
        ).toThrow(/256–1024/);
        expect(() =>
            validateIconBuffer(
                Buffer.concat([
                    makePng(512, 512),
                    Buffer.alloc(ICON_MAX_BYTES),
                ]),
                "store/icon.png",
            ),
        ).toThrow(/512 KiB/);

        expect(() =>
            validateScreenshotBuffer(
                makePng(400, 300),
                "store/screenshots/01.png",
            ),
        ).toThrow(/尺寸无效/);
        expect(() =>
            validateScreenshotBuffer(
                makePng(2400, 500),
                "store/screenshots/01.png",
            ),
        ).toThrow(/宽高比/);
        expect(isValidStorePath("store/icon.png")).toBe(true);
        expect(isValidStorePath("ui/icon.png")).toBe(false);
        expect(isValidStorePath("store/../secret.png")).toBe(false);
    });

    it("supports lenient dev check and strict release check on real files", async () => {
        const dir = await mkdtemp(path.join(tmpdir(), "skynet-store-assets-"));
        try {
            await mkdir(path.join(dir, "store/screenshots"), {
                recursive: true,
            });
            await writeFile(
                path.join(dir, "store/icon.png"),
                makePng(512, 512),
            );
            await writeFile(
                path.join(dir, "store/screenshots/01.png"),
                makePng(1280, 800),
            );

            const partialManifest = {
                description: "便签",
                store: { category: "productivity" },
            };
            const lenient = await validateStoreManifest(partialManifest, dir, {
                strict: false,
            });
            expect(lenient.readiness.ready).toBe(false);
            expect(lenient.readiness.missing.length).toBeGreaterThanOrEqual(4);
            await expect(
                validateStoreManifest(partialManifest, dir, { strict: true }),
            ).rejects.toThrow(/正式上架资料不完整/);

            const completeManifest = {
                description: "轻量云端便签，支持多端同步。",
                store: {
                    category: "productivity",
                    introduction:
                        "随时记录灵感与待办。\n\n支持标签管理与云端实时同步。",
                    releaseNotes: "首次发布：支持创建、编辑和标签检索。",
                    icon: "store/icon.png",
                    screenshots: ["store/screenshots/01.png"],
                },
            };
            expect(checkReleaseReadiness(completeManifest).ready).toBe(true);
            const strict = await validateStoreManifest(completeManifest, dir, {
                strict: true,
            });
            expect(strict.readiness.ready).toBe(true);
            expect(strict.assetPaths).toEqual([
                "store/icon.png",
                "store/screenshots/01.png",
            ]);
        } finally {
            await rm(dir, { recursive: true, force: true });
        }
    });

    it(
        "scaffolds store structure, packs declared store assets into .skapp files, and enforces --release",
        async () => {
            const work = await mkdtemp(
                path.join(tmpdir(), "skynet-toolchain-store-"),
            );
            const srcDir = path.join(work, "client");
            const outDir = path.join(work, "out.skapp");
            const toolchain = path.join(
                clientDirRoot,
                "tooling/client-toolchain.mjs",
            );
            try {
                await execFileAsync(process.execPath, [
                    toolchain,
                    "init",
                    "demo-notes",
                    "演示便签",
                    srcDir,
                ]);
                // 常规模式允许测试槽暂缺展示资料并给出提醒（直接调 validateManifest 避免重复触发整包构建）
                const devCheck = await validateManifest(srcDir, {
                    strict: false,
                });
                expect(devCheck.storeResult.readiness.ready).toBe(false);
                expect(
                    formatStoreReadinessHint(devCheck.storeResult.readiness),
                ).toContain("提示：当前尚未补齐正式上架必填资料");

                // --release 模式在 CLI 入口直接拦截缺项（在 tsc/build 之前快速失败）
                await expect(
                    execFileAsync(process.execPath, [
                        toolchain,
                        "check",
                        "--release",
                        srcDir,
                    ]),
                ).rejects.toThrow();

                // 补齐 6 项正式资料后 --release 校验与真实 build 均通过，且未声明杂项不进入 .skapp
                await writeFile(
                    path.join(srcDir, "store/icon.png"),
                    makePng(512, 512),
                );
                await writeFile(
                    path.join(srcDir, "store/screenshots/01.png"),
                    makePng(1280, 800),
                );
                await writeFile(
                    path.join(srcDir, "store/unused-draft.txt"),
                    "ignored",
                );
                const manifestPath = path.join(srcDir, "manifest.json");
                const manifest = JSON.parse(
                    await readFile(manifestPath, "utf8"),
                );
                manifest.description = "轻量云端便签，支持多端同步与检索。";
                manifest.store = {
                    category: "productivity",
                    introduction:
                        "记录灵感与待办事项，自动云端同步并在桌面与移动端随时查阅。",
                    releaseNotes: "首次发布：支持创建、编辑和检索便签。",
                    icon: "store/icon.png",
                    screenshots: ["store/screenshots/01.png"],
                };
                await writeFile(
                    manifestPath,
                    `${JSON.stringify(manifest, null, 2)}\n`,
                );

                const strictCheck = await validateManifest(srcDir, {
                    strict: true,
                });
                expect(strictCheck.storeResult.readiness.ready).toBe(true);
                await execFileAsync(process.execPath, [
                    toolchain,
                    "build",
                    srcDir,
                    outDir,
                ]);
                const packed = JSON.parse(
                    await readFile(path.join(outDir, "manifest.json"), "utf8"),
                );
                expect(packed.files["store/icon.png"]).toMatch(
                    /^[0-9a-f]{64}$/,
                );
                expect(packed.files["store/screenshots/01.png"]).toMatch(
                    /^[0-9a-f]{64}$/,
                );
                expect(packed.files["store/unused-draft.txt"]).toBeUndefined();
            } finally {
                await rm(work, { recursive: true, force: true });
            }
        },
        TEST_TIMEOUTS.sync,
    );
});
