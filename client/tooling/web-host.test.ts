import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { describe, expect, it } from "vitest";
import { DEFAULT_GLASS_INTENSITY, DOCK_LIMITS } from "@skynet/contracts";
import { encodePacket } from "@skynet/app-sdk/platform";
import { fromBase64, readFrame, toBase64 } from "@skynet/app-sdk/protocol";
import {
    appPresentation,
    blocksAppSurfaces,
    catalogPresentation,
    overlayClipPath,
} from "../apps/host/web/app-presentation";
import { toolbarItems } from "../apps/host/web/surface-toolbar";
import {
    INSTALLED_APPS_KEY,
    loadInstalledCatalog,
    PACKAGE_KEY_PREFIX,
    verifyPackage,
    type AppEntry,
    type StoredPackage,
} from "../packages/web-host/src/app-catalog";
import type { AuthClient } from "../packages/web-host/src/gateway-session";
import { HostCore } from "../packages/web-host/src/host-core";
import type { DocumentStore } from "../packages/web-host/src/indexed-db-store";
import { invokeRuntime } from "../packages/web-host/src/runtime-worker";
import {
    initialWorkspace,
    WorkspaceEngine,
} from "../packages/web-host/src/workspace";
import type { Transition } from "../packages/web-host/src/worker-runtime";

describe("browser runtime and presentation", () => {
    it("accepts synchronous load and commands and rejects thenables", () => {
        const app = {
            initialState: () => 0,
            reduce: () => ({ state: 1, result: "ok" }),
        };
        expect(
            JSON.parse(invokeRuntime(app, { type: "load", state: null })),
        ).toEqual({ state: 0, result: null });
        expect(
            JSON.parse(
                invokeRuntime(app, { type: "command", state: 0, name: "test" }),
            ),
        ).toEqual({ state: 1, result: "ok" });
        expect(() =>
            invokeRuntime(
                { ...app, start: async () => ({ state: 2 }) },
                { type: "start", state: 1 },
            ),
        ).toThrow("synchronous");
    });

    it("blocks package policies and escapes snapshot data before bootstrapping", () => {
        const source =
            '<head><meta http-equiv="Content-Security-Policy" content="default-src *"><script src="./app.js"></script></head>';
        const html = appPresentation(
            source,
            "current",
            {
                appId: "agent",
                state: "</script><script>",
                revision: 1,
                generation: 1,
                apps: [],
                error: null,
                preferences: {
                    appearance: "dark",
                    wallpaper: "coast",
                    reduceMotion: false,
                },
            },
            "http://127.0.0.1:18788",
        );
        expect(html).not.toContain("default-src *");
        expect(html).toContain("connect-src 'none'");
        expect(html).toContain("\\u003c/script>");
        expect(html.indexOf("/app-bootstrap.js")).toBeLessThan(
            html.indexOf("./app.js"),
        );

        const hostileCatalog = catalogPresentation(
            '<!doctype html><!-- <head> --><title><head></title><html><body><img alt="icon.png" src="icon.png"><script src="./app.js"></script><script>alert(1)</script></body></html>',
            "cat-1",
            {
                appId: "memo",
                state: {},
                revision: 1,
                generation: 1,
                apps: [],
                error: null,
                preferences: {
                    appearance: "light",
                    wallpaper: "coast",
                    reduceMotion: false,
                },
            },
            "http://127.0.0.1:18788",
            "body{color:red}</STYLE><script>alert(1)</script>",
            {
                "app.js": {
                    type: "text/javascript",
                    base64: Buffer.from("console.log(1)").toString("base64"),
                },
                "icon.png": {
                    type: "image/png",
                    base64: Buffer.from("png").toString("base64"),
                },
            },
        );
        expect(hostileCatalog.presentationId).toBe("cat-1");
        expect(hostileCatalog.scripts).toEqual([
            Buffer.from("console.log(1)").toString("base64"),
        ]);
        expect(hostileCatalog.html).not.toContain("<script");
        expect(hostileCatalog.html).toContain(
            'alt="icon.png" src="data:image/png;base64,',
        );
        expect(toolbarItems("agent", [{ id: "new", label: "新建" }])).toEqual([
            { id: "new", label: "新建" },
        ]);
        expect(
            toolbarItems("agent", [
                {
                    id: "sidebar",
                    label: "会话列表",
                    icon: "sidebar",
                    placement: "start",
                    selected: true,
                },
                {
                    id: "refresh",
                    label: "刷新",
                    icon: "refresh",
                    placement: "end",
                    spinning: true,
                    badge: 2,
                },
            ]),
        ).toEqual([
            {
                id: "sidebar",
                label: "会话列表",
                icon: "sidebar",
                placement: "start",
                selected: true,
            },
            {
                id: "refresh",
                label: "刷新",
                icon: "refresh",
                placement: "end",
                spinning: true,
                badge: 2,
            },
        ]);
        expect(() =>
            toolbarItems("agent", [
                { id: "bad", label: "坏图标", icon: "hack" },
            ]),
        ).toThrow();
        expect(() =>
            toolbarItems("agent", [
                { id: "bad", label: "坏位置", placement: "middle" },
            ]),
        ).toThrow();
        expect(() =>
            toolbarItems("agent", [
                { id: "new", label: "新建", privileged: true },
            ]),
        ).toThrow();
        const styledHtml = appPresentation(
            source,
            "current",
            {
                appId: "agent",
                state: null,
                revision: 1,
                generation: 1,
                apps: [],
                error: null,
                preferences: {
                    appearance: "light",
                    wallpaper: "coast",
                    reduceMotion: false,
                },
            },
            "http://127.0.0.1:18788",
            "body { color: inherit; }",
        );
        expect(styledHtml).toContain('<style id="skynet-app-styles">');
        expect(styledHtml).toContain("body { color: inherit; }");
    });

    it("extracts only verified package JS assets and strips untrusted scripts, base, and CSP metas for isolated catalog frames", () => {
        const source =
            '<!doctype html><html><head><meta http-equiv="Content-Security-Policy" content="default-src *"><base href="https://evil.test/"><link rel="stylesheet" crossorigin href="./assets/style.css"><script defer crossorigin src="./assets/index.js"></script><script>alert(1)</script><script src="https://evil.test/x.js"></script></head><body><img src="./assets/logo.png"></body></html>';
        const jsBase64 = Buffer.from("console.log('ok');").toString("base64");
        const pngBase64 = Buffer.from([137, 80, 78, 71]).toString("base64");
        const payload = catalogPresentation(
            source,
            "cat-1",
            {
                appId: "echo",
                state: { count: 0 },
                revision: 1,
                generation: 1,
                apps: [],
                error: null,
                preferences: {
                    appearance: "light",
                    wallpaper: "coast",
                    reduceMotion: false,
                },
            },
            "http://skynet-18788.localhost:18788",
            "body { background: transparent; }",
            {
                "assets/index.js": {
                    type: "text/javascript; charset=utf-8",
                    base64: jsBase64,
                },
                "assets/style.css": {
                    type: "text/css; charset=utf-8",
                    base64: Buffer.from("body{}").toString("base64"),
                },
                "assets/logo.png": {
                    type: "image/png",
                    base64: pngBase64,
                },
            },
        );
        expect(payload.scripts).toEqual([jsBase64]);
        expect(payload.styles).toBe("body { background: transparent; }");
        expect(payload.html).not.toContain("Content-Security-Policy");
        expect(payload.html).not.toContain("<base href=");
        expect(payload.html).not.toContain("assets/style.css");
        // All inline, external, and extracted script tags are stripped from HTML payload.
        expect(payload.html).not.toContain("<script");
        expect(payload.html).not.toContain("alert(1)");
        expect(payload.html).not.toContain("evil.test/x.js");
        expect(payload.html).toContain(
            `src="data:image/png;base64,${pngBase64}"`,
        );
    });

    it("handles window, area, and none overlays across top-layer and clipped panes", () => {
        const pane = { x: 300, y: 70, width: 400, height: 500 };
        const base = {
            x: 350,
            y: 100,
            width: 90,
            height: 80,
            radius: 5,
        };
        const topLayerNone = {
            ...base,
            input: "none" as const,
            topLayer: true,
        };
        const nonTopLayerNone = {
            ...base,
            input: "none" as const,
            topLayer: false,
        };
        const areaToast = { ...base, input: "area" as const, topLayer: false };
        const windowMenu = {
            ...base,
            input: "window" as const,
            topLayer: false,
        };

        // Top-layer none does not punch a hole or block the iframe underneath.
        expect(overlayClipPath(pane, [topLayerNone])).toBe("");
        expect(
            blocksAppSurfaces({ modal: false, overlays: [topLayerNone] }),
        ).toBe(false);

        // Non-top-layer none still punches a hole so the hint stays visible without blocking the rest of the pane.
        expect(overlayClipPath(pane, [nonTopLayerNone])).toContain(
            "M55 30 H135",
        );
        expect(
            blocksAppSurfaces({ modal: false, overlays: [nonTopLayerNone] }),
        ).toBe(false);

        // Area overlays do not block the whole surface, while window or modal overlays block all app surfaces (stricter wins on overlap).
        expect(blocksAppSurfaces({ modal: false, overlays: [areaToast] })).toBe(
            false,
        );
        expect(
            blocksAppSurfaces({
                modal: false,
                overlays: [topLayerNone, areaToast],
            }),
        ).toBe(false);
        expect(
            blocksAppSurfaces({
                modal: false,
                overlays: [topLayerNone, windowMenu],
            }),
        ).toBe(true);
        expect(
            blocksAppSurfaces({
                modal: true,
                overlays: [topLayerNone],
            }),
        ).toBe(true);
        expect(overlayClipPath(pane, [{ ...nonTopLayerNone, x: 1000 }])).toBe(
            "",
        );
    });
});

