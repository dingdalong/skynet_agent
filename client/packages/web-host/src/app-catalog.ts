import {
    isStoreCategory,
    type AppSummary,
    type StoreCategory,
} from "@skynet/contracts";
import { toBase64 } from "@skynet/app-sdk/protocol";
import type { DocumentStore } from "./indexed-db-store";
import { checkSchema } from "./schema";
import { HostError, isRecord, object } from "./support";

export const INSTALLED_APPS_KEY = "installed-apps";
export const PACKAGE_KEY_PREFIX = "packages/";
export const MAX_MANIFEST_BYTES = 65_536;
export const MAX_PACKAGE_FILES = 256;
export const MAX_FILE_BYTES = 16_777_216;
export const MAX_PACKAGE_BYTES = 67_108_864;
export const MAX_STORE_ICON_BYTES = 512 * 1024;
export const MAX_STORE_SCREENSHOT_BYTES = 2 * 1024 * 1024;
const STORE_ALLOWED_KEYS = new Set([
    "category",
    "introduction",
    "releaseNotes",
    "icon",
    "screenshots",
]);
const ILLEGAL_MULTILINE_CTRL_RE = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/;

export type InstalledAppRecord = {
    digest: string;
    permissions: string[];
    networkOrigins: string[];
    source: "catalog";
    distributor: string;
};

export type StoredPackage = {
    manifest: Uint8Array;
    files: Record<string, Uint8Array>;
};

export type PackagedAsset = {
    type: string;
    base64: string;
};

export type StoreAssetFile = {
    type: "image/png" | "image/webp" | "image/jpeg";
    bytes: Uint8Array;
};

export type AppEntry = {
    id: string;
    name: string;
    version: string;
    build: string;
    digest?: string;
    description?: string;
    category?: StoreCategory;
    introduction?: string;
    releaseNotes?: string;
    icon?: string;
    screenshots?: string[];
    size: number;
    networkOrigins: string[];
    permissions: string[];
    defaults: Record<string, unknown>;
    actions: AppSummary["actions"];
    html: string;
    styles?: string;
    runtime: string;
    source?: "builtin" | "catalog";
    distributor?: string;
    stateKey?: string;
    assets?: Record<string, PackagedAsset>;
    storeFiles?: Record<string, StoreAssetFile>;
};

export async function digest(data: BufferSource) {
    return Array.from(
        new Uint8Array(await crypto.subtle.digest("SHA-256", data)),
        (value) => value.toString(16).padStart(2, "0"),
    ).join("");
}

export async function catalogStateKey(distributor: string, id: string) {
    const hash = await digest(new TextEncoder().encode(distributor));
    return "catalog-" + hash.slice(0, 16) + "-" + id;
}

export function validAppId(id: string): boolean {
    return (
        new TextEncoder().encode(id).length <= 63 &&
        /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/.test(id)
    );
}

export function validDigest(value: string): boolean {
    return /^[0-9a-f]{64}$/.test(value);
}

