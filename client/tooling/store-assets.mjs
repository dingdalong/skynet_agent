import { lstat, readFile } from "node:fs/promises";
import path from "node:path";

export const STORE_CATEGORIES = [
    "productivity",
    "developer",
    "utilities",
    "media",
    "collaboration",
    "information",
    "lifestyle",
];

const STORE_CATEGORY_SET = new Set(STORE_CATEGORIES);
const STORE_KEYS = new Set([
    "category",
    "introduction",
    "releaseNotes",
    "icon",
    "screenshots",
]);

export const MIN_DESCRIPTION_CHARS = 4;
export const MAX_DESCRIPTION_CHARS = 120;
export const MIN_INTRODUCTION_CHARS = 10;
export const MAX_INTRODUCTION_CHARS = 2000;
export const MIN_RELEASE_NOTES_CHARS = 4;
export const MAX_RELEASE_NOTES_CHARS = 500;

export const ICON_MIN_PX = 256;
export const ICON_MAX_PX = 1024;
export const ICON_MAX_BYTES = 512 * 1024;

export const SCREENSHOT_MIN_COUNT = 1;
export const SCREENSHOT_MAX_COUNT = 5;
export const SCREENSHOT_MAX_BYTES = 2 * 1024 * 1024;
export const SCREENSHOT_MIN_SHORT_PX = 480;
export const SCREENSHOT_MIN_LONG_PX = 640;
export const SCREENSHOT_MAX_LONG_PX = 3840;
export const SCREENSHOT_MIN_RATIO = 0.45;
export const SCREENSHOT_MAX_RATIO = 2.2;

const JPEG_SOF_MARKERS = new Set([
    0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce,
    0xcf,
]);

const CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/;
const MULTILINE_CONTROL_RE = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/;

function charLength(value) {
    return Array.from(value).length;
}

export function isValidStoreCategory(value) {
    return typeof value === "string" && STORE_CATEGORY_SET.has(value);
}

export function isValidStorePath(relPath) {
    if (
        typeof relPath !== "string" ||
        relPath.length <= 6 ||
        Buffer.byteLength(relPath, "utf8") > 256
    ) {
        return false;
    }
    if (
        !relPath.startsWith("store/") ||
        relPath.endsWith("/") ||
        relPath.includes("//") ||
        relPath.includes("\\") ||
        CONTROL_CHAR_RE.test(relPath)
    ) {
        return false;
    }
    return relPath
        .split("/")
        .every(
            (seg) =>
                seg !== "" &&
                seg !== "." &&
                seg !== ".." &&
                /^[A-Za-z0-9._@+~-]+$/.test(seg),
        );
}

function inspectPng(buf) {
    if (buf.length < 24) {
        throw new Error("PNG 文件不完整");
    }
    const chunkLen = buf.readUInt32BE(8);
    const chunkType = buf.toString("ascii", 12, 16);
    if (chunkLen !== 13 || chunkType !== "IHDR") {
        throw new Error("PNG 头部缺少有效 IHDR 块");
    }
    const width = buf.readUInt32BE(16);
    const height = buf.readUInt32BE(20);
    if (width <= 0 || height <= 0) {
        throw new Error("PNG 像素尺寸无效");
    }
    return { format: "png", mime: "image/png", width, height };
}

