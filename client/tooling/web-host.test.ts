import { readFile } from "node:fs/promises";
import { describe, expect, it } from "vitest";
import { DOCK_LIMITS } from "@skynet/contracts";
import {
    appPresentation,
    overlayClipPath,
} from "../apps/host/web/app-presentation";
import { toolbarItems } from "../apps/host/web/surface-toolbar";
import { invokeRuntime } from "../packages/web-host/src/runtime-worker";
import {
    initialWorkspace,
    WorkspaceEngine,
} from "../packages/web-host/src/workspace";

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

    it("clips non-top-layer overlays in the owning pane without clipping the modal", () => {
        const pane = { x: 300, y: 70, width: 400, height: 500 };
        const overlay = {
            x: 350,
            y: 100,
            width: 90,
            height: 80,
            radius: 5,
            capture: false,
        };
        expect(overlayClipPath(pane, [{ ...overlay, topLayer: true }])).toBe(
            "",
        );
        expect(overlayClipPath(pane, [overlay])).toContain("M55 30 H135");
        expect(overlayClipPath(pane, [{ ...overlay, x: 1000 }])).toBe("");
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