it("instantiates the browser workspace ABI and exercises UTF-8 IDs", async () => {
    const wasm = process.env.SKYNET_WORKSPACE_WASM;
    if (!wasm)
        throw Error("请用 make client-check，或设置 SKYNET_WORKSPACE_WASM");
    const module = await WebAssembly.compile(await readFile(wasm));
    expect(WebAssembly.Module.imports(module)).toEqual([
        {
            module: "env",
            name: "emscripten_notify_memory_growth",
            kind: "function",
        },
    ]);
    const engine = new WorkspaceEngine(module);
    const builtinsAndNotes = new Set([
        "agent",
        "settings",
        "app-center",
        "notes",
    ]);
    const freshDefaults = initialWorkspace(builtinsAndNotes);
    expect(freshDefaults.layouts.wide).toEqual({
        dock: ["agent", "settings", "app-center"],
        desktop: ["notes"],
    });
    expect(freshDefaults.layouts.narrow).toEqual({
        dock: ["agent", "settings", "app-center"],
        desktop: ["notes"],
    });
    const preservedExisting = initialWorkspace(builtinsAndNotes, {
        layouts: {
            wide: { dock: ["agent"], desktop: ["app-center", "settings"] },
            narrow: { dock: [], desktop: ["agent", "settings", "app-center"] },
        },
    });
    expect(preservedExisting.layouts.wide).toEqual({
        dock: ["agent"],
        desktop: ["app-center", "settings", "notes"],
    });
    expect(preservedExisting.layouts.narrow).toEqual({
        dock: [],
        desktop: ["agent", "settings", "app-center", "notes"],
    });

    const apps = new Set(["agent", "设置"]);
    const desktop = initialWorkspace(apps);
    const open = engine.apply(desktop, "open", { appId: "设置" }, apps);
    expect(open.panes).toEqual(["设置"]);
    expect(engine.apply(open, "home", {}, apps).mode).toBe("desktop");
    expect(() =>
        engine.apply(desktop, "open", { appId: "未知" }, apps),
    ).toThrow();

    // 两档布局独立维护与容量上限由核心常量驱动，并与契约常量保持一致
    expect(engine.dockLimit("wide")).toBe(DOCK_LIMITS.wide);
    expect(engine.dockLimit("narrow")).toBe(DOCK_LIMITS.narrow);
    const totalApps = Math.max(DOCK_LIMITS.wide, DOCK_LIMITS.narrow) + 1;
    const orderedIds = Array.from({ length: totalApps }, (_, i) => `a${i + 1}`);
    const many = new Set(orderedIds);
    const initialWideCount = Math.min(
        DOCK_LIMITS.wide - 2,
        DOCK_LIMITS.narrow + 2,
    );
    const derived = initialWorkspace(many, {
        layouts: {
            wide: {
                dock: orderedIds.slice(0, initialWideCount),
                desktop: orderedIds.slice(initialWideCount),
            },
        },
    });
    expect(derived.layouts.wide.dock).toEqual(
        orderedIds.slice(0, initialWideCount),
    );
    expect(derived.layouts.narrow.dock).toEqual(
        orderedIds.slice(0, DOCK_LIMITS.narrow),
    );
    expect(derived.layouts.narrow.desktop).toEqual(
        orderedIds.slice(DOCK_LIMITS.narrow),
    );

    const firstNarrowOverflow = orderedIds[DOCK_LIMITS.narrow];
    expect(() =>
        engine.apply(
            derived,
            "dock",
            { appId: firstNarrowOverflow, tier: "narrow" },
            many,
        ),
    ).toThrow("Dock is full");
    const lastNarrowDocked = orderedIds[DOCK_LIMITS.narrow - 1];
    const reorderedNarrow = engine.apply(
        derived,
        "dock",
        { appId: lastNarrowDocked, beforeAppId: orderedIds[0], tier: "narrow" },
        many,
    );
    expect(reorderedNarrow.layouts.narrow.dock).toEqual([
        lastNarrowDocked,
        ...orderedIds.slice(0, DOCK_LIMITS.narrow - 1),
    ]);
    expect(reorderedNarrow.layouts.wide.dock).toEqual(
        derived.layouts.wide.dock,
    );

    let fullWide = reorderedNarrow;
    for (let i = initialWideCount; i < DOCK_LIMITS.wide; i += 1) {
        fullWide = engine.apply(
            fullWide,
            "dock",
            { appId: orderedIds[i], tier: "wide" },
            many,
        );
    }
    expect(fullWide.layouts.wide.dock).toHaveLength(DOCK_LIMITS.wide);
    const firstWideOverflow = orderedIds[DOCK_LIMITS.wide];
    expect(() =>
        engine.apply(
            fullWide,
            "dock",
            { appId: firstWideOverflow, tier: "wide" },
            many,
        ),
    ).toThrow("Dock is full");
    expect(() =>
        engine.apply(
            fullWide,
            "dock",
            { appId: firstWideOverflow, tier: "tablet" },
            many,
        ),
    ).toThrow("Invalid layout tier");
    expect(() =>
        engine.apply(fullWide, "dock", { appId: firstWideOverflow }, many),
    ).toThrow("Invalid layout tier");
    expect(() =>
        engine.apply(fullWide, "undock", { appId: orderedIds[0] }, many),
    ).toThrow("Invalid layout tier");
});