function inspectWebp(buf) {
    if (buf.length < 30) {
        throw new Error("WebP 文件不完整");
    }
    const chunk = buf.toString("ascii", 12, 16);
    if (chunk === "VP8 ") {
        if ((buf[20] & 0x01) !== 0) {
            throw new Error("WebP VP8 不是有效关键帧");
        }
        if (buf[23] !== 0x9d || buf[24] !== 0x01 || buf[25] !== 0x2a) {
            throw new Error("WebP VP8 帧头魔数无效");
        }
        const width = buf.readUInt16LE(26) & 0x3fff;
        const height = buf.readUInt16LE(28) & 0x3fff;
        if (width <= 0 || height <= 0) {
            throw new Error("WebP 像素尺寸无效");
        }
        return { format: "webp", mime: "image/webp", width, height };
    }
    if (chunk === "VP8L") {
        if (buf[20] !== 0x2f) {
            throw new Error("WebP VP8L 帧头魔数无效");
        }
        const bits = buf.readUInt32LE(21);
        const width = (bits & 0x3fff) + 1;
        const height = ((bits >>> 14) & 0x3fff) + 1;
        return { format: "webp", mime: "image/webp", width, height };
    }
    if (chunk === "VP8X") {
        if ((buf[20] & 0x02) !== 0) {
            throw new Error("不支持动态 WebP 动画图片，请使用静态图片");
        }
        const width = (buf[24] | (buf[25] << 8) | (buf[26] << 16)) + 1;
        const height = (buf[27] | (buf[28] << 8) | (buf[29] << 16)) + 1;
        if (width <= 0 || height <= 0) {
            throw new Error("WebP 像素尺寸无效");
        }
        return { format: "webp", mime: "image/webp", width, height };
    }
    throw new Error("不支持的 WebP 子格式");
}

function inspectJpeg(buf) {
    if (buf.length < 4) {
        throw new Error("JPEG 文件不完整");
    }
    let pos = 2;
    while (pos < buf.length) {
        while (pos < buf.length && buf[pos] !== 0xff) pos += 1;
        while (pos < buf.length && buf[pos] === 0xff) pos += 1;
        if (pos >= buf.length) break;
        const marker = buf[pos];
        pos += 1;
        if (marker === 0xd9 || marker === 0xda) break;
        if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
        if (pos + 2 > buf.length) {
            throw new Error("JPEG 段头不完整");
        }
        const segLen = buf.readUInt16BE(pos);
        if (segLen < 2 || pos + segLen > buf.length) {
            throw new Error("JPEG 段长度无效");
        }
        if (JPEG_SOF_MARKERS.has(marker)) {
            if (segLen < 7) {
                throw new Error("JPEG SOF 段不完整");
            }
            const height = buf.readUInt16BE(pos + 3);
            const width = buf.readUInt16BE(pos + 5);
            if (width <= 0 || height <= 0) {
                throw new Error("JPEG 像素尺寸无效");
            }
            return { format: "jpeg", mime: "image/jpeg", width, height };
        }
        pos += segLen;
    }
    throw new Error("无法读取 JPEG 像素尺寸");
}

export function inspectImageBuffer(input) {
    const buf = Buffer.isBuffer(input) ? input : Buffer.from(input);
    if (buf.length < 12) {
        throw new Error("图片文件内容过短或无效");
    }
    if (
        buf[0] === 0x89 &&
        buf[1] === 0x50 &&
        buf[2] === 0x4e &&
        buf[3] === 0x47 &&
        buf[4] === 0x0d &&
        buf[5] === 0x0a &&
        buf[6] === 0x1a &&
        buf[7] === 0x0a
    ) {
        return inspectPng(buf);
    }
    if (
        buf.toString("ascii", 0, 4) === "RIFF" &&
        buf.toString("ascii", 8, 12) === "WEBP"
    ) {
        return inspectWebp(buf);
    }
    if (buf[0] === 0xff && buf[1] === 0xd8) {
        return inspectJpeg(buf);
    }
    throw new Error("不支持的图片格式（仅支持真实 PNG、WebP 或 JPEG 文件）");
}

export function validateIconBuffer(buf, relPath = "") {
    const label = relPath ? `应用图标 ${relPath}` : "应用图标";
    if (!buf || buf.length === 0) {
        throw new Error(`${label} 为空`);
    }
    if (buf.length > ICON_MAX_BYTES) {
        throw new Error(`${label} 体积超过 512 KiB 上限`);
    }
    const info = inspectImageBuffer(buf);
    if (info.format !== "png" && info.format !== "webp") {
        throw new Error(
            `${label} 仅支持 PNG 或 WebP 格式（检测到 ${info.format}）`,
        );
    }
    if (info.width !== info.height) {
        throw new Error(
            `${label} 必须为正方形（当前 ${info.width}x${info.height}）`,
        );
    }
    if (info.width < ICON_MIN_PX || info.width > ICON_MAX_PX) {
        throw new Error(
            `${label} 尺寸须为 ${ICON_MIN_PX}–${ICON_MAX_PX} px 正方形（当前 ${info.width}x${info.height}）`,
        );
    }
    return info;
}

