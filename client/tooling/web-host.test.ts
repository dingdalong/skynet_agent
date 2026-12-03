import { readFile } from "node:fs/promises";
import { describe, expect, it } from "vitest";
import {
    appPresentation,
    overlayClipPath,
} from "../apps/host/web/app-presentation";
import { toolbarItems } from "../apps/host/web/surface-toolbar";
import { GatewayFrames } from "../packages/web-host/src/gateway-transport";
import { invokeRuntime } from "../packages/web-host/src/runtime-worker";
import {
    initialWorkspace,
    WorkspaceEngine,
} from "../packages/web-host/src/workspace";

describe("browser Gateway framing", () => {
    it("reassembles ordered chunks and rejects a missing or mismatched chunk", () => {
        const wire = new GatewayFrames();
        wire.maximum = 200_000;
        const data = Uint8Array.from({ length: 123_456 }, (_, i) => i % 239);
        data[0] = 2;
        const [start, end] = [...wire.split(data)];
        expect(() => wire.accept(end)).toThrow("分片");
        expect(wire.accept(start)).toBeUndefined();
        expect(() => wire.accept(Uint8Array.of(2))).toThrow("网关消息");
        expect(wire.accept(end)).toEqual(data);
        expect(wire.accept(Uint8Array.of(2))).toEqual(Uint8Array.of(2));
    });
});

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
});