const sha256 = (bytes: Uint8Array) =>
    createHash("sha256").update(bytes).digest("hex");

function makeCatalogBundle({
    id = "echo",
    name = "Echo",
    version = "1.0.0",
    permissions = ["storage", "gateway"],
    networkOrigins = [] as string[],
    runtimeCode = "globalThis.SkynetApp = { initialState: () => ({ count: 0 }), reduce: (s, c) => ({ state: { count: s.count + 1 }, result: s.count + 1 }) };",
    extraFiles = {} as Record<string, Uint8Array>,
    tamperFile,
    overrideManifest,
}: {
    id?: string;
    name?: string;
    version?: string;
    permissions?: string[];
    networkOrigins?: string[];
    runtimeCode?: string;
    extraFiles?: Record<string, Uint8Array>;
    tamperFile?: string;
    overrideManifest?: Record<string, unknown>;
} = {}) {
    const encoder = new TextEncoder();
    const files: Record<string, Uint8Array> = {
        "ui/index.html": encoder.encode(
            `<!doctype html><html><head><title>${name}</title><link rel="stylesheet" href="./assets/style.css"></head><body><script defer src="./assets/index.js"></script></body></html>`,
        ),
        "ui/assets/index.js": encoder.encode("console.log('ui');"),
        "ui/assets/style.css": encoder.encode(
            "body { background-image: url(./icon.png); }",
        ),
        "ui/assets/icon.png": new Uint8Array([137, 80, 78, 71]),
        "runtime.js": encoder.encode(runtimeCode),
        ...extraFiles,
    };
    const fileDigests: Record<string, string> = {};
    for (const [path, bytes] of Object.entries(files)) {
        fileDigests[path] = sha256(bytes);
    }
    if (tamperFile && Object.hasOwn(fileDigests, tamperFile)) {
        fileDigests[tamperFile] = "0".repeat(64);
    }
    const manifestObj = {
        schemaVersion: 1,
        minimumHostVersion: 1,
        stateVersion: 1,
        id,
        name,
        version,
        permissions,
        networkOrigins,
        actions: {},
        files: fileDigests,
        ...overrideManifest,
    };
    const manifestBytes = encoder.encode(JSON.stringify(manifestObj));
    const digest = sha256(manifestBytes);
    const allFiles: Record<string, Uint8Array> = {
        "manifest.json": manifestBytes,
        ...files,
    };
    return {
        id,
        digest,
        permissions,
        networkOrigins,
        manifestBytes,
        files,
        allFiles,
    };
}