export function validateScreenshotBuffer(buf, relPath = "") {
    const label = relPath ? `应用展示图 ${relPath}` : "应用展示图";
    if (!buf || buf.length === 0) {
        throw new Error(`${label} 为空`);
    }
    if (buf.length > SCREENSHOT_MAX_BYTES) {
        throw new Error(`${label} 体积超过 2 MiB 上限`);
    }
    const info = inspectImageBuffer(buf);
    if (
        info.format !== "png" &&
        info.format !== "webp" &&
        info.format !== "jpeg"
    ) {
        throw new Error(`${label} 仅支持 PNG、WebP 或 JPEG 格式`);
    }
    const shortSide = Math.min(info.width, info.height);
    const longSide = Math.max(info.width, info.height);
    const ratio = info.width / info.height;
    if (
        shortSide < SCREENSHOT_MIN_SHORT_PX ||
        longSide < SCREENSHOT_MIN_LONG_PX ||
        longSide > SCREENSHOT_MAX_LONG_PX
    ) {
        throw new Error(
            `${label} 尺寸无效（需短边 ≥ ${SCREENSHOT_MIN_SHORT_PX}px 且长边 ${SCREENSHOT_MIN_LONG_PX}–${SCREENSHOT_MAX_LONG_PX}px，当前 ${info.width}x${info.height}）`,
        );
    }
    if (ratio < SCREENSHOT_MIN_RATIO || ratio > SCREENSHOT_MAX_RATIO) {
        throw new Error(
            `${label} 宽高比超出 ${SCREENSHOT_MIN_RATIO}–${SCREENSHOT_MAX_RATIO} 允许范围（当前 ${info.width}x${info.height}）`,
        );
    }
    return info;
}

async function readStoreFile(clientDir, relPath) {
    const root = path.resolve(clientDir);
    const full = path.resolve(root, relPath);
    if (!full.startsWith(root + path.sep)) {
        throw new Error(`素材路径越界：${relPath}`);
    }
    let stats;
    try {
        stats = await lstat(full);
    } catch {
        throw new Error(`缺少清单声明的素材文件：${relPath}`);
    }
    if (stats.isSymbolicLink() || !stats.isFile()) {
        throw new Error(`素材文件必须是普通文件（禁止符号链接）：${relPath}`);
    }
    return readFile(full);
}

export function checkReleaseReadiness(manifest) {
    const missing = [];
    const desc =
        typeof manifest?.description === "string"
            ? manifest.description.trim()
            : "";
    const descLen = charLength(desc);
    if (
        descLen < MIN_DESCRIPTION_CHARS ||
        descLen > MAX_DESCRIPTION_CHARS ||
        CONTROL_CHAR_RE.test(desc)
    ) {
        missing.push("一句话简介（description，4–120 字）");
    }
    const store =
        manifest?.store &&
        typeof manifest.store === "object" &&
        !Array.isArray(manifest.store)
            ? manifest.store
            : {};
    if (!isValidStoreCategory(store.category)) {
        missing.push("应用分类（store.category）");
    }
    const intro =
        typeof store.introduction === "string" ? store.introduction.trim() : "";
    const introLen = charLength(intro);
    if (
        introLen < MIN_INTRODUCTION_CHARS ||
        introLen > MAX_INTRODUCTION_CHARS ||
        MULTILINE_CONTROL_RE.test(store.introduction ?? "")
    ) {
        missing.push("详细介绍（store.introduction，10–2000 字）");
    }
    const notes =
        typeof store.releaseNotes === "string" ? store.releaseNotes.trim() : "";
    const notesLen = charLength(notes);
    if (
        notesLen < MIN_RELEASE_NOTES_CHARS ||
        notesLen > MAX_RELEASE_NOTES_CHARS ||
        MULTILINE_CONTROL_RE.test(store.releaseNotes ?? "")
    ) {
        missing.push("版本更新说明（store.releaseNotes，4–500 字）");
    }
    if (!isValidStorePath(store.icon)) {
        missing.push("应用图标（store.icon，256–1024px 正方形 PNG/WebP）");
    }
    if (
        !Array.isArray(store.screenshots) ||
        store.screenshots.length < SCREENSHOT_MIN_COUNT ||
        store.screenshots.length > SCREENSHOT_MAX_COUNT ||
        !store.screenshots.every(isValidStorePath)
    ) {
        missing.push("应用展示图（store.screenshots，1–5 张 PNG/WebP/JPEG）");
    }
    return { ready: missing.length === 0, missing };
}