export function safePackagePath(path: string): boolean {
    if (
        !path ||
        new TextEncoder().encode(path).length > 1024 ||
        /[\\?#\x00-\x1f\x7f]/.test(path)
    )
        return false;
    return path
        .split("/")
        .every((part) => Boolean(part) && part !== "." && part !== "..");
}

export function safeStoreAssetPath(path: string): boolean {
    if (
        !path ||
        !path.startsWith("store/") ||
        path.length <= 6 ||
        path.length > 256 ||
        path.endsWith("/") ||
        path.includes("//") ||
        /[\\?#\x00-\x1f\x7f]/.test(path)
    ) {
        return false;
    }
    return path
        .split("/")
        .every(
            (part) =>
                Boolean(part) &&
                part !== "." &&
                part !== ".." &&
                /^[A-Za-z0-9._@+~-]+$/.test(part),
        );
}

export function detectSafeRasterMime(
    bytes: Uint8Array,
): "image/png" | "image/webp" | "image/jpeg" | null {
    if (bytes.byteLength < 12) return null;
    if (
        bytes[0] === 0x89 &&
        bytes[1] === 0x50 &&
        bytes[2] === 0x4e &&
        bytes[3] === 0x47 &&
        bytes[4] === 0x0d &&
        bytes[5] === 0x0a &&
        bytes[6] === 0x1a &&
        bytes[7] === 0x0a
    ) {
        return "image/png";
    }
    if (
        bytes[0] === 0x52 &&
        bytes[1] === 0x49 &&
        bytes[2] === 0x46 &&
        bytes[3] === 0x46 &&
        bytes[8] === 0x57 &&
        bytes[9] === 0x45 &&
        bytes[10] === 0x42 &&
        bytes[11] === 0x50
    ) {
        if (
            bytes.byteLength >= 21 &&
            bytes[12] === 0x56 &&
            bytes[13] === 0x50 &&
            bytes[14] === 0x38 &&
            bytes[15] === 0x58 &&
            (bytes[20] & 0x02) !== 0
        ) {
            return null;
        }
        return "image/webp";
    }
    if (bytes[0] === 0xff && bytes[1] === 0xd8) {
        return "image/jpeg";
    }
    return null;
}

export function validNetworkOrigin(origin: string): boolean {
    let parsed: URL;
    try {
        parsed = new URL(origin);
    } catch {
        return false;
    }
    if (
        parsed.username ||
        parsed.password ||
        parsed.search ||
        parsed.hash ||
        (parsed.pathname !== "" && parsed.pathname !== "/")
    )
        return false;
    if (parsed.protocol === "wss:") return Boolean(parsed.hostname);
    if (parsed.protocol === "ws:") {
        return (
            parsed.hostname === "127.0.0.1" ||
            parsed.hostname === "localhost" ||
            parsed.hostname === "[::1]" ||
            parsed.hostname === "::1"
        );
    }
    return false;
}

export function assetMimeType(path: string): string {
    const lower = path.toLowerCase();
    if (lower.endsWith(".html") || lower.endsWith(".htm"))
        return "text/html; charset=utf-8";
    if (lower.endsWith(".js") || lower.endsWith(".mjs"))
        return "text/javascript; charset=utf-8";
    if (lower.endsWith(".css")) return "text/css; charset=utf-8";
    if (lower.endsWith(".json")) return "application/json; charset=utf-8";
    if (lower.endsWith(".svg")) return "image/svg+xml";
    if (lower.endsWith(".png")) return "image/png";
    if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
    if (lower.endsWith(".webp")) return "image/webp";
    if (lower.endsWith(".gif")) return "image/gif";
    if (lower.endsWith(".ico")) return "image/x-icon";
    if (lower.endsWith(".woff2")) return "font/woff2";
    if (lower.endsWith(".woff")) return "font/woff";
    if (lower.endsWith(".ttf")) return "font/ttf";
    if (lower.endsWith(".otf")) return "font/otf";
    return "application/octet-stream";
}

function resolveUiRelativePath(
    baseFile: string,
    rawRef: string,
): string | null {
    const trimmed = rawRef.trim();
    if (
        !trimmed ||
        trimmed.startsWith("#") ||
        trimmed.startsWith("//") ||
        /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(trimmed)
    )
        return null;
    const clean = trimmed.split(/[?#]/, 1)[0];
    if (!clean || clean.startsWith("/")) return null;
    const baseDir = baseFile.includes("/")
        ? baseFile.slice(0, baseFile.lastIndexOf("/") + 1)
        : "";
    const parts = (baseDir + clean).split("/");
    const stack: string[] = [];
    for (const part of parts) {
        if (!part || part === ".") continue;
        if (part === "..") {
            if (!stack.length) return null;
            stack.pop();
        } else {
            stack.push(part);
        }
    }
    const resolved = stack.join("/");
    return safePackagePath(resolved) ? resolved : null;
}

function inlineCssUrls(
    cssFileRelativeToUi: string,
    cssText: string,
    uiAssets: Record<string, PackagedAsset>,
): string {
    return cssText.replace(
        /url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"'\s]+))\s*\)/gi,
        (match, doubleQuoted, singleQuoted, bare) => {
            const raw = doubleQuoted ?? singleQuoted ?? bare ?? "";
            const resolved = resolveUiRelativePath(cssFileRelativeToUi, raw);
            if (!resolved) return match;
            const asset = uiAssets[resolved];
            if (!asset) return match;
            return `url("data:${asset.type};base64,${asset.base64}")`;
        },
    );
}

function sameStringSet(a: readonly string[], b: readonly string[]): boolean {
    const setA = new Set(a);
    const setB = new Set(b);
    if (setA.size !== setB.size) return false;
    for (const item of setA) if (!setB.has(item)) return false;
    return true;
}

function toUint8Array(value: unknown): Uint8Array | null {
    if (value instanceof Uint8Array) return value;
    if (value instanceof ArrayBuffer) return new Uint8Array(value);
    if (ArrayBuffer.isView(value))
        return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
    return null;
}

export async function verifyPackage(
    pkg: StoredPackage,
    options: {
        builtin?: boolean;
        expectedId?: string;
        expectedDigest?: string;
        expectedPermissions?: readonly string[];
        expectedOrigins?: readonly string[];
        distributor?: string;
    } = {},
): Promise<AppEntry> {
    const builtin = options.builtin === true;
    const manifestBytes = toUint8Array(pkg.manifest);
    if (!manifestBytes || manifestBytes.byteLength === 0)
        throw new HostError("package", "应用清单缺失");
    if (manifestBytes.byteLength > MAX_MANIFEST_BYTES)
        throw new HostError("size", "应用清单超过上限");
    const sha = await digest(manifestBytes as Uint8Array<ArrayBuffer>);
    if (options.expectedDigest && sha !== options.expectedDigest)
        throw new HostError("integrity", "客户端包摘要不符");

    let parsed: unknown;
    try {
        parsed = JSON.parse(new TextDecoder().decode(manifestBytes));
    } catch {
        throw new HostError("manifest", "应用清单 JSON 格式无效");
    }
    const manifest = object(parsed);
    const id = manifest.id;
    const name = manifest.name;
    const version = manifest.version;
    const description = manifest.description;
    if (
        typeof id !== "string" ||
        !validAppId(id) ||
        (options.expectedId && id !== options.expectedId) ||
        manifest.schemaVersion !== 1 ||
        manifest.minimumHostVersion !== 1 ||
        manifest.stateVersion !== 1 ||
        typeof name !== "string" ||
        !name ||
        [...name].length > 64 ||
        typeof version !== "string" ||
        (!builtin && !/^[0-9]+\.[0-9]+\.[0-9]+$/.test(version)) ||
        (description !== undefined &&
            (typeof description !== "string" ||
                [...description].length > 120)) ||
        !Array.isArray(manifest.networkOrigins) ||
        !manifest.networkOrigins.every((value) => typeof value === "string") ||
        !Array.isArray(manifest.permissions) ||
        !manifest.permissions.every((value) => typeof value === "string")
    ) {
        throw new HostError("manifest", "应用清单无效或不受支持");
    }

    const permissions = manifest.permissions as string[];
    const networkOrigins = manifest.networkOrigins as string[];
    const reserved = new Set(["host.preferences", "host.apps"]);
    for (const permission of permissions) {
        if (
            permission.length > 160 ||
            (permission.startsWith("host.") &&
                (!builtin || !reserved.has(permission))) ||
            !(
                permission === "storage" ||
                reserved.has(permission) ||
                permission === "network" ||
                permission === "gateway" ||
                permission === "user.identity" ||
                permission.startsWith("apps.call:")
            )
        ) {
            throw new HostError("permission", "应用申请了不受支持的权限");
        }
    }
    if (networkOrigins.length > 16)
        throw new HostError("network", "应用声明的网络来源过多");
    for (const origin of networkOrigins) {
        if (!validNetworkOrigin(origin))
            throw new HostError(
                "network",
                "仅允许精确的 wss 来源或回环 ws 地址",
            );
    }
    if (
        options.expectedPermissions &&
        !sameStringSet(permissions, options.expectedPermissions)
    ) {
        throw new HostError("package", "客户端包与确认权限不符，请刷新后重试");
    }
    if (
        options.expectedOrigins &&
        !sameStringSet(networkOrigins, options.expectedOrigins)
    ) {
        throw new HostError(
            "package",
            "客户端包与确认网络来源不符，请刷新后重试",
        );
    }

    const actions = object(manifest.actions);
    const actionEntries = Object.entries(actions);
    if (actionEntries.length > 64)
        throw new HostError("action", "应用导出的动作过多");
    for (const [action, value] of actionEntries) {
        const definition = object(value);
        const validActionName = builtin
            ? /^[-a-zA-Z0-9.]{1,128}$/.test(action)
            : /^[a-z][a-zA-Z0-9.]{0,63}$/.test(action);
        if (
            !validActionName ||
            typeof definition.title !== "string" ||
            !definition.title ||
            definition.title.length > 128
        ) {
            throw new HostError("action", "应用动作名称或标题无效");
        }
        checkSchema(definition.input);
        checkSchema(definition.output);
    }

    const declaredFiles = object(manifest.files);
    const declaredPaths = Object.keys(declaredFiles);
    if (
        declaredPaths.length > MAX_PACKAGE_FILES ||
        !Object.hasOwn(declaredFiles, "ui/index.html") ||
        !Object.hasOwn(declaredFiles, "runtime.js") ||
        Object.hasOwn(declaredFiles, "manifest.json")
    ) {
        throw new HostError("manifest", "应用清单文件声明无效");
    }
    for (const path of declaredPaths) {
        const expectedHash = declaredFiles[path];
        if (
            !safePackagePath(path) ||
            typeof expectedHash !== "string" ||
            !validDigest(expectedHash)
        ) {
            throw new HostError("path", "应用文件路径或摘要声明无效：" + path);
        }
    }

    const actualFiles = isRecord(pkg.files) ? pkg.files : null;
    if (!actualFiles) throw new HostError("package", "应用文件内容无效");
    const actualPaths = Object.keys(actualFiles);
    if (
        actualPaths.length !== declaredPaths.length ||
        !actualPaths.every((path) => Object.hasOwn(declaredFiles, path))
    ) {
        throw new HostError("integrity", "应用文件列表与清单不一致");
    }

    let totalSize = manifestBytes.byteLength;
    const verifiedBytes = new Map<string, Uint8Array>();
    for (const path of declaredPaths) {
        const bytes = toUint8Array(actualFiles[path]);
        if (!bytes)
            throw new HostError("integrity", "应用文件字节无效：" + path);
        if (bytes.byteLength > MAX_FILE_BYTES)
            throw new HostError("size", "应用单文件超过上限：" + path);
        totalSize += bytes.byteLength;
        if (totalSize > MAX_PACKAGE_BYTES)
            throw new HostError("size", "应用包总大小超过上限");
        const actualHash = await digest(bytes as Uint8Array<ArrayBuffer>);
        if (actualHash !== declaredFiles[path])
            throw new HostError("integrity", "应用文件摘要不一致：" + path);
        verifiedBytes.set(path, bytes);
    }

    const decoder = new TextDecoder();
    const html = decoder.decode(verifiedBytes.get("ui/index.html")!);
    const runtime = decoder.decode(verifiedBytes.get("runtime.js")!);

    let category: StoreCategory | undefined;
    let introduction: string | undefined;
    let releaseNotes: string | undefined;
    let icon: string | undefined;
    let screenshots: string[] | undefined;
    let storeFiles: Record<string, StoreAssetFile> | undefined;
    if (manifest.store !== undefined) {
        if (!isRecord(manifest.store)) {
            throw new HostError("manifest", "应用商店资料字段必须是对象");
        }
        for (const key of Object.keys(manifest.store)) {
            if (!STORE_ALLOWED_KEYS.has(key)) {
                throw new HostError(
                    "manifest",
                    "应用商店资料包含不支持的字段：" + key,
                );
            }
        }
        const rawCategory = manifest.store.category;
        if (rawCategory !== undefined && rawCategory !== "") {
            if (!isStoreCategory(rawCategory)) {
                throw new HostError("manifest", "应用分类不在允许范围内");
            }
            category = rawCategory;
        }
        const rawIntro = manifest.store.introduction;
        if (rawIntro !== undefined && rawIntro !== "") {
            if (
                typeof rawIntro !== "string" ||
                [...rawIntro].length > 2000 ||
                ILLEGAL_MULTILINE_CTRL_RE.test(rawIntro)
            ) {
                throw new HostError("manifest", "应用详细介绍格式无效");
            }
            introduction = rawIntro;
        }
        const rawNotes = manifest.store.releaseNotes;
        if (rawNotes !== undefined && rawNotes !== "") {
            if (
                typeof rawNotes !== "string" ||
                [...rawNotes].length > 500 ||
                ILLEGAL_MULTILINE_CTRL_RE.test(rawNotes)
            ) {
                throw new HostError("manifest", "版本更新说明格式无效");
            }
            releaseNotes = rawNotes;
        }
        const rawIcon = manifest.store.icon;
        if (rawIcon !== undefined && rawIcon !== "") {
            if (typeof rawIcon !== "string" || !safeStoreAssetPath(rawIcon)) {
                throw new HostError("manifest", "应用图标路径无效");
            }
            const bytes = verifiedBytes.get(rawIcon);
            if (!bytes || bytes.byteLength > MAX_STORE_ICON_BYTES) {
                throw new HostError(
                    "manifest",
                    "应用图标文件缺失或超过大小上限",
                );
            }
            const mime = detectSafeRasterMime(bytes);
            if (mime !== "image/png" && mime !== "image/webp") {
                throw new HostError(
                    "manifest",
                    "应用图标仅支持 PNG 或 WebP 格式",
                );
            }
            icon = rawIcon;
            storeFiles ??= {};
            storeFiles[rawIcon] = { type: mime, bytes };
        }
        const rawScreenshots = manifest.store.screenshots;
        if (rawScreenshots !== undefined) {
            if (!Array.isArray(rawScreenshots) || rawScreenshots.length > 5) {
                throw new HostError("manifest", "应用展示图列表无效");
            }
            const seen = new Set<string>();
            const list: string[] = [];
            for (const item of rawScreenshots) {
                if (
                    typeof item !== "string" ||
                    !safeStoreAssetPath(item) ||
                    seen.has(item)
                ) {
                    throw new HostError("manifest", "应用展示图路径无效或重复");
                }
                seen.add(item);
                const bytes = verifiedBytes.get(item);
                if (!bytes || bytes.byteLength > MAX_STORE_SCREENSHOT_BYTES) {
                    throw new HostError(
                        "manifest",
                        "应用展示图缺失或超过大小上限",
                    );
                }
                const mime = detectSafeRasterMime(bytes);
                if (!mime) {
                    throw new HostError(
                        "manifest",
                        "应用展示图仅支持 PNG、WebP 或 JPEG 格式",
                    );
                }
                list.push(item);
                storeFiles ??= {};
                storeFiles[item] = { type: mime, bytes };
            }
            if (list.length > 0) screenshots = list;
        }
    }

    let assets: Record<string, PackagedAsset> | undefined;
    let styles = "";
    if (!builtin) {
        assets = {};
        for (const [path, bytes] of verifiedBytes.entries()) {
            if (!path.startsWith("ui/") || path === "ui/index.html") continue;
            const rel = path.slice("ui/".length);
            assets[rel] = {
                type: assetMimeType(rel),
                base64: toBase64(bytes),
            };
        }
        styles = [...verifiedBytes.entries()]
            .filter(([file]) => file.startsWith("ui/") && file.endsWith(".css"))
            .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
            .map(([file, bytes]) =>
                inlineCssUrls(
                    file.slice("ui/".length),
                    decoder.decode(bytes),
                    assets!,
                ),
            )
            .join("\n");
    } else {
        styles = [...verifiedBytes.entries()]
            .filter(([file]) => file.startsWith("ui/") && file.endsWith(".css"))
            .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
            .map(([, bytes]) => decoder.decode(bytes))
            .join("\n");
    }

    const distributor = builtin ? undefined : options.distributor;
    if (!builtin && (!distributor || typeof distributor !== "string"))
        throw new HostError("package", "目录应用缺少分发来源");
    const stateKey = builtin ? id : await catalogStateKey(distributor!, id);

    return {
        id,
        name,
        version,
        build: sha.slice(0, 12),
        digest: sha,
        size: totalSize,
        description: description as string | undefined,
        ...(category ? { category } : {}),
        ...(introduction ? { introduction } : {}),
        ...(releaseNotes ? { releaseNotes } : {}),
        ...(icon ? { icon } : {}),
        ...(screenshots ? { screenshots } : {}),
        networkOrigins,
        permissions,
        defaults: object(manifest.sessionDefaults),
        actions: actions as AppSummary["actions"],
        html,
        styles,
        runtime,
        source: builtin ? "builtin" : "catalog",
        distributor,
        stateKey,
        assets,
        ...(storeFiles ? { storeFiles } : {}),
    };
}

export async function asset(path: string) {
    const response = await fetch(path, { redirect: "error" });
    if (!response.ok) throw new HostError("asset", "无法加载 " + path);
    return response;
}

export async function loadCatalog() {
    const ids: unknown = await (await asset("/builtins/catalog.json")).json();
    if (
        !Array.isArray(ids) ||
        !ids.includes("agent") ||
        ids.length > 3 ||
        new Set(ids).size !== ids.length
    )
        throw new HostError("asset", "内置应用目录无效");
    const entries = await Promise.all(
        ids.map(async (id: unknown) => {
            if (
                typeof id !== "string" ||
                !["agent", "settings", "app-center"].includes(id)
            )
                throw new HostError("asset", "只能加载可信的内置应用");
            const root = "/builtins/" + id + ".skapp/";
            const raw = new Uint8Array(
                await (await asset(root + "manifest.json")).arrayBuffer(),
            );
            const manifest = object(JSON.parse(new TextDecoder().decode(raw)));
            const declared = object(manifest.files);
            const paths = Object.keys(declared);
            if (paths.some((path) => !safePackagePath(path)))
                throw new HostError("asset", "内置应用文件路径无效：" + id);
            const files: Record<string, Uint8Array> = {};
            await Promise.all(
                paths.map(async (path) => {
                    files[path] = new Uint8Array(
                        await (await asset(root + path)).arrayBuffer(),
                    );
                }),
            );
            return verifyPackage(
                { manifest: raw, files },
                { builtin: true, expectedId: id },
            );
        }),
    );
    return new Map(entries.map((entry) => [entry.id, entry]));
}

export async function loadInstalledCatalog(
    store: DocumentStore,
    builtins: Map<string, AppEntry>,
): Promise<{
    entries: Map<string, AppEntry>;
    installed: Record<string, InstalledAppRecord>;
}> {
    const entries = new Map(builtins);
    const installed: Record<string, InstalledAppRecord> = {};
    const raw = await store.read<unknown>(INSTALLED_APPS_KEY);
    if (!isRecord(raw)) return { entries, installed };
    let dirty = false;
    const staleDigests: string[] = [];
    for (const [id, value] of Object.entries(raw).sort(([a], [b]) =>
        a < b ? -1 : a > b ? 1 : 0,
    )) {
        try {
            const record = object(value);
            const pkgDigest = record.digest;
            const distributor = record.distributor;
            const permissions = record.permissions;
            const networkOrigins = record.networkOrigins;
            if (
                !validAppId(id) ||
                entries.has(id) ||
                record.source !== "catalog" ||
                typeof pkgDigest !== "string" ||
                !validDigest(pkgDigest) ||
                typeof distributor !== "string" ||
                !distributor ||
                !Array.isArray(permissions) ||
                !permissions.every((item) => typeof item === "string") ||
                !Array.isArray(networkOrigins) ||
                !networkOrigins.every((item) => typeof item === "string")
            ) {
                throw new HostError("package", "安装记录无效");
            }
            const stored = await store.read<StoredPackage>(
                PACKAGE_KEY_PREFIX + pkgDigest,
            );
            if (!stored) throw new HostError("package", "已安装的应用包缺失");
            const entry = await verifyPackage(stored, {
                builtin: false,
                expectedId: id,
                expectedDigest: pkgDigest,
                expectedPermissions: permissions as string[],
                expectedOrigins: networkOrigins as string[],
                distributor,
            });
            entries.set(id, entry);
            installed[id] = {
                digest: pkgDigest,
                permissions: entry.permissions,
                networkOrigins: entry.networkOrigins,
                source: "catalog",
                distributor,
            };
        } catch (error) {
            dirty = true;
            if (isRecord(value) && typeof value.digest === "string")
                staleDigests.push(value.digest);
            console.warn(
                "[web-host] 已移除损坏的安装记录",
                id,
                error instanceof Error ? error.message : String(error),
            );
        }
    }
    if (dirty) {
        const retained = new Set(
            Object.values(installed).map((item) => item.digest),
        );
        const deletes = staleDigests
            .filter((d) => validDigest(d) && !retained.has(d))
            .map((d) => PACKAGE_KEY_PREFIX + d);
        if (store.batch) {
            await store.batch([[INSTALLED_APPS_KEY, installed]], deletes);
        } else {
            await store.write(INSTALLED_APPS_KEY, installed);
            for (const key of deletes) await store.remove?.(key);
        }
    }
    return { entries, installed };
}