describe("Web host dynamic catalog .skapp installation", () => {
    function createMemoryStore(records = new Map<string, unknown>()) {
        let failNextBatch = false;
        const store: DocumentStore = {
            async read<T>(key: string) {
                return structuredClone(records.get(key)) as T | undefined;
            },
            async write(key, value) {
                records.set(key, structuredClone(value));
            },
            async remove(key) {
                records.delete(key);
            },
            async batch(writes, deletes = []) {
                if (failNextBatch) {
                    failNextBatch = false;
                    throw Error("simulated IndexedDB abort");
                }
                const staged = new Map(records);
                for (const [key, value] of writes)
                    staged.set(key, structuredClone(value));
                for (const key of deletes) staged.delete(key);
                records.clear();
                for (const [key, value] of staged) records.set(key, value);
            },
            close() {},
        };
        return {
            store,
            records,
            failNextCommit() {
                failNextBatch = true;
            },
        };
    }

    async function setupHost({
        origin = "http://skynet-18788.localhost:18788",
        bundles = new Map<string, ReturnType<typeof makeCatalogBundle>>(),
        records = new Map<string, unknown>(),
        stallPath,
        installTimeouts,
        failProbeForVersion,
        onGatewayAppRequest,
    }: {
        origin?: string;
        bundles?: Map<string, ReturnType<typeof makeCatalogBundle>>;
        records?: Map<string, unknown>;
        stallPath?: string;
        installTimeouts?: { totalMs: number; idleMs: number };
        failProbeForVersion?: string;
        onGatewayAppRequest?: (app: string, id: number) => string | undefined;
    } = {}) {
        const wasmPath = process.env.SKYNET_WORKSPACE_WASM;
        if (!wasmPath) throw Error("SKYNET_WORKSPACE_WASM is required");
        const engine = new WorkspaceEngine(
            await WebAssembly.compile(await readFile(wasmPath)),
        );
        const { store, failNextCommit } = createMemoryStore(records);
        const builtins = new Map<string, AppEntry>([
            [
                "agent",
                {
                    id: "agent",
                    name: "Agent",
                    version: "1.10.0",
                    build: "builtin",
                    size: 0,
                    networkOrigins: [],
                    permissions: ["gateway", "user.identity"],
                    defaults: {},
                    actions: {},
                    html: "<head></head>",
                    runtime: "",
                    source: "builtin",
                },
            ],
            [
                "app-center",
                {
                    id: "app-center",
                    name: "应用中心",
                    version: "2.3.1",
                    build: "builtin",
                    size: 0,
                    networkOrigins: [],
                    permissions: ["host.apps", "user.identity"],
                    defaults: {},
                    actions: {},
                    html: "<head></head>",
                    runtime: "",
                    source: "builtin",
                },
            ],
        ]);
        const { entries, installed } = await loadInstalledCatalog(
            store,
            builtins,
        );

        const chunkCalls: Array<{ path: string; offset: number }> = [];
        const makeSocket = () => {
            const socket = {
                readyState: WebSocket.OPEN as number,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null as (() => void) | null,
                onmessage: null as
                    ((event: { data: ArrayBuffer }) => void) | null,
                onclose: null as ((event: { code: number }) => void) | null,
                onerror: null as (() => void) | null,
                send(bytes: Uint8Array) {
                    const frame = readFrame(toBase64(bytes));
                    const reply = (encoded: string) =>
                        queueMicrotask(() => {
                            const raw = fromBase64(encoded);
                            socket.onmessage?.({
                                data: raw.buffer.slice(
                                    raw.byteOffset,
                                    raw.byteOffset + raw.byteLength,
                                ) as ArrayBuffer,
                            });
                        });
                    if (frame.app === "user-management") {
                        reply(
                            encodePacket("UserManagementSelfRes", frame.id, {
                                ret: 1,
                                system_role: "user",
                            }),
                        );
                        return;
                    }
                    if (frame.app === "app-center") {
                        const decoded = decodeAppCenterReq(frame.payload);
                        if (decoded.path === stallPath) return;
                        chunkCalls.push({
                            path: decoded.path,
                            offset: decoded.offset,
                        });
                        const bundle = bundles.get(
                            `${decoded.app_id}:${decoded.digest}`,
                        );
                        const file = bundle?.allFiles[decoded.path];
                        if (!file) {
                            reply(
                                encodePacket(
                                    "AppCenterClientPackageFileRes",
                                    frame.id,
                                    {
                                        ret: 2,
                                        error: { message: "找不到文件" },
                                    },
                                ),
                            );
                            return;
                        }
                        const slice = file.subarray(
                            decoded.offset,
                            decoded.offset + decoded.max_bytes,
                        );
                        reply(
                            encodePacket(
                                "AppCenterClientPackageFileRes",
                                frame.id,
                                {
                                    ret: 1,
                                    size: file.byteLength,
                                    data: slice,
                                },
                            ),
                        );
                        return;
                    }
                    const custom = onGatewayAppRequest?.(frame.app, frame.id);
                    if (custom) reply(custom);
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            queueMicrotask(() => socket.onopen?.());
            return socket as unknown as WebSocket;
        };

        const auth: AuthClient = {
            status: async () => ({ status: "open" }),
            login: async (username) => ({
                ok: true,
                username,
                userId: "u-1",
                gatewayVersion: "1.6.4",
            }),
            register: async (username) => ({
                ok: true,
                username,
                userId: "u-1",
                gatewayVersion: "1.6.4",
            }),
            resume: async () => ({ ok: false, state: "none" }),
            logout: async () => {},
        };

        const host = new HostCore(
            origin,
            entries,
            store,
            engine,
            (appEntry) => ({
                async request(input): Promise<Transition> {
                    if (
                        failProbeForVersion &&
                        appEntry.version === failProbeForVersion
                    ) {
                        throw Error("broken runtime");
                    }
                    if (input.type === "load") {
                        return {
                            state: input.state ?? { count: 0 },
                            result: null,
                        };
                    }
                    if (input.type === "start") {
                        return { state: input.state };
                    }
                    if (
                        input.type === "command" &&
                        input.name === "increment"
                    ) {
                        const prev = (input.state as { count: number }) ?? {
                            count: 0,
                        };
                        const next = { count: prev.count + 1 };
                        return { state: next, result: next.count };
                    }
                    if (
                        input.type === "command" &&
                        input.name === "callGateway"
                    ) {
                        return {
                            state: input.state,
                            effects: [
                                {
                                    id: "gw-1",
                                    kind: "gateway.request",
                                    input: {
                                        data: toBase64(
                                            new Uint8Array([1, 2, 3, 4]),
                                        ),
                                    },
                                },
                            ],
                        };
                    }
                    return { state: input.state };
                },
                stop() {},
            }),
            makeSocket,
            () => {},
            { version: "0.15.0", build: "test" },
            auth,
            { installed, installTimeouts },
        );

        await host.command("login", {
            url: origin,
            username: "tester",
            password: "pw",
        });
        await host.command("open", { appId: "app-center" });
        return { host, store, records, chunkCalls, failNextCommit, builtins };
    }

    function decodeAppCenterReq(payload: Uint8Array) {
        // Minimal protobuf wire decoder for AppCenterClientPackageFileReq:
        // 1=app_id(str), 2=digest(str), 3=path(str), 4=offset(varint), 5=max_bytes(varint)
        const decoder = new TextDecoder();
        let i = 4; // skip 4-byte message hash
        const out = {
            app_id: "",
            digest: "",
            path: "",
            offset: 0,
            max_bytes: 0,
        };
        const readVarint = () => {
            let result = 0;
            let shift = 0;
            while (i < payload.length) {
                const byte = payload[i++];
                result += (byte & 0x7f) * 2 ** shift;
                if ((byte & 0x80) === 0) break;
                shift += 7;
            }
            return result;
        };
        while (i < payload.length) {
            const tag = readVarint();
            const field = tag >>> 3;
            const wire = tag & 7;
            if (wire === 2) {
                const len = readVarint();
                const text = decoder.decode(payload.subarray(i, i + len));
                i += len;
                if (field === 1) out.app_id = text;
                else if (field === 2) out.digest = text;
                else if (field === 3) out.path = text;
            } else if (wire === 0) {
                const val = readVarint();
                if (field === 4) out.offset = val;
                else if (field === 5) out.max_bytes = val;
            }
        }
        return out;
    }

    it("downloads multi-chunk large files, verifies SHA-256, commits atomically, updates, removes and restores state on reinstall", async () => {
        const v1 = makeCatalogBundle({
            id: "echo",
            version: "1.0.0",
            extraFiles: { "large.bin": new Uint8Array(525_001).fill(42) },
        });
        const v2 = makeCatalogBundle({
            id: "echo",
            version: "1.0.1",
            extraFiles: { "large.bin": new Uint8Array(200_000).fill(7) },
        });
        const bundles = new Map([
            [`echo:${v1.digest}`, v1],
            [`echo:${v2.digest}`, v2],
        ]);
        const { host, records, chunkCalls, store, builtins } = await setupHost({
            bundles,
        });

        expect(host.capabilities.installApplications).toBe(true);
        const installedV1 = (await host.appRequest(
            "app-center",
            "apps.install",
            {
                appId: "echo",
                digest: v1.digest,
                baseDigest: "",
                permissions: v1.permissions,
                networkOrigins: v1.networkOrigins,
            },
        )) as { id: string; version: string; source: string; digest: string };
        expect(installedV1.id).toBe("echo");
        expect(installedV1.version).toBe("1.0.0");
        expect(installedV1.source).toBe("catalog");
        // 525_001 bytes / 192 KiB => 3 chunks for large.bin
        expect(chunkCalls.filter((c) => c.path === "large.bin").length).toBe(3);

        // Open, increment state, and verify presentation contains catalog assets & inlined CSS URL.
        await host.command("open", { appId: "echo" });
        const inc1 = (await host.appRequest("echo", "command", {
            name: "increment",
        })) as { result: number };
        expect(inc1.result).toBe(1);
        const pres = host.presentation("echo");
        expect(pres.source).toBe("catalog");
        expect(pres.styles).toContain("data:image/png;base64,");
        expect(pres.assets?.["assets/index.js"]?.type).toContain("javascript");

        // Reload from persisted IndexedDB records and verify catalog app restores cleanly.
        const reloaded = await loadInstalledCatalog(store, builtins);
        expect(reloaded.entries.get("echo")?.version).toBe("1.0.0");
        expect(reloaded.installed.echo?.digest).toBe(v1.digest);

        // Upgrade to v1.0.1 while running -> generation bumps and state is preserved.
        const genBefore = pres.snapshot.generation;
        const installedV2 = (await host.appRequest(
            "app-center",
            "apps.install",
            {
                appId: "echo",
                digest: v2.digest,
                baseDigest: v1.digest,
                permissions: v2.permissions,
                networkOrigins: v2.networkOrigins,
            },
        )) as { version: string };
        expect(installedV2.version).toBe("1.0.1");
        expect(records.has(PACKAGE_KEY_PREFIX + v1.digest)).toBe(false);
        expect(records.has(PACKAGE_KEY_PREFIX + v2.digest)).toBe(true);
        const genAfter = host.presentation("echo").snapshot.generation;
        expect(genAfter).toBeGreaterThan(genBefore);
        const inc2 = (await host.appRequest("echo", "command", {
            name: "increment",
        })) as { result: number };
        expect(inc2.result).toBe(2);

        // Uninstall removes package bytes and workspace presence, but preserves business state.
        await host.appRequest("app-center", "apps.remove", { appId: "echo" });
        expect(records.has(PACKAGE_KEY_PREFIX + v2.digest)).toBe(false);
        expect(
            host.snapshot().apps.find((a) => a.id === "echo"),
        ).toBeUndefined();

        // Reinstall from same distributor restores previous count (2 -> 3).
        await host.appRequest("app-center", "apps.install", {
            appId: "echo",
            digest: v2.digest,
            baseDigest: "",
            permissions: v2.permissions,
            networkOrigins: v2.networkOrigins,
        });
        await host.command("open", { appId: "echo" });
        const inc3 = (await host.appRequest("echo", "command", {
            name: "increment",
        })) as { result: number };
        expect(inc3.result).toBe(3);
    });

    it("rejects bad digest, path traversal, forbidden permissions, stalled timeout, failed upgrade probe, and cross-distributor overwrite without committing", async () => {
        const good = makeCatalogBundle({ id: "echo", version: "1.0.0" });
        const tampered = makeCatalogBundle({
            id: "bad-hash",
            version: "1.0.0",
            tamperFile: "runtime.js",
        });
        const brokenUpgrade = makeCatalogBundle({
            id: "echo",
            version: "2.0.0",
        });
        const bundles = new Map([
            [`echo:${good.digest}`, good],
            [`bad-hash:${tampered.digest}`, tampered],
            [`echo:${brokenUpgrade.digest}`, brokenUpgrade],
        ]);
        const records = new Map<string, unknown>();
        const { host } = await setupHost({
            bundles,
            records,
            failProbeForVersion: "2.0.0",
        });

        // 1. Bad file digest rejected, nothing committed.
        await expect(
            host.appRequest("app-center", "apps.install", {
                appId: "bad-hash",
                digest: tampered.digest,
                baseDigest: "",
                permissions: tampered.permissions,
                networkOrigins: tampered.networkOrigins,
            }),
        ).rejects.toThrow("摘要不一致");
        expect(records.get(INSTALLED_APPS_KEY)).toBeUndefined();

        // 2. Path traversal and forbidden host.* permissions rejected by verifyPackage.
        const traversalPkg: StoredPackage = {
            manifest: new TextEncoder().encode(
                JSON.stringify({
                    schemaVersion: 1,
                    minimumHostVersion: 1,
                    stateVersion: 1,
                    id: "evil",
                    name: "Evil",
                    version: "1.0.0",
                    permissions: ["storage"],
                    networkOrigins: [],
                    actions: {},
                    files: {
                        "ui/index.html": sha256(new Uint8Array([1])),
                        "runtime.js": sha256(new Uint8Array([1])),
                        "../escape.js": sha256(new Uint8Array([1])),
                    },
                }),
            ),
            files: {
                "ui/index.html": new Uint8Array([1]),
                "runtime.js": new Uint8Array([1]),
                "../escape.js": new Uint8Array([1]),
            },
        };
        await expect(
            verifyPackage(traversalPkg, {
                builtin: false,
                distributor: "http://skynet-18788.localhost:18788",
            }),
        ).rejects.toThrow("文件路径");

        const privEscalation = makeCatalogBundle({
            id: "priv",
            permissions: ["host.apps"],
        });
        await expect(
            verifyPackage(
                {
                    manifest: privEscalation.manifestBytes,
                    files: privEscalation.files,
                },
                {
                    builtin: false,
                    distributor: "http://skynet-18788.localhost:18788",
                },
            ),
        ).rejects.toThrow("不受支持的权限");

        // 3. Install good v1.0.0, mutate state, then fail upgrade probe -> v1.0.0 & state preserved.
        await host.appRequest("app-center", "apps.install", {
            appId: "echo",
            digest: good.digest,
            baseDigest: "",
            permissions: good.permissions,
            networkOrigins: good.networkOrigins,
        });
        await host.command("open", { appId: "echo" });
        await host.appRequest("echo", "command", { name: "increment" });
        await expect(
            host.appRequest("app-center", "apps.install", {
                appId: "echo",
                digest: brokenUpgrade.digest,
                baseDigest: good.digest,
                permissions: brokenUpgrade.permissions,
                networkOrigins: brokenUpgrade.networkOrigins,
            }),
        ).rejects.toThrow("broken runtime");
        expect(host.snapshot().apps.find((a) => a.id === "echo")?.version).toBe(
            "1.0.0",
        );
        expect(
            (
                (await host.appRequest("echo", "command", {
                    name: "increment",
                })) as { result: number }
            ).result,
        ).toBe(2);

        // 4. Stalled chunk download times out cleanly without committing.
        const slow = makeCatalogBundle({ id: "slow-app", version: "1.0.0" });
        const slowBundles = new Map([[`slow-app:${slow.digest}`, slow]]);
        const slowHarness = await setupHost({
            bundles: slowBundles,
            stallPath: "runtime.js",
            installTimeouts: { totalMs: 500, idleMs: 60 },
        });
        await expect(
            slowHarness.host.appRequest("app-center", "apps.install", {
                appId: "slow-app",
                digest: slow.digest,
                baseDigest: "",
                permissions: slow.permissions,
                networkOrigins: slow.networkOrigins,
            }),
        ).rejects.toThrow("长时间没有进展");
        expect(slowHarness.records.get(INSTALLED_APPS_KEY)).toBeUndefined();

        // 5. Cross-distributor overwrite rejected.
        const otherHost = await setupHost({
            origin: "http://skynet-19999.localhost:19999",
            bundles,
            records,
        });
        await expect(
            otherHost.host.appRequest("app-center", "apps.install", {
                appId: "echo",
                digest: good.digest,
                baseDigest: good.digest,
                permissions: good.permissions,
                networkOrigins: good.networkOrigins,
            }),
        ).rejects.toThrow("应用来源不同");
    });

    it("persists, validates, and isolates glassIntensity preferences per gateway and account", async () => {
        const records = new Map<string, unknown>();
        const store: DocumentStore = {
            read: async <T>(key: string) =>
                records.has(key)
                    ? (structuredClone(records.get(key)) as T)
                    : undefined,
            write: async (key: string, value: unknown) => {
                records.set(key, structuredClone(value));
            },
            remove: async (key: string) => {
                records.delete(key);
            },
            close() {},
        };
        const wasmPath = process.env.SKYNET_WORKSPACE_WASM;
        if (!wasmPath) throw Error("SKYNET_WORKSPACE_WASM is required");
        const engine = new WorkspaceEngine(
            await WebAssembly.compile(await readFile(wasmPath)),
        );
        const makeBuiltins = () =>
            new Map<string, AppEntry>([
                [
                    "settings",
                    {
                        id: "settings",
                        name: "设置",
                        version: "1.5.4",
                        build: "builtin",
                        size: 0,
                        networkOrigins: [],
                        permissions: ["host.preferences"],
                        defaults: {},
                        actions: {},
                        html: "<head></head>",
                        runtime: "",
                        source: "builtin",
                    },
                ],
                [
                    "agent",
                    {
                        id: "agent",
                        name: "Agent",
                        version: "1.13.10",
                        build: "builtin",
                        size: 0,
                        networkOrigins: [],
                        permissions: ["user.identity"],
                        defaults: {},
                        actions: {},
                        html: "<head></head>",
                        runtime: "",
                        source: "builtin",
                    },
                ],
            ]);
        const makeHost = (origin: string, userId: string) => {
            const makeSocket = () => {
                const socket = {
                    readyState: WebSocket.OPEN as number,
                    bufferedAmount: 0,
                    binaryType: "arraybuffer",
                    onopen: null as (() => void) | null,
                    onmessage: null as
                        ((event: { data: ArrayBuffer }) => void) | null,
                    onclose: null as ((event: { code: number }) => void) | null,
                    onerror: null as (() => void) | null,
                    send() {},
                    close() {
                        socket.readyState = WebSocket.CLOSED;
                    },
                };
                queueMicrotask(() => socket.onopen?.());
                return socket as unknown as WebSocket;
            };
            const auth: AuthClient = {
                status: async () => ({ status: "open" }),
                login: async (username) => ({
                    ok: true,
                    username,
                    userId,
                    gatewayVersion: "1.7.0",
                }),
                register: async (username) => ({
                    ok: true,
                    username,
                    userId,
                    gatewayVersion: "1.7.0",
                }),
                resume: async () => ({ ok: false, state: "none" }),
                logout: async () => {},
            };
            return new HostCore(
                origin,
                makeBuiltins(),
                store,
                engine,
                () => ({
                    async request(input): Promise<Transition> {
                        return { state: input.state ?? {}, result: null };
                    },
                    stop() {},
                }),
                makeSocket,
                () => {},
                { version: "0.19.6", build: "test" },
                auth,
            );
        };

        const originA = "http://skynet-18788.localhost:18788";
        const hostA = makeHost(originA, "user-a");
        await hostA.command("login", {
            url: originA,
            username: "alice",
            password: "pw",
        });
        await hostA.command("open", { appId: "settings" });
        await hostA.command("open", { appId: "agent" });

        // Fresh account defaults to DEFAULT_GLASS_INTENSITY (35).
        expect(hostA.snapshot().preferences.glassIntensity).toBe(
            DEFAULT_GLASS_INTENSITY,
        );

        // Unauthorized non-settings app cannot mutate glassIntensity.
        await expect(
            hostA.appRequest("agent", "preferences.set", {
                glassIntensity: 80,
            }),
        ).rejects.toThrow();

        // Invalid types and out-of-range values are rejected without mutating state.
        for (const bad of [
            -1,
            101,
            Number.NaN,
            Number.POSITIVE_INFINITY,
            true,
            false,
            "50",
            null,
        ]) {
            await expect(
                hostA.appRequest("settings", "preferences.set", {
                    glassIntensity: bad,
                }),
            ).rejects.toThrow("偏好值无效");
        }
        expect(hostA.snapshot().preferences.glassIntensity).toBe(
            DEFAULT_GLASS_INTENSITY,
        );

        // Valid extreme 0 must be preserved (never silently reset to default 35!) alongside existing prefs.
        await hostA.appRequest("settings", "preferences.set", {
            appearance: "dark",
            wallpaper: "forest",
            glassIntensity: 0,
        });
        expect(hostA.snapshot().preferences).toEqual({
            appearance: "dark",
            wallpaper: "forest",
            reduceMotion: false,
            glassIntensity: 0,
        });

        // Re-login to same (gateway, userId) restores 0 cleanly.
        await hostA.command("logout", {});
        const hostARelaunch = makeHost(originA, "user-a");
        await hostARelaunch.command("login", {
            url: originA,
            username: "alice",
            password: "pw",
        });
        expect(hostARelaunch.snapshot().preferences.glassIntensity).toBe(0);

        // Update to extreme 100 and verify rounding for finite decimals.
        await hostARelaunch.command("open", { appId: "settings" });
        await hostARelaunch.appRequest("settings", "preferences.set", {
            glassIntensity: 100,
        });
        expect(hostARelaunch.snapshot().preferences.glassIntensity).toBe(100);
        await hostARelaunch.appRequest("settings", "preferences.set", {
            glassIntensity: 62.6,
        });
        expect(hostARelaunch.snapshot().preferences.glassIntensity).toBe(63);

        // Second account on same gateway stays isolated at default 35.
        const hostB = makeHost(originA, "user-b");
        await hostB.command("login", {
            url: originA,
            username: "bob",
            password: "pw",
        });
        expect(hostB.snapshot().preferences.glassIntensity).toBe(
            DEFAULT_GLASS_INTENSITY,
        );

        // Legacy stored record missing glassIntensity decodes cleanly to default 35.
        const prefKey = [...records.keys()].find((k) =>
            k.endsWith("/preferences"),
        )!;
        const legacy = records.get(prefKey) as Record<string, unknown>;
        delete legacy.glassIntensity;
        records.set(prefKey, legacy);
        const hostALegacy = makeHost(originA, "user-a");
        await hostALegacy.command("login", {
            url: originA,
            username: "alice",
            password: "pw",
        });
        expect(hostALegacy.snapshot().preferences.glassIntensity).toBe(
            DEFAULT_GLASS_INTENSITY,
        );
    });

    it("verifies store metadata without inlining store images into ui assets and serves host.appIcon & app-center.asset with caching and auth boundaries", async () => {
        const makePng = (w: number, h: number) => {
            const buf = new Uint8Array(29);
            buf.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
            const view = new DataView(buf.buffer);
            view.setUint32(8, 13, false);
            buf.set([0x49, 0x48, 0x44, 0x52], 12);
            view.setUint32(16, w, false);
            view.setUint32(20, h, false);
            buf.set([8, 6, 0, 0, 0], 24);
            return buf;
        };
        const sha256 = (data: Uint8Array) =>
            createHash("sha256").update(data).digest("hex");

        const iconBytes = makePng(512, 512);
        const shotBytes = makePng(1280, 800);
        const htmlBytes = new TextEncoder().encode(
            "<!doctype html><html><head></head><body>ok</body></html>",
        );
        const runtimeBytes = new TextEncoder().encode(
            "globalThis.SkynetApp = { initialState: () => ({}), reduce: (s) => ({ state: s, result: null }) };",
        );
        const buildStored = (
            manifestExtra: Record<string, unknown>,
            extraFiles: Record<string, Uint8Array> = {},
        ): StoredPackage => {
            const files: Record<string, Uint8Array> = {
                "ui/index.html": htmlBytes,
                "runtime.js": runtimeBytes,
                ...extraFiles,
            };
            const hashes: Record<string, string> = {};
            for (const [k, v] of Object.entries(files)) hashes[k] = sha256(v);
            const manifest = new TextEncoder().encode(
                JSON.stringify({
                    schemaVersion: 1,
                    minimumHostVersion: 1,
                    stateVersion: 1,
                    id: "notes",
                    name: "云笔记",
                    version: "1.0.0",
                    description: "随手记下灵感与待办",
                    permissions: ["storage"],
                    networkOrigins: [],
                    actions: {},
                    files: hashes,
                    ...manifestExtra,
                }),
            );
            return { manifest, files };
        };

        // 1. 合法 store 元数据通过校验，且 store/* 绝不塞进 uiAssets（entry.assets）。
        const validPkg = buildStored(
            {
                store: {
                    category: "productivity",
                    introduction: "轻量多端同步笔记应用，支持快速检索与分组。",
                    releaseNotes: "首个版本发布，支持基础笔记管理。",
                    icon: "store/icon.png",
                    screenshots: ["store/screenshots/01.png"],
                },
            },
            {
                "store/icon.png": iconBytes,
                "store/screenshots/01.png": shotBytes,
            },
        );
        const verified = await verifyPackage(validPkg, {
            builtin: false,
            expectedId: "notes",
            distributor: "http://skynet-18788.localhost:18788",
        });
        expect(verified.category).toBe("productivity");
        expect(verified.icon).toBe("store/icon.png");
        expect(verified.screenshots).toEqual(["store/screenshots/01.png"]);
        expect(verified.storeFiles?.["store/icon.png"]?.type).toBe("image/png");
        expect(verified.assets).toEqual({});

        // 2. 伪装 SVG 图标、动态 WebP、非法分类与未知 store 字段均被拒绝。
        const svgBytes = new TextEncoder().encode(
            "<svg xmlns='http://www.w3.org/2000/svg'/>",
        );
        await expect(
            verifyPackage(
                buildStored(
                    { store: { icon: "store/icon.png" } },
                    { "store/icon.png": svgBytes },
                ),
                {
                    builtin: false,
                    distributor: "http://skynet-18788.localhost:18788",
                },
            ),
        ).rejects.toThrow("PNG 或 WebP");

        const animWebp = new Uint8Array(30);
        animWebp.set(new TextEncoder().encode("RIFF"), 0);
        animWebp.set(new TextEncoder().encode("WEBP"), 8);
        animWebp.set(new TextEncoder().encode("VP8X"), 12);
        animWebp[20] = 0x02; // animation flag
        await expect(
            verifyPackage(
                buildStored(
                    { store: { screenshots: ["store/screenshots/01.webp"] } },
                    { "store/screenshots/01.webp": animWebp },
                ),
                {
                    builtin: false,
                    distributor: "http://skynet-18788.localhost:18788",
                },
            ),
        ).rejects.toThrow("PNG、WebP 或 JPEG");

        await expect(
            verifyPackage(buildStored({ store: { category: "games" } }), {
                builtin: false,
                distributor: "http://skynet-18788.localhost:18788",
            }),
        ).rejects.toThrow("应用分类");

        await expect(
            verifyPackage(buildStored({ store: { unknownField: "x" } }), {
                builtin: false,
                distributor: "http://skynet-18788.localhost:18788",
            }),
        ).rejects.toThrow("不支持的字段");

        // 3. HostCore: host.appIcon + app-center.asset 本地命中、远端分块拉取缓存、权限隔离与退出清理。
        const wasmPath = process.env.SKYNET_WORKSPACE_WASM;
        if (!wasmPath) throw Error("SKYNET_WORKSPACE_WASM is required");
        const wasm = await WebAssembly.compile(await readFile(wasmPath));
        const engine = new WorkspaceEngine(wasm);
        const records = new Map<string, unknown>();
        const store: DocumentStore = {
            read: async <T>(key: string) => records.get(key) as T | undefined,
            write: async (key: string, value: unknown) => {
                records.set(key, structuredClone(value));
            },
            remove: async (key: string) => {
                records.delete(key);
            },
            close() {},
        };
        const remoteDigest = "b".repeat(64);
        const remoteShot = makePng(1024, 640);
        let remoteFetches = 0;
        let respondSvg = false;
        const makeSocket = () => {
            const socket = {
                readyState: WebSocket.OPEN as number,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null as (() => void) | null,
                onmessage: null as
                    ((event: { data: ArrayBuffer }) => void) | null,
                onclose: null as ((event: { code: number }) => void) | null,
                onerror: null as (() => void) | null,
                send(raw: ArrayBuffer | Uint8Array) {
                    const bytes =
                        raw instanceof Uint8Array ? raw : new Uint8Array(raw);
                    const frame = readFrame(toBase64(bytes));
                    const reply = (encoded: string) =>
                        queueMicrotask(() => {
                            const buf = fromBase64(encoded);
                            socket.onmessage?.({
                                data: buf.buffer.slice(
                                    buf.byteOffset,
                                    buf.byteOffset + buf.byteLength,
                                ) as ArrayBuffer,
                            });
                        });
                    if (frame.app === "user-management") {
                        reply(
                            encodePacket("UserManagementSelfRes", frame.id, {
                                ret: 1,
                                system_role: "user",
                            }),
                        );
                        return;
                    }
                    if (frame.app !== "app-center") return;
                    remoteFetches += 1;
                    const payload = respondSvg ? svgBytes : remoteShot;
                    reply(
                        encodePacket(
                            "AppCenterClientPackageFileRes",
                            frame.id,
                            {
                                ret: 1,
                                data: toBase64(payload),
                                size: payload.byteLength,
                            },
                        ),
                    );
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            queueMicrotask(() => socket.onopen?.());
            return socket as unknown as WebSocket;
        };
        const makeBuiltinEntry = (id: string): AppEntry => ({
            id,
            name: id,
            version: "1.0.0",
            build: "111111111111",
            digest: "a".repeat(64),
            size: 100,
            networkOrigins: [],
            permissions:
                id === "app-center"
                    ? ["host.apps", "user.identity"]
                    : ["user.identity"],
            defaults: {},
            actions: {},
            html: "<!doctype html><html><head></head><body></body></html>",
            runtime: "",
            source: "builtin",
            stateKey: id,
            icon: "store/icon.png",
            screenshots: ["store/screenshots/01.png"],
            storeFiles: {
                "store/icon.png": { type: "image/png", bytes: iconBytes },
                "store/screenshots/01.png": {
                    type: "image/png",
                    bytes: shotBytes,
                },
            },
        });
        const entries = new Map<string, AppEntry>([
            ["agent", makeBuiltinEntry("agent")],
            ["settings", makeBuiltinEntry("settings")],
            ["app-center", makeBuiltinEntry("app-center")],
            ["notes", verified],
        ]);
        const origin = "http://skynet-18788.localhost:18788";
        const auth: AuthClient = {
            status: async () => ({ status: "open" }),
            login: async (username) => ({
                ok: true,
                username,
                userId: "u-1",
                gatewayVersion: "1.7.0",
            }),
            register: async (username) => ({
                ok: true,
                username,
                userId: "u-1",
                gatewayVersion: "1.7.0",
            }),
            resume: async () => ({ ok: false, state: "none" }),
            logout: async () => {},
        };
        const core = new HostCore(
            origin,
            entries,
            store,
            engine,
            () => ({
                async request(input): Promise<Transition> {
                    return { state: input.state ?? {}, result: null };
                },
                stop() {},
            }),
            makeSocket,
            () => {},
            { version: "0.19.6", build: "test" },
            auth,
        );
        await core.command("login", {
            url: origin,
            username: "alice",
            password: "pw",
        });
        await core.command("open", { appId: "settings" });
        await core.command("open", { appId: "app-center" });
        await core.command("open", { appId: "agent" });

        // Snapshot exposes metadata strings only (no raw bytes).
        const notesSummary = core
            .snapshot()
            .apps.find((item) => item.id === "notes");
        expect(notesSummary?.category).toBe("productivity");
        expect(notesSummary?.icon).toBe("store/icon.png");
        expect(notesSummary?.screenshots).toEqual(["store/screenshots/01.png"]);
        expect("storeFiles" in (notesSummary ?? {})).toBe(false);

        // settings & app-center can fetch installed app icons; agent cannot.
        const iconRes = (await core.appRequest("settings", "host.appIcon", {
            appId: "notes",
            digest: verified.digest,
        })) as { blob?: Blob };
        expect(iconRes.blob).toBeInstanceOf(Blob);
        expect(iconRes.blob?.type).toBe("image/png");
        expect(
            await core.appRequest("settings", "host.appIcon", {
                appId: "notes",
                digest: "f".repeat(64),
            }),
        ).toEqual({});
        await expect(
            core.appRequest("agent", "host.appIcon", { appId: "notes" }),
        ).rejects.toThrow("权限");

        // app-center.asset: local hit avoids gateway; remote fetch caches by digest:path; non-app-center denied.
        await expect(
            core.appRequest("settings", "app-center.asset", {
                appId: "notes",
                digest: verified.digest,
                path: "store/screenshots/01.png",
            }),
        ).rejects.toThrow("权限");

        const localShot = (await core.appRequest(
            "app-center",
            "app-center.asset",
            {
                appId: "notes",
                digest: verified.digest,
                path: "store/screenshots/01.png",
            },
        )) as { blob?: Blob };
        expect(localShot.blob).toBeInstanceOf(Blob);
        expect(remoteFetches).toBe(0);

        const remote1 = (await core.appRequest(
            "app-center",
            "app-center.asset",
            {
                appId: "remote-app",
                digest: remoteDigest,
                path: "store/screenshots/01.png",
            },
        )) as { blob?: Blob };
        expect(remote1.blob).toBeInstanceOf(Blob);
        expect(remote1.blob?.type).toBe("image/png");
        expect(remoteFetches).toBe(1);

        // Second fetch hits in-memory digest cache without calling gateway again.
        const remote2 = (await core.appRequest(
            "app-center",
            "app-center.asset",
            {
                appId: "remote-app",
                digest: remoteDigest,
                path: "store/screenshots/01.png",
            },
        )) as { blob?: Blob };
        expect(remote2.blob).toBeInstanceOf(Blob);
        expect(remoteFetches).toBe(1);

        // Non-raster SVG returned from gateway is rejected (fail-closed).
        respondSvg = true;
        await expect(
            core.appRequest("app-center", "app-center.asset", {
                appId: "remote-app",
                digest: remoteDigest,
                path: "store/screenshots/02.png",
            }),
        ).rejects.toThrow("图片格式无效");

        // Logout clears catalog asset cache so re-login re-verifies with server.
        respondSvg = false;
        await core.command("logout", {});
        await core.command("login", {
            url: origin,
            username: "alice",
            password: "pw",
        });
        await core.command("open", { appId: "app-center" });
        await core.appRequest("app-center", "app-center.asset", {
            appId: "remote-app",
            digest: remoteDigest,
            path: "store/screenshots/01.png",
        });
        expect(remoteFetches).toBe(3);
    });
});