export async function validateStoreManifest(
    manifest,
    clientDir,
    { strict = false } = {},
) {
    const assetPaths = [];
    const store = manifest.store;
    if (store !== undefined) {
        if (!store || typeof store !== "object" || Array.isArray(store)) {
            throw new Error("client/manifest.json 的 store 必须是 JSON 对象");
        }
        for (const key of Object.keys(store)) {
            if (!STORE_KEYS.has(key)) {
                throw new Error(
                    `client/manifest.json.store 包含不支持的字段：${key}`,
                );
            }
        }
        if (store.category !== undefined && store.category !== "") {
            if (!isValidStoreCategory(store.category)) {
                throw new Error(
                    `client/manifest.json.store.category 无效（允许值：${STORE_CATEGORIES.join(", ")}）`,
                );
            }
        }
        if (store.introduction !== undefined && store.introduction !== "") {
            if (
                typeof store.introduction !== "string" ||
                charLength(store.introduction) > MAX_INTRODUCTION_CHARS ||
                MULTILINE_CONTROL_RE.test(store.introduction)
            ) {
                throw new Error(
                    "client/manifest.json.store.introduction 无效（最多 2000 字符且不含非法控制字符）",
                );
            }
        }
        if (store.releaseNotes !== undefined && store.releaseNotes !== "") {
            if (
                typeof store.releaseNotes !== "string" ||
                charLength(store.releaseNotes) > MAX_RELEASE_NOTES_CHARS ||
                MULTILINE_CONTROL_RE.test(store.releaseNotes)
            ) {
                throw new Error(
                    "client/manifest.json.store.releaseNotes 无效（最多 500 字符且不含非法控制字符）",
                );
            }
        }
        if (store.icon !== undefined && store.icon !== "") {
            if (!isValidStorePath(store.icon)) {
                throw new Error(
                    "client/manifest.json.store.icon 路径无效（须位于 store/ 目录下的安全相对路径）",
                );
            }
            const bytes = await readStoreFile(clientDir, store.icon);
            validateIconBuffer(bytes, store.icon);
            assetPaths.push(store.icon);
        }
        if (store.screenshots !== undefined) {
            if (
                !Array.isArray(store.screenshots) ||
                store.screenshots.length > SCREENSHOT_MAX_COUNT
            ) {
                throw new Error(
                    "client/manifest.json.store.screenshots 必须是最多 5 项的路径数组",
                );
            }
            const seen = new Set();
            for (const rel of store.screenshots) {
                if (!isValidStorePath(rel)) {
                    throw new Error(
                        `client/manifest.json.store.screenshots 包含无效路径：${String(rel)}`,
                    );
                }
                if (seen.has(rel)) {
                    throw new Error(
                        `client/manifest.json.store.screenshots 包含重复路径：${rel}`,
                    );
                }
                seen.add(rel);
                const bytes = await readStoreFile(clientDir, rel);
                validateScreenshotBuffer(bytes, rel);
                assetPaths.push(rel);
            }
        }
    }

    const readiness = checkReleaseReadiness(manifest);
    if (strict && !readiness.ready) {
        throw new Error(
            `正式上架资料不完整，请先补齐以下必填项：${readiness.missing.join("、")}`,
        );
    }

    return {
        assetPaths: [...new Set(assetPaths)],
        readiness,
    };
}
