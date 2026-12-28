import { readFileSync } from "node:fs";
import { describe, it, expect } from "vitest";
import {
    DEFAULT_GLASS_INTENSITY,
    isValidGlassIntensity,
    normalizeGlassIntensity,
    type AppSummary,
    type HostSnapshot,
    type Workspace,
} from "@skynet/contracts";
import { computeDockGlassGeometry } from "../packages/workspace/src/dockLiquidGlass";
import {
    applyDocumentGlassIntensity,
    resolveGlassSurfaceCssVars,
    resolveHostGlassCssVars,
} from "../packages/ui/src/glassMaterial";
import {
    buildLiquidGlassFragmentShader,
    createLiquidGlassSurface,
    getRetainedGlassImageCount,
    LIQUID_GLASS_ACTIVE_PARAMS,
    LIQUID_GLASS_CANVAS_PAD,
    LIQUID_GLASS_FRAGMENT_SHADER,
    LIQUID_GLASS_PARAM_KEYS,
    readEffectiveDark,
    resolveGlassOpticalUniforms,
    shouldDisableLiquidGlass,
} from "../packages/ui/src/liquidGlassCore";
import { visiblePanes } from "../packages/workspace/src/Workspace";
import {
    canAcceptDrop,
    clearDockGrowReveal,
    commitLauncherMove,
    computeReleaseVelocity,
    createDockShellTrack,
    deriveNextDockShellState,
    DOCK_LIMITS,
    dockShellWidth,
    insertionBefore,
    LAYOUT_TIER_BREAKPOINT,
    launcherDragCenter,
    layoutTierForWidth,
    nextPreviewPlacement,
    previewPlacement,
    settleCommittedPlacement,
    settleDockShellState,
    TIER_DOCK_HALF_GAP,
    TIER_GRID_COLUMNS,
    type Placement,
} from "../packages/workspace/src/launcherLayout";
import {
    activePaneId,
    buildWorkspaceCommands,
    defaultOverviewViewMode,
    filterAndSortOverviewApps,
    filterWorkspaceCommands,
    formatAccountSummary,
    formatServerHost,
    isOverviewSplitApp,
    overviewDismissDurationMs,
    overviewFilterCounts,
    overviewSplitPlan,
    parseServerAddress,
    splitRatioPercentages,
    validateLoginInput,
    validateUsername,
} from "../packages/workspace/src/presentation";
import {
    collectShellOverlays,
    collectShellToolbarGeometry,
    SHELL_TITLEBAR_SELECTOR,
    SHELL_TOOLBAR_BUTTON_SELECTOR,
} from "../packages/workspace/src/overlays";

const split: Workspace = {
    mode: "apps",
    panes: ["settings", "agent"],
    ratio: 2 / 3,
    recent: ["agent", "settings"],
    layouts: {
        wide: { dock: ["agent"], desktop: ["settings"] },
        narrow: { dock: ["agent"], desktop: ["settings"] },
    },
};

const apps: AppSummary[] = [
    {
        id: "agent",
        name: "Agent",
        version: "1.1.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "running",
        pid: 1,
        actions: {},
    },
    {
        id: "settings",
        name: "设置",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "running",
        pid: 2,
        actions: {},
    },
    {
        id: "app-center",
        name: "应用中心",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "stopped",
        pid: 0,
        actions: {},
    },
];

function makeSnapshot(overrides: Partial<HostSnapshot> = {}): HostSnapshot {
    return {
        revision: 1,
        user: {
            userId: "u1",
            username: "tester",
            url: "http://127.0.0.1:18787",
        },
        workspace: split,
        preferences: {
            appearance: "light",
            wallpaper: "coast",
            reduceMotion: false,
        },
        apps,
        capabilities: {
            platform: "macos",
            splitView: true,
            installApplications: true,
            runtimeIsolation: "process",
        },
        ...overrides,
    };
}

describe("workspace presentation", () => {
    it.each([
        [60, 5, 10],
        [60, 49, 40],
        [57, 7, 46],
        [60, 30, 30],
    ])(
        "keeps the grab point on a %ipx tile pressed at (%i, %i)",
        (width, grabX, grabY) => {
            const bounds = { left: 120, top: 75, width, height: width };
            const centerAt = launcherDragCenter(
                bounds,
                bounds.left + grabX,
                bounds.top + grabY,
                60,
            );
            for (const [pointerX, pointerY] of [
                [108, 92],
                [510, 405],
            ]) {
                const center = centerAt(pointerX, pointerY);
                expect(pointerX - (center.x - 30)).toBeCloseTo(
                    (grabX / width) * 60,
                );
                expect(pointerY - (center.y - 30)).toBeCloseTo(
                    (grabY / width) * 60,
                );
            }
        },
    );
    it("targets the actual wrapped row and previews a move across containers", () => {
        const ids = ["settings", "notes", "calendar"];
        const slots = ids.map((id, index) => {
            const left = (index % 2) * 100;
            const top = Math.floor(index / 2) * 100;
            return {
                id,
                rect: { left, top, right: left + 60, bottom: top + 80 },
            };
        });
        expect(insertionBefore(slots, "settings", 120, 40)).toBe("calendar");
        expect(insertionBefore(slots, "calendar", 30, 40)).toBe("settings");
        expect(insertionBefore(slots, "notes", 30, 140)).toBe("");
        const layout = { desktop: ids, dock: ["agent"] };
        const before = insertionBefore(slots, "agent", 10, 130);
        expect(
            previewPlacement(layout, "agent", { area: "desktop", before }),
        ).toEqual({
            desktop: ["settings", "notes", "agent", "calendar"],
            dock: [],
        });
        expect(layout.dock).toEqual(["agent"]);
    });
    it("exposes only the recent pane at narrow widths and restores the pair", () => {
        expect(visiblePanes(split, true)).toEqual(["settings", "agent"]);
        expect(visiblePanes(split, false)).toEqual(["agent"]);
        expect(visiblePanes(split, true)).toEqual(["settings", "agent"]);
        expect(split.ratio).toBe(2 / 3);
    });
    it.each(["desktop", "overview"] as const)(
        "hides all apps in %s",
        (mode) => {
            expect(visiblePanes({ ...split, mode }, true)).toEqual([]);
        },
    );
    it("retains the empty launcher only when both panes fit", () => {
        const workspace = { ...split, panes: [null, "settings"] };
        expect(visiblePanes(workspace, false)).toEqual(["settings"]);
        expect(visiblePanes(workspace, true)).toEqual([null, "settings"]);
    });
    it("parses and validates simplified server addresses and usernames before submitting", () => {
        expect(parseServerAddress("127.0.0.1:18787")).toEqual({
            ok: true,
            origin: "http://127.0.0.1:18787",
            isLoopback: true,
            isSecure: false,
        });
        expect(parseServerAddress("localhost:80/")).toEqual({
            ok: true,
            origin: "http://localhost",
            isLoopback: true,
            isSecure: false,
        });
        expect(parseServerAddress("127.0.0.1:443")).toEqual({
            ok: true,
            origin: "http://127.0.0.1:443",
            isLoopback: true,
            isSecure: false,
        });
        expect(parseServerAddress("[::1]:18787")).toEqual({
            ok: true,
            origin: "http://[::1]:18787",
            isLoopback: true,
            isSecure: false,
        });
        expect(parseServerAddress("https://127.0.0.1:18787")).toEqual({
            ok: true,
            origin: "https://127.0.0.1:18787",
            isLoopback: true,
            isSecure: true,
        });
        expect(parseServerAddress("Example.COM:443/")).toEqual({
            ok: true,
            origin: "https://example.com",
            isLoopback: false,
            isSecure: true,
        });
        expect(parseServerAddress("gw.example.com:80")).toEqual({
            ok: true,
            origin: "https://gw.example.com:80",
            isLoopback: false,
            isSecure: true,
        });
        expect(
            parseServerAddress("http://localhost:18788", {
                isFixed: true,
            }),
        ).toEqual({
            ok: true,
            origin: "http://localhost:18788",
            isLoopback: true,
            isSecure: false,
        });
        expect(
            parseServerAddress(
                "http://skynet-test-0123456789ab-18788.localhost:18788",
                {
                    isFixed: true,
                },
            ),
        ).toEqual({
            ok: true,
            origin: "http://skynet-test-0123456789ab-18788.localhost:18788",
            isLoopback: false,
            isSecure: false,
        });
        expect(
            validateLoginInput("  https://gw.example.com/ ", " alice "),
        ).toEqual({
            valid: true,
            url: "https://gw.example.com",
            username: "alice",
            errors: {},
        });
        expect(validateLoginInput("  127.0.0.1:18787 ", " alice ")).toEqual({
            valid: true,
            url: "http://127.0.0.1:18787",
            username: "alice",
            errors: {},
        });
        expect(validateLoginInput("", "")).toEqual({
            valid: false,
            url: "",
            username: "",
            errors: {
                url: "请输入服务器地址",
                username: "请输入用户名",
            },
        });
        expect(
            validateLoginInput("ws://127.0.0.1:18787/agent", "alice"),
        ).toEqual({
            valid: false,
            url: "ws://127.0.0.1:18787/agent",
            username: "alice",
            errors: {
                url: "请填写服务器域名或 https:// 地址（仅本机允许 http://）",
            },
        });
        expect(
            validateLoginInput("wss://gw.example.com/agent", "alice"),
        ).toEqual({
            valid: false,
            url: "wss://gw.example.com/agent",
            username: "alice",
            errors: {
                url: "请填写服务器域名或 https:// 地址（仅本机允许 http://）",
            },
        });
        expect(validateLoginInput("http://gw.example.com", "alice")).toEqual({
            valid: false,
            url: "http://gw.example.com",
            username: "alice",
            errors: {
                url: "远程服务器请填写域名或 https:// 地址（仅本机允许 http://）",
            },
        });
        expect(validateLoginInput("127.0.0.1:18787/agent", "alice")).toEqual({
            valid: false,
            url: "127.0.0.1:18787/agent",
            username: "alice",
            errors: {
                url: "服务器地址无需填写路径，请填写域名或 https:// 地址",
            },
        });
        expect(
            validateLoginInput("https://gw.example.com/agent", "alice"),
        ).toEqual({
            valid: false,
            url: "https://gw.example.com/agent",
            username: "alice",
            errors: {
                url: "服务器地址无需填写路径，请填写域名或 https:// 地址",
            },
        });
        for (const bad of [
            "not a url",
            "127.0.0.1:",
            "127.0.0.1:0",
            "127.0.0.1:65536",
            "https://user:pass@gw.example.com",
            "https://@gw.example.com",
            "https://gw.example.com?a=1",
            "https://gw.example.com#hash",
            "https://gw.example.com//",
            "ws:127.0.0.1:18787",
        ]) {
            expect(validateLoginInput(bad, "alice").valid).toBe(false);
        }
    });
    it("formats server host cleanly with safe fallback", () => {
        expect(formatServerHost("http://127.0.0.1:18787")).toBe(
            "127.0.0.1:18787",
        );
        expect(formatServerHost("https://agent.example.com")).toBe(
            "agent.example.com",
        );
        expect(formatServerHost("raw-host")).toBe("raw-host");
        expect(formatServerHost("   ")).toBe("");
    });
    it("resolves active pane from recent order with fallback", () => {
        expect(activePaneId(split, ["settings", "agent"])).toBe("agent");
        expect(
            activePaneId({ ...split, recent: ["settings", "agent"] }, [
                "settings",
                "agent",
            ]),
        ).toBe("settings");
        expect(activePaneId({ ...split, recent: [] }, [null, "settings"])).toBe(
            "settings",
        );
        expect(activePaneId(split, [])).toBeNull();
    });
    it("formats live split percentages and collapse labels", () => {
        expect(splitRatioPercentages(0.5)).toEqual({
            left: 50,
            right: 50,
            label: "50% · 50%",
            collapsing: false,
        });
        expect(splitRatioPercentages(1 / 3)).toEqual({
            left: 33,
            right: 67,
            label: "33% · 67%",
            collapsing: false,
        });
        expect(splitRatioPercentages(1 / 3, "left")).toEqual({
            left: 0,
            right: 100,
            label: "松手收起左侧",
            collapsing: true,
        });
        expect(splitRatioPercentages(2 / 3, "right")).toEqual({
            left: 100,
            right: 0,
            label: "松手收起右侧",
            collapsing: true,
        });
    });
    it("plans overview one-click split across existing, paired, and single states", () => {
        expect(overviewSplitPlan(split, "agent")).toEqual([
            { name: "restore", input: { appId: "agent" } },
        ]);
        expect(
            overviewSplitPlan(
                {
                    ...split,
                    mode: "overview",
                    panes: ["agent"],
                    recent: ["agent", "settings"],
                },
                "settings",
            ),
        ).toEqual([
            { name: "split", input: { appId: "agent", edge: "left" } },
            { name: "open", input: { appId: "settings" } },
        ]);
        expect(
            overviewSplitPlan(
                {
                    ...split,
                    mode: "overview",
                    panes: ["agent"],
                    recent: ["agent"],
                },
                "agent",
            ),
        ).toEqual([{ name: "split", input: { appId: "agent", edge: "left" } }]);
    });
    it("builds context-aware command palette entries across modes and widths", () => {
        const splitCommands = buildWorkspaceCommands(makeSnapshot(), {
            wide: true,
            activePane: "agent",
        });
        const splitIds = splitCommands.map((item) => item.id);
        expect(splitIds).toContain("app:open:agent");
        expect(splitIds).toContain("app:split:app-center");
        expect(splitIds).not.toContain("app:split:settings");
        expect(splitIds).toContain("workspace:split-swap");
        expect(splitIds).toContain("workspace:split-balance");
        expect(splitIds).toContain("workspace:split-exit");
        expect(splitIds).toContain("workspace:close-all");
        expect(splitIds).toContain("account:logout");
        // Routine open/home/swap commands omit redundant descriptions; position/risk commands keep concise explanations.
        expect(
            splitCommands.find((item) => item.id === "workspace:home")
                ?.auxiliaryData?.description,
        ).toBeUndefined();
        expect(
            splitCommands.find((item) => item.id === "workspace:split-swap")
                ?.auxiliaryData?.description,
        ).toBeUndefined();
        expect(
            splitCommands.find((item) => item.id === "workspace:close-all")
                ?.auxiliaryData?.description,
        ).toContain("2 个运行中的应用");
        const exitItem = splitCommands.find(
            (item) => item.id === "workspace:split-exit",
        );
        expect(exitItem?.auxiliaryData?.action).toEqual({
            kind: "steps",
            steps: [{ name: "collapse", input: { edge: "left" } }],
        });

        const emptySplitCommands = buildWorkspaceCommands(
            makeSnapshot({
                workspace: { ...split, panes: ["agent", null], ratio: 0.5 },
            }),
            { wide: true, activePane: "agent" },
        );
        expect(
            emptySplitCommands.find(
                (item) => item.id === "workspace:split-cancel",
            )?.auxiliaryData?.action,
        ).toEqual({
            kind: "steps",
            steps: [{ name: "collapse", input: { edge: "right" } }],
        });
        expect(
            emptySplitCommands.find(
                (item) => item.id === "app:split:app-center",
            )?.auxiliaryData?.action,
        ).toEqual({
            kind: "steps",
            steps: [{ name: "open", input: { appId: "app-center" } }],
        });

        const desktopNarrow = buildWorkspaceCommands(
            makeSnapshot({
                user: null,
                workspace: { ...split, mode: "desktop", recent: [] },
            }),
            { wide: false, activePane: null },
        );
        const desktopIds = desktopNarrow.map((item) => item.id);
        expect(desktopIds).not.toContain("workspace:home");
        expect(desktopIds).not.toContain("workspace:split-start");
        expect(desktopIds).not.toContain("workspace:close-all");
        expect(desktopIds).not.toContain("account:logout");
    });
    it("matches command palette items across multiple whitespace-separated tokens", () => {
        const commands = buildWorkspaceCommands(
            makeSnapshot({
                workspace: { ...split, panes: ["agent"], ratio: 0.5 },
            }),
            { wide: true, activePane: "agent" },
        );
        expect(filterWorkspaceCommands(commands, "   ")).toHaveLength(
            commands.length,
        );
        expect(
            filterWorkspaceCommands(commands, "settings split").map(
                (item) => item.id,
            ),
        ).toContain("app:split:settings");
        expect(
            filterWorkspaceCommands(commands, "设置 并排").map(
                (item) => item.id,
            ),
        ).toContain("app:split:settings");
        expect(filterWorkspaceCommands(commands, "不存在的命令")).toEqual([]);
    });

    it("filters, counts, and selects scalable overview view modes", () => {
        const manyApps: AppSummary[] = [
            ...apps,
            {
                id: "notes",
                name: "笔记",
                version: "1.0.0",
                source: "catalog",
                size: 1024,
                networkOrigins: [],
                permissions: [],
                status: "failed",
                pid: 0,
                actions: {},
            },
        ];
        expect(isOverviewSplitApp(split, "agent")).toBe(true);
        expect(isOverviewSplitApp(split, "notes")).toBe(false);
        expect(overviewFilterCounts(manyApps, split)).toEqual({
            all: 4,
            split: 2,
            running: 2,
            failed: 1,
        });
        expect(
            filterAndSortOverviewApps(manyApps, split, "", "failed").map(
                (a) => a.id,
            ),
        ).toEqual(["notes"]);
        expect(
            filterAndSortOverviewApps(manyApps, split, "设置", "split").map(
                (a) => a.id,
            ),
        ).toEqual(["settings"]);
        expect(defaultOverviewViewMode(4, false)).toBe("cards");
        expect(defaultOverviewViewMode(9, false)).toBe("list");
        expect(defaultOverviewViewMode(4, true)).toBe("carousel");
        expect(defaultOverviewViewMode(9, true)).toBe("grid");
    });

    it("classifies shell overlays into window, area, and none input modes", () => {
        const makeEl = ({
            tag = "DIV",
            role = null as string | null,
            popover = null as string | null,
            popoverOpen = false,
            toastId = null as string | null,
            workspaceOverlay = null as string | null,
            rect = { left: 10, top: 20, width: 100, height: 32 },
            radius = 8,
        }) => {
            const fullRect = {
                ...rect,
                x: rect.left,
                y: rect.top,
                right: rect.left + rect.width,
                bottom: rect.top + rect.height,
            };
            return {
                tagName: tag,
                getAttribute: (name: string) =>
                    name === "role"
                        ? role
                        : name === "popover"
                          ? popover
                          : name === "data-toast-id"
                            ? toastId
                            : name === "data-workspace-overlay"
                              ? workspaceOverlay
                              : null,
                hasAttribute: (name: string) =>
                    (name === "popover" && popover !== null) ||
                    (name === "open" && tag === "DIALOG") ||
                    (name === "data-toast-id" && toastId !== null) ||
                    (name === "data-workspace-overlay" &&
                        workspaceOverlay !== null),
                contains: () => false,
                querySelector: () => null,
                closest: () => null,
                matches: (sel: string) => {
                    if (sel === ":popover-open") return popoverOpen;
                    if (sel === "dialog[open]") return tag === "DIALOG";
                    if (sel === 'dialog[open], [role="menu"]')
                        return tag === "DIALOG" || role === "menu";
                    if (sel === "[data-toast-id]") return toastId !== null;
                    if (sel === '[role="tooltip"]') return role === "tooltip";
                    if (
                        sel ===
                        '[data-workspace-overlay="split-preview"], [data-workspace-overlay="placement-preview"]'
                    ) {
                        return (
                            workspaceOverlay === "split-preview" ||
                            workspaceOverlay === "placement-preview"
                        );
                    }
                    return false;
                },
                getBoundingClientRect: () => fullRect,
                ownerDocument: {
                    defaultView: {
                        getComputedStyle: () => ({
                            borderTopLeftRadius: `${radius}px`,
                        }),
                    },
                },
            } as unknown as Element;
        };

        const tooltip = makeEl({
            role: "tooltip",
            popover: "manual",
            popoverOpen: true,
        });
        const closedPopover = makeEl({
            role: "tooltip",
            popover: "manual",
            popoverOpen: false,
        });
        const toast = makeEl({
            toastId: "toast-1",
            popover: "manual",
            popoverOpen: true,
            rect: { left: 40, top: 300, width: 240, height: 48 },
            radius: 10,
        });
        const menu = makeEl({
            role: "menu",
            rect: { left: 200, top: 44, width: 160, height: 120 },
            radius: 8,
        });
        const dialog = makeEl({
            tag: "DIALOG",
            rect: { left: 100, top: 80, width: 320, height: 240 },
            radius: 12,
        });
        const autoPopover = makeEl({
            role: "dialog",
            popover: "auto",
            popoverOpen: true,
            rect: { left: 240, top: 60, width: 180, height: 140 },
            radius: 10,
        });
        const splitPreview = makeEl({
            workspaceOverlay: "split-preview",
            rect: { left: 300, top: 200, width: 96, height: 28 },
            radius: 8,
        });
        const unknownOverlay = makeEl({
            workspaceOverlay: "custom-widget",
            rect: { left: 50, top: 150, width: 140, height: 40 },
            radius: 6,
        });
        const fakeDoc = {
            querySelectorAll: () => [
                tooltip,
                closedPopover,
                toast,
                menu,
                dialog,
                autoPopover,
                splitPreview,
                unknownOverlay,
            ],
            defaultView: {
                getComputedStyle: (el: Element) =>
                    (
                        el as unknown as {
                            ownerDocument: {
                                defaultView: {
                                    getComputedStyle: () => {
                                        borderTopLeftRadius: string;
                                    };
                                };
                            };
                        }
                    ).ownerDocument.defaultView.getComputedStyle(),
            },
        } as unknown as Document;

        const { overlays, modal } = collectShellOverlays(fakeDoc);
        expect(modal).toBe(true);
        expect(overlays).toHaveLength(7);
        expect(overlays.every((item) => !("capture" in item))).toBe(true);
        expect(overlays[0]).toMatchObject({
            x: 10,
            y: 20,
            width: 100,
            height: 32,
            input: "none",
        });
        expect(overlays[1]).toMatchObject({
            x: 40,
            y: 300,
            width: 240,
            height: 48,
            input: "area",
        });
        expect(overlays[2]).toMatchObject({
            x: 200,
            y: 44,
            width: 160,
            height: 120,
            input: "window",
        });
        expect(overlays[3]).toMatchObject({
            x: 100,
            y: 80,
            width: 320,
            height: 240,
            input: "window",
        });
        expect(overlays[4]).toMatchObject({
            x: 240,
            y: 60,
            width: 180,
            height: 140,
            input: "window",
        });
        expect(overlays[5]).toMatchObject({
            x: 300,
            y: 200,
            width: 96,
            height: 28,
            input: "none",
        });
        expect(overlays[6]).toMatchObject({
            x: 50,
            y: 150,
            width: 140,
            height: 40,
            input: "area",
        });
    });

    it("excludes hidden OverflowList measurement clones from toolbar button rects while keeping draggable titlebars and login drag strips", () => {
        const makeEl = ({
            rect,
            matches = [],
            closest = [],
            style = {},
        }: {
            rect: { x: number; y: number; width: number; height: number };
            matches?: string[];
            closest?: string[];
            style?: Partial<CSSStyleDeclaration>;
        }) => {
            const fullRect = {
                ...rect,
                left: rect.x,
                top: rect.y,
                right: rect.x + rect.width,
                bottom: rect.y + rect.height,
                toJSON: () => ({ ...rect }),
            };
            const el = {
                matches: (selector: string) =>
                    matches.some((m) => selector.includes(m)),
                closest: (selector: string) =>
                    closest.some((c) => selector.includes(c)) ? el : null,
                getBoundingClientRect: () => fullRect,
                __style: {
                    display: "flex",
                    visibility: "visible",
                    pointerEvents: "auto",
                    ...style,
                },
            };
            return el as unknown as Element;
        };

        const visibleToolbar = makeEl({
            rect: { x: 0, y: 0, width: 1280, height: 44 },
        });
        const loginDragStrip = makeEl({
            rect: { x: 0, y: 0, width: 1280, height: 38 },
            matches: ['[data-window-drag-region="true"]'],
            closest: ['[aria-hidden="true"]'],
        });
        const hiddenDragStrip = makeEl({
            rect: { x: 0, y: 0, width: 1280, height: 38 },
            matches: ['[data-window-drag-region="true"]'],
            style: { display: "none" },
        });
        const visibleBtn = makeEl({
            rect: { x: 1180, y: 6, width: 32, height: 32 },
        });
        const inertMeasureClone = makeEl({
            rect: { x: 1142, y: 6, width: 38, height: 32 },
            closest: ["[inert]", '[aria-hidden="true"]'],
            style: { visibility: "hidden" },
        });
        const invisibleClone = makeEl({
            rect: { x: 1104, y: 6, width: 38, height: 32 },
            style: { visibility: "hidden" },
        });
        const passThroughBtn = makeEl({
            rect: { x: 1066, y: 6, width: 38, height: 32 },
            style: { pointerEvents: "none" },
        });
        const zeroRectBtn = makeEl({
            rect: { x: 1020, y: 6, width: 0, height: 32 },
        });

        const fakeDoc = {
            querySelectorAll: (selector: string) => {
                if (selector === SHELL_TITLEBAR_SELECTOR) {
                    return [visibleToolbar, loginDragStrip, hiddenDragStrip];
                }
                if (selector === SHELL_TOOLBAR_BUTTON_SELECTOR) {
                    return [
                        visibleBtn,
                        inertMeasureClone,
                        invisibleClone,
                        passThroughBtn,
                        zeroRectBtn,
                    ];
                }
                return [];
            },
            defaultView: {
                getComputedStyle: (el: Element) =>
                    (el as unknown as { __style: CSSStyleDeclaration }).__style,
            },
        } as unknown as Document;

        const { titlebars, buttons } = collectShellToolbarGeometry(fakeDoc);
        expect(titlebars).toEqual([
            { x: 0, y: 0, width: 1280, height: 44 },
            { x: 0, y: 0, width: 1280, height: 38 },
        ]);
        expect(buttons).toEqual([{ x: 1180, y: 6, width: 32, height: 32 }]);
    });

    it("validates usernames against server 1-32 code-point and control-char rules", () => {
        expect(validateUsername("   ")).toBe("请输入用户名");
        expect(validateUsername("a".repeat(32))).toBeUndefined();
        expect(validateUsername("测".repeat(32))).toBeUndefined();
        expect(validateUsername("🦊".repeat(32))).toBeUndefined();
        expect(validateUsername("a".repeat(33))).toBe(
            "用户名长度不能超过 32 个字符",
        );
        expect(validateUsername("bad\u0007name")).toBe(
            "用户名不能包含控制字符",
        );
        expect(validateUsername("bad\u007fname")).toBe(
            "用户名不能包含控制字符",
        );
        const loginCheck = validateLoginInput(
            "127.0.0.1:18787",
            "a".repeat(33),
        );
        expect(loginCheck.valid).toBe(false);
        expect(loginCheck.errors.username).toBe("用户名长度不能超过 32 个字符");
    });

    it("switches workspace tiers at 720px and keeps narrow/wide Dock geometries within bounds", () => {
        expect(LAYOUT_TIER_BREAKPOINT).toBe(720);
        expect(layoutTierForWidth(0)).toBe("wide");
        expect(layoutTierForWidth(320)).toBe("narrow");
        expect(layoutTierForWidth(719)).toBe("narrow");
        expect(layoutTierForWidth(720)).toBe("wide");
        expect(layoutTierForWidth(1280)).toBe("wide");
        expect(TIER_GRID_COLUMNS).toEqual({ wide: 6, narrow: 4 });
        expect(DOCK_LIMITS).toEqual({ wide: 8, narrow: 4 });

        // Narrow (320px minimum viewport - 24px outer padding = 296px): 4 x 60px + symmetrical 16px outer insets.
        const narrowDockMaxWidth =
            DOCK_LIMITS.narrow * (60 + TIER_DOCK_HALF_GAP.narrow * 2) +
            (16 - TIER_DOCK_HALF_GAP.narrow) * 2;
        expect(narrowDockMaxWidth).toBeLessThanOrEqual(320 - 24);

        // Wide (720px minimum wide viewport - 24px outer padding = 696px): 8 x 60px + symmetrical 16px outer insets.
        const wideDockMaxWidth =
            DOCK_LIMITS.wide * (60 + TIER_DOCK_HALF_GAP.wide * 2) +
            (16 - TIER_DOCK_HALF_GAP.wide) * 2;
        expect(wideDockMaxWidth).toBeLessThanOrEqual(720 - 24);
    });

    it("rejects dropping non-Dock apps into a full Dock while permitting reordering inside it", () => {
        const narrowFull = {
            dock: ["a1", "a2", "a3", "a4"],
            desktop: ["a5", "a6"],
        };
        expect(
            canAcceptDrop(narrowFull, "a5", "dock", DOCK_LIMITS.narrow),
        ).toBe(false);
        expect(
            previewPlacement(
                narrowFull,
                "a5",
                { area: "dock", before: "a1" },
                DOCK_LIMITS.narrow,
            ),
        ).toBe(narrowFull);

        // Reordering an app already in the full Dock succeeds.
        expect(
            canAcceptDrop(narrowFull, "a4", "dock", DOCK_LIMITS.narrow),
        ).toBe(true);
        expect(
            previewPlacement(
                narrowFull,
                "a4",
                { area: "dock", before: "a1" },
                DOCK_LIMITS.narrow,
            ),
        ).toEqual({
            dock: ["a4", "a1", "a2", "a3"],
            desktop: ["a5", "a6"],
        });

        // Undocking from a full Dock is always allowed.
        expect(
            canAcceptDrop(narrowFull, "a4", "desktop", DOCK_LIMITS.narrow),
        ).toBe(true);
    });

    it("rolls back preview placement when host rejects or throws even after matching hover preview", async () => {
        const layout = { dock: ["agent"], desktop: ["settings", "notes"] };
        let current: Placement | null = null;
        const setPreview = (next: Placement | null) => {
            current = nextPreviewPlacement(current, next);
        };
        const setPending = (pending: Placement) => {
            current = pending;
        };
        const clearPending = (pending: Placement) => {
            current = settleCommittedPlacement(current, pending);
        };

        // Simulate follow() setting a preview with identical coordinates right before drop.
        setPreview({ id: "settings", area: "dock", before: "agent" });
        const previewBeforeDrop = current;
        expect(previewBeforeDrop).not.toBeNull();

        // Host rejects (`false`): commitLauncherMove must bypass dedup and clear preview.
        const rejectedOutcome = await commitLauncherMove({
            layout,
            id: "settings",
            destination: { area: "dock", before: "agent" },
            tier: "wide",
            dockLimit: DOCK_LIMITS.wide,
            setPending,
            clearPending,
            execute: async () => false,
        });
        expect(rejectedOutcome).toBe("rejected");
        expect(current).toBeNull();

        // Host throws an error: preview must still roll back cleanly.
        setPreview({ id: "notes", area: "dock", before: "" });
        const threwOutcome = await commitLauncherMove({
            layout,
            id: "notes",
            destination: { area: "dock", before: "" },
            tier: "narrow",
            dockLimit: DOCK_LIMITS.narrow,
            setPending,
            clearPending,
            execute: async () => {
                throw new Error("network");
            },
        });
        expect(threwOutcome).toBe("rejected");
        expect(current).toBeNull();

        // Full Dock rejects locally without invoking host execute.
        let calls = 0;
        const fullOutcome = await commitLauncherMove({
            layout: { dock: ["a1", "a2", "a3", "a4"], desktop: ["a5"] },
            id: "a5",
            destination: { area: "dock", before: "" },
            tier: "narrow",
            dockLimit: DOCK_LIMITS.narrow,
            setPending,
            clearPending,
            execute: async () => {
                calls += 1;
                return true;
            },
        });
        expect(fullOutcome).toBe("dock-full");
        expect(calls).toBe(0);

        // A newer in-flight drag must not be clobbered when an older move finishes.
        let resolveFirst!: (ok: boolean) => void;
        const firstMove = commitLauncherMove({
            layout,
            id: "settings",
            destination: { area: "dock", before: "" },
            tier: "wide",
            dockLimit: DOCK_LIMITS.wide,
            setPending,
            clearPending,
            execute: () =>
                new Promise<boolean>((resolve) => {
                    resolveFirst = resolve;
                }),
        });
        const newerPreview: Placement = {
            id: "notes",
            area: "dock",
            before: "agent",
        };
        setPending(newerPreview);
        resolveFirst(false);
        await firstMove;
        expect(current).toBe(newerPreview);
    });

    it("computes clamped release velocity and zeros paused or insufficient pointer samples", () => {
        expect(computeReleaseVelocity([], 100)).toEqual({ vx: 0, vy: 0 });
        expect(computeReleaseVelocity([{ x: 10, y: 20, t: 50 }], 60)).toEqual({
            vx: 0,
            vy: 0,
        });

        // Normal fling over 80ms: dx = 80px -> 1000 px/s, dy = -40px -> -500 px/s.
        const normal = computeReleaseVelocity(
            [
                { x: 0, y: 100, t: 100 },
                { x: 40, y: 80, t: 140 },
                { x: 80, y: 60, t: 180 },
            ],
            200,
        );
        expect(normal.vx).toBeCloseTo(1000);
        expect(normal.vy).toBeCloseTo(-500);

        // Extreme fling clamps to [-2400, 2400].
        const clamped = computeReleaseVelocity(
            [
                { x: 0, y: 0, t: 100 },
                { x: 500, y: -500, t: 120 },
            ],
            125,
        );
        expect(clamped).toEqual({ vx: 2400, vy: -2400 });

        // Paused > 100ms before pointerup returns zero velocity.
        expect(
            computeReleaseVelocity(
                [
                    { x: 0, y: 0, t: 100 },
                    { x: 80, y: 0, t: 160 },
                ],
                261,
            ),
        ).toEqual({ vx: 0, vy: 0 });

        // Gap > 100ms between last two samples returns zero velocity.
        expect(
            computeReleaseVelocity(
                [
                    { x: 0, y: 0, t: 100 },
                    { x: 80, y: 0, t: 250 },
                ],
                260,
            ),
        ).toEqual({ vx: 0, vy: 0 });
    });

    it("omits orphan separators when account url is empty", () => {
        expect(formatAccountSummary("alice", "")).toBe("alice");
        expect(formatAccountSummary("alice", "http://127.0.0.1:18787")).toBe(
            "alice · 127.0.0.1:18787",
        );
    });

    it("computes exact fixed-shell Dock widths and snaps synchronously across layout tier changes", () => {
        expect(dockShellWidth(0, "wide")).toBe(92);
        expect(dockShellWidth(1, "wide")).toBe(92);
        expect(dockShellWidth(3, "wide")).toBe(236);
        expect(dockShellWidth(8, "wide")).toBe(596);
        expect(dockShellWidth(0, "narrow")).toBe(92);
        expect(dockShellWidth(3, "narrow")).toBe(228);
        expect(dockShellWidth(4, "narrow")).toBe(296);

        // Mid-transition wide state snaps cleanly with noTransition on crossing 720px into narrow tier.
        const wideMid = deriveNextDockShellState(
            createDockShellTrack("wide", ["agent", "settings"]),
            {
                tier: "wide",
                dockIds: ["agent"],
                reduceMotion: false,
                hidden: false,
                liftedId: null,
            },
        );
        expect(wideMid.transitioning).toBe(true);
        expect(wideMid.vacated).toEqual([""]);

        const narrowSnap = deriveNextDockShellState(wideMid, {
            tier: "narrow",
            dockIds: ["agent"],
            reduceMotion: false,
            hidden: false,
            liftedId: null,
        });
        expect(narrowSnap).toEqual({
            tier: "narrow",
            dockIds: ["agent"],
            elasticIds: [],
            vacated: [],
            dragInsertedIds: [],
            growRevealIds: [],
            transitioning: false,
            noTransition: true,
        });
    });

    it("computes crisp velocity-aware Overview dismiss durations without waiting for a slow spring tail", () => {
        // Button close or gentle drag past threshold uses 165ms crisp exit.
        expect(overviewDismissDurationMs(260, 0)).toBe(165);
        expect(overviewDismissDurationMs(260, -150)).toBe(165);

        // Fast upward flick scales down to stay snappy (100-165ms).
        const fastFlick = overviewDismissDurationMs(200, -2200);
        expect(fastFlick).toBeGreaterThanOrEqual(100);
        expect(fastFlick).toBeLessThan(165);

        // Extreme flick clamps to 100ms minimum.
        expect(overviewDismissDurationMs(150, -4000)).toBe(100);
    });

    it("computes Dock Liquid Glass geometry accurately under centered, asymmetric safe-area, and multi-width layouts", () => {
        // Centered 3-slot Dock on 1280x800 desktop
        expect(
            computeDockGlassGeometry(
                { left: 0, top: 0, width: 1280, height: 800 },
                { left: 516, top: 688, width: 248, height: 92 },
                28,
            ),
        ).toEqual({
            viewportW: 1280,
            viewportH: 800,
            pillX: 516,
            pillY: 688,
            pillW: 248,
            pillH: 92,
            radius: 28,
            canvasOriginX: 516 - LIQUID_GLASS_CANVAS_PAD,
            canvasOriginY: 688 - LIQUID_GLASS_CANVAS_PAD,
            canvasW: 248 + LIQUID_GLASS_CANVAS_PAD * 2,
            canvasH: 92 + LIQUID_GLASS_CANVAS_PAD * 2,
        });

        // Asymmetric landscape iPhone safe area shifts Dock right of viewport centerline without distortion
        const shifted = computeDockGlassGeometry(
            { left: 0, top: 0, width: 844, height: 390 },
            { left: 320, top: 274, width: 248, height: 92 },
            28,
        );
        expect(shifted?.pillX).toBe(320);
        expect(shifted?.canvasOriginX).toBe(320 - LIQUID_GLASS_CANVAS_PAD);

        // Pre-sized centered canvas during transition preserves exact sub-pixel origin without buffer churn
        const presized = computeDockGlassGeometry(
            { left: 0, top: 0, width: 1280, height: 800 },
            { left: 558, top: 688, width: 164, height: 92 },
            28,
            { left: 520, top: 686, width: 240, height: 96 },
        );
        expect(presized).toEqual({
            viewportW: 1280,
            viewportH: 800,
            pillX: 558,
            pillY: 688,
            pillW: 164,
            pillH: 92,
            radius: 28,
            canvasOriginX: 520,
            canvasOriginY: 686,
            canvasW: 240,
            canvasH: 96,
        });

        // Radius clamps safely to half the shorter edge on compact heights
        expect(
            computeDockGlassGeometry(
                { left: 0, top: 0, width: 400, height: 600 },
                { left: 160, top: 520, width: 80, height: 40 },
                28,
            )?.radius,
        ).toBe(20);

        // Zero-sized unlaid-out elements return null instead of NaN uniforms
        expect(
            computeDockGlassGeometry(
                { left: 0, top: 0, width: 0, height: 800 },
                { left: 0, top: 0, width: 248, height: 92 },
            ),
        ).toBeNull();
    });

    it("disables Dock Liquid Glass whenever reduced transparency or high contrast is active", () => {
        expect(
            shouldDisableLiquidGlass({
                reducedTransparency: false,
                highContrast: false,
                dataReduceTransparency: false,
            }),
        ).toBe(false);
        expect(
            shouldDisableLiquidGlass({
                reducedTransparency: true,
                highContrast: false,
                dataReduceTransparency: false,
            }),
        ).toBe(true);
        expect(
            shouldDisableLiquidGlass({
                reducedTransparency: false,
                highContrast: true,
                dataReduceTransparency: false,
            }),
        ).toBe(true);
        expect(
            shouldDisableLiquidGlass({
                reducedTransparency: false,
                highContrast: false,
                dataReduceTransparency: true,
            }),
        ).toBe(true);
    });

    it("resolves scoped dark/light themes before falling back to document root and prefers-color-scheme", () => {
        const g = globalThis as unknown as {
            window?: unknown;
            document?: unknown;
        };
        const prevWindow = g.window;
        const prevDoc = g.document;
        let computedScheme = "light dark";
        let rootTheme: string | undefined = "light";
        let prefersDark = false;
        try {
            g.document = {
                documentElement: {
                    get dataset() {
                        return rootTheme ? { theme: rootTheme } : {};
                    },
                },
            };
            g.window = {
                getComputedStyle: () => ({ colorScheme: computedScheme }),
                matchMedia: () => ({ matches: prefersDark }),
            };
            const fakeEl = (scopedTheme?: string) =>
                ({
                    closest: () =>
                        scopedTheme
                            ? { dataset: { theme: scopedTheme } }
                            : null,
                }) as unknown as HTMLElement;

            // Scoped CSS color-scheme (e.g. nested Astryx <Theme mode="dark">) overrides root light.
            computedScheme = "dark";
            expect(readEffectiveDark(fakeEl())).toBe(true);
            computedScheme = "light";
            rootTheme = "dark";
            expect(readEffectiveDark(fakeEl())).toBe(false);

            // Multi-value "light dark" falls through to scoped [data-theme], then root <html data-theme>, then matchMedia.
            computedScheme = "light dark";
            rootTheme = "light";
            expect(readEffectiveDark(fakeEl("dark"))).toBe(true);
            expect(readEffectiveDark(fakeEl())).toBe(false);
            rootTheme = undefined;
            prefersDark = true;
            expect(readEffectiveDark(fakeEl())).toBe(true);
            prefersDark = false;
            expect(readEffectiveDark()).toBe(false);
        } finally {
            g.window = prevWindow;
            g.document = prevDoc;
        }
    });

    it("guards Dock Liquid Glass GLSL against reverse smoothstep and unguarded pow undefined behavior", () => {
        // Strip single-line comments before static audit.
        const glsl = LIQUID_GLASS_FRAGMENT_SHADER.replace(/\/\/[^\n]*/g, "");
        // 1. Every numeric smoothstep(edge0, edge1, x) must satisfy edge0 < edge1 per GLSL ES 1.00 §8.3.
        const smoothsteps = [
            ...glsl.matchAll(
                /\bsmoothstep\s*\(\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*,/g,
            ),
        ];
        expect(smoothsteps.length).toBeGreaterThan(0);
        for (const [call, rawA, rawB] of smoothsteps) {
            const a = Number(rawA);
            const b = Number(rawB);
            expect(a, `Reverse smoothstep is GLSL ES UB: ${call}`).toBeLessThan(
                b,
            );
        }
        // 2. Built-in pow() may only appear inside safePow() where base > 1e-6 is guaranteed.
        const withoutSafePow = glsl.replace(
            /float\s+safePow\s*\([^)]*\)\s*\{[^}]*\}/,
            "",
        );
        const rawPows = [...withoutSafePow.matchAll(/\bpow\s*\(/g)];
        expect(
            rawPows.length,
            "All pow() calls must go through safePow() to avoid <=0 base UB",
        ).toBe(0);
    });

    it("keeps shared S1 frozen shader at 10 runtime uniforms while staying single-source-of-truth with calibration mode", () => {
        expect(LIQUID_GLASS_CANVAS_PAD).toBe(2);
        expect(LIQUID_GLASS_PARAM_KEYS.length).toBe(25);

        // Production frozen shader exposes ONLY 8 geometry/texture uniforms + 2 intensity vec4 uniforms.
        const coreUniforms = [
            "u_tex",
            "u_viewport",
            "u_texSize",
            "u_pillRect",
            "u_canvasOrigin",
            "u_canvasSize",
            "u_radius",
            "u_dpr",
        ];
        const intensityUniforms = ["u_optScale", "u_optTone"];
        const productionUniforms = [...coreUniforms, ...intensityUniforms];
        const frozenUniforms = [
            ...LIQUID_GLASS_FRAGMENT_SHADER.matchAll(
                /^\s*uniform\s+\w+\s+(\w+);/gm,
            ),
        ].map((m) => m[1]);
        expect(frozenUniforms).toEqual(productionUniforms);

        // Non-tautological bidirectional check: every u_* optical symbol referenced in the GLSL body
        // must match LIQUID_GLASS_PARAM_KEYS with zero dead or undeclared optical parameters.
        const shaderBody = LIQUID_GLASS_FRAGMENT_SHADER.replace(
            /^\s*(?:uniform|const)\s+[^\n;]+;\s*$/gm,
            "",
        );
        const prodSet = new Set(productionUniforms);
        const referencedOptical = new Set(
            [...shaderBody.matchAll(/\bu_[A-Za-z0-9_]+\b/g)]
                .map((m) => m[0])
                .filter((name) => !prodSet.has(name)),
        );
        const declaredOptical = new Set(
            LIQUID_GLASS_PARAM_KEYS.map((key) => `u_${key}`),
        );
        expect([...referencedOptical].sort()).toEqual(
            [...declaredOptical].sort(),
        );

        // Calibration uniform mode shares the exact same GLSL body and exposes 8 core + 25 optical uniforms
        // (with u_optScale/u_optTone baked to identity so calibration tools remain directly compatible).
        const calibShader = buildLiquidGlassFragmentShader(
            LIQUID_GLASS_ACTIVE_PARAMS,
            "uniforms",
        );
        const calibUniforms = [
            ...calibShader.matchAll(/^\s*uniform\s+\w+\s+(\w+);/gm),
        ].map((m) => m[1]);
        expect(calibUniforms.length).toBe(coreUniforms.length + 25);
        for (const key of LIQUID_GLASS_PARAM_KEYS) {
            expect(
                Number.isFinite(LIQUID_GLASS_ACTIVE_PARAMS[key]),
                `Non-finite optical param: ${key}`,
            ).toBe(true);
            expect(
                LIQUID_GLASS_FRAGMENT_SHADER,
                `Missing frozen GLSL const u_${key}`,
            ).toContain(`const float u_${key} =`);
            expect(
                calibShader,
                `Missing calibration GLSL uniform u_${key}`,
            ).toContain(`uniform float u_${key};`);
        }
        expect(LIQUID_GLASS_ACTIVE_PARAMS.refractBandRatio).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.refractBandMax).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.refractPullRatio).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.refractPullMax).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.cornerBendRatio).toBeGreaterThan(1);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.blurCore).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.blurHazeRim).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.blurHazeCenter).toBeLessThanOrEqual(
            1,
        );
        expect(LIQUID_GLASS_ACTIVE_PARAMS.toneLift).toBeGreaterThan(0);
        expect(LIQUID_GLASS_ACTIVE_PARAMS.toneGain).toBeGreaterThan(0);
    });

    it("maps glassIntensity continuously with exact Dock S1 default parity and bounded CSS frosted vars", () => {
        expect(DEFAULT_GLASS_INTENSITY).toBe(35);
        expect(isValidGlassIntensity(0)).toBe(true);
        expect(isValidGlassIntensity(35)).toBe(true);
        expect(isValidGlassIntensity(100)).toBe(true);
        expect(isValidGlassIntensity(-1)).toBe(false);
        expect(isValidGlassIntensity(101)).toBe(false);
        expect(isValidGlassIntensity(Number.NaN)).toBe(false);
        expect(isValidGlassIntensity(Number.POSITIVE_INFINITY)).toBe(false);
        expect(isValidGlassIntensity("35")).toBe(false);
        expect(isValidGlassIntensity(true)).toBe(false);
        expect(normalizeGlassIntensity(undefined)).toBe(35);
        expect(normalizeGlassIntensity(0)).toBe(0);
        expect(normalizeGlassIntensity(100)).toBe(100);
        expect(normalizeGlassIntensity(42.6)).toBe(43);

        // At DEFAULT_GLASS_INTENSITY (35), S1 runtime scales must be exact identity for 92px Dock parity.
        for (const dark of [false, true]) {
            const def = resolveGlassOpticalUniforms(
                DEFAULT_GLASS_INTENSITY,
                dark,
            );
            expect(def.optScale).toEqual([1, 1, 1, 1]);
            expect(def.optTone[0]).toBe(1);
            expect(def.optTone[1]).toBe(1);
            expect(def.optTone[3]).toBe(0);

            const clear = resolveGlassOpticalUniforms(0, dark);
            const dense = resolveGlassOpticalUniforms(100, dark);
            // Blur increases monotonically from 0 -> 35 -> 100
            expect(clear.optScale[1]).toBeLessThan(def.optScale[1]);
            expect(def.optScale[1]).toBeLessThan(dense.optScale[1]);
            // Refraction gently softens toward frosted 100
            expect(clear.optScale[0]).toBeGreaterThan(def.optScale[0]);
            expect(def.optScale[0]).toBeGreaterThan(dense.optScale[0]);
            // Frost veil stays 0 at clear/default and rises significantly at 100
            expect(clear.optTone[3]).toBe(0);
            expect(dense.optTone[3]).toBeGreaterThan(0.45);
        }

        // CSS surface & host variables share one source of truth and match Stage 2 / 3A defaults at 35.
        expect(resolveGlassSurfaceCssVars(DEFAULT_GLASS_INTENSITY)).toEqual({
            "--skynet-pill-alpha-light": "74%",
            "--skynet-pill-alpha-dark": "64%",
            "--skynet-pill-blur": "28px",
            "--skynet-menu-alpha-light": "76%",
            "--skynet-menu-alpha-dark": "66%",
            "--skynet-menu-blur": "36px",
            "--skynet-popover-alpha-dark": "82%",
        });
        expect(resolveHostGlassCssVars(DEFAULT_GLASS_INTENSITY)).toEqual({
            "--skynet-menu-alpha-light": "76%",
            "--skynet-menu-alpha-dark": "66%",
            "--skynet-menu-blur": "36px",
            "--skynet-popover-alpha-dark": "82%",
            "--skynet-palette-alpha-light": "88%",
            "--skynet-palette-alpha-dark": "84%",
            "--skynet-pill-alpha-light": "74%",
            "--skynet-pill-alpha-dark": "64%",
            "--skynet-pill-blur": "28px",
        });
        const css0 = resolveGlassSurfaceCssVars(0);
        const css100 = resolveGlassSurfaceCssVars(100);
        expect(
            Number.parseInt(css0["--skynet-menu-alpha-light"], 10),
        ).toBeGreaterThanOrEqual(60);
        expect(
            Number.parseInt(css100["--skynet-menu-alpha-light"], 10),
        ).toBeGreaterThan(76);
        expect(Number.parseInt(css0["--skynet-menu-blur"], 10)).toBeLessThan(
            36,
        );
        expect(
            Number.parseInt(css100["--skynet-menu-blur"], 10),
        ).toBeGreaterThan(36);
        expect(
            Number.parseInt(css0["--skynet-popover-alpha-dark"], 10),
        ).toBeGreaterThanOrEqual(76);
        expect(
            Number.parseInt(css100["--skynet-popover-alpha-dark"], 10),
        ).toBeGreaterThan(82);
    });

    it("applies document glass CSS vars reliably even when data-glass-intensity was pre-set externally", () => {
        const g = globalThis as unknown as { document?: unknown };
        const prevDoc = g.document;
        const styles = new Map<string, string>();
        let styleWrites = 0;
        const dataset: Record<string, string | undefined> = {};
        try {
            g.document = {
                documentElement: {
                    dataset,
                    style: {
                        getPropertyValue: (prop: string) =>
                            styles.get(prop) ?? "",
                        setProperty: (prop: string, val: string) => {
                            styleWrites += 1;
                            styles.set(prop, val);
                        },
                    },
                },
            };

            // Initial default 35
            applyDocumentGlassIntensity(35, false);
            expect(dataset.glassIntensity).toBe("35");
            expect(styles.get("--skynet-pill-blur")).toBe("28px");
            const writesAfterInit = styleWrites;

            // Repeating identical value writes 0 style properties
            applyDocumentGlassIntensity(35, false);
            expect(styleWrites).toBe(writesAfterInit);

            // Simulate external pre-mutation of data-glass-intensity before applyDocumentGlassIntensity
            dataset.glassIntensity = "100";
            applyDocumentGlassIntensity(100, false);
            expect(dataset.glassIntensity).toBe("100");
            expect(styles.get("--skynet-pill-blur")).toBe("40px");

            dataset.glassIntensity = "0";
            applyDocumentGlassIntensity(0, false);
            expect(dataset.glassIntensity).toBe("0");
            expect(styles.get("--skynet-pill-blur")).toBe("18px");

            applyDocumentGlassIntensity(35, false);
            expect(dataset.glassIntensity).toBe("35");
            expect(styles.get("--skynet-pill-blur")).toBe("28px");
        } finally {
            g.document = prevDoc;
        }
    });

    it("releases retained background image references when switching sources and unmounting surfaces", () => {
        const g = globalThis as unknown as {
            document?: unknown;
            window?: unknown;
            Image?: unknown;
        };
        const prevDoc = g.document;
        const prevWin = g.window;
        const prevImg = g.Image;
        const makeCanvas = () => ({
            style: { display: "" },
            setAttribute: () => {},
            addEventListener: () => {},
            removeEventListener: () => {},
            remove: () => {},
        });
        const makeHost = () => ({
            append: () => {},
            prepend: () => {},
        });
        try {
            g.document = {
                hidden: true,
                documentElement: { dataset: {} },
                createElement: () => makeCanvas(),
                addEventListener: () => {},
                removeEventListener: () => {},
            };
            g.window = {
                addEventListener: () => {},
                removeEventListener: () => {},
            };
            g.Image = class FakeImage {
                src = "";
                decoding = "";
            };

            const s1 = createLiquidGlassSurface({
                hostEl: makeHost() as unknown as HTMLElement,
                canvasAttr: "data-test-canvas",
                callbacks: { onNeedsDraw: () => {}, onDeactivate: () => {} },
            });
            const s2 = createLiquidGlassSurface({
                hostEl: makeHost() as unknown as HTMLElement,
                canvasAttr: "data-test-canvas",
                callbacks: { onNeedsDraw: () => {}, onDeactivate: () => {} },
            });

            // Shared source across two surfaces keeps exactly 1 entry.
            s1.setSource("data:image/webp;base64,SHARED");
            s2.setSource("data:image/webp;base64,SHARED");
            expect(getRetainedGlassImageCount()).toBe(1);

            // Cycling 20 distinct images on s1 never leaks prior entries.
            for (let i = 0; i < 20; i++) {
                s1.setSource(`data:image/webp;base64,IMG_${i}`);
                expect(getRetainedGlassImageCount()).toBe(2);
            }

            // Destroying both surfaces releases all references cleanly to 0.
            s1.destroy();
            expect(getRetainedGlassImageCount()).toBe(1);
            s2.destroy();
            expect(getRetainedGlassImageCount()).toBe(0);
        } finally {
            g.document = prevDoc;
            g.window = prevWin;
            g.Image = prevImg;
        }
    });

    it("maintains the fixed-shell geometry invariant across reorders, chained mutations, settle, and reduceMotion toggles", () => {
        const step = (
            prev: ReturnType<typeof createDockShellTrack>,
            dockIds: string[],
            opts: { reduceMotion?: boolean; liftedId?: string | null } = {},
        ) =>
            deriveNextDockShellState(prev, {
                tier: prev.tier,
                dockIds,
                reduceMotion: opts.reduceMotion ?? false,
                hidden: false,
                liftedId: opts.liftedId ?? null,
            });

        // 1. Horizontal reorder mid-expand preserves the same target width & elastic drag slot (never triggers grow reveal).
        const base3 = createDockShellTrack("wide", [
            "agent",
            "app-center",
            "settings",
        ]);
        const dragIn = step(
            base3,
            ["notes", "agent", "app-center", "settings"],
            { liftedId: "notes" },
        );
        expect(dockShellWidth(dragIn.dockIds.length, dragIn.tier)).toBe(308);
        expect(dragIn.elasticIds).toEqual(["notes"]);
        expect(dragIn.dragInsertedIds).toEqual(["notes"]);
        expect(dragIn.growRevealIds).toEqual([]);
        const reordered = step(
            dragIn,
            ["agent", "notes", "app-center", "settings"],
            { liftedId: "notes" },
        );
        expect(dockShellWidth(reordered.dockIds.length, reordered.tier)).toBe(
            308,
        );
        expect(reordered.elasticIds).toEqual(["notes"]);
        expect(reordered.vacated).toEqual([]);
        // Early release drops liftedId while shell is still expanding -> notes must NOT flip into growRevealIds.
        const released = step(
            reordered,
            ["agent", "notes", "app-center", "settings"],
            { liftedId: null },
        );
        expect(released.dragInsertedIds).toEqual(["notes"]);
        expect(released.growRevealIds).toEqual([]);

        // 2. Chained ① 3->2->3: removing tail then prepending D makes D elastic & clears vacated.
        const c1a = step(base3, ["agent", "app-center"]);
        expect(c1a.vacated).toEqual([""]);
        const c1b = step(c1a, ["notes", "agent", "app-center"]);
        expect(c1b.elasticIds).toEqual(["notes"]);
        expect(c1b.growRevealIds).toEqual(["notes"]);
        expect(c1b.vacated).toEqual([]);
        // Settling a shortened reversed shell transition preserves growRevealIds until animationend clears it.
        const c1Settled = settleDockShellState(c1b);
        expect(c1Settled.transitioning).toBe(false);
        expect(c1Settled.elasticIds).toEqual([]);
        expect(c1Settled.growRevealIds).toEqual(["notes"]);
        expect(clearDockGrowReveal(c1Settled, "notes").growRevealIds).toEqual(
            [],
        );

        // 3. Chained ② 2->4->3: cancelling elastic D while C is still elastic does NOT emit a vacated spacer.
        const base2 = createDockShellTrack("wide", ["agent", "app-center"]);
        const c2a = step(base2, ["agent", "app-center", "settings", "notes"]);
        expect(c2a.elasticIds).toEqual(["settings", "notes"]);
        const c2b = step(c2a, ["agent", "app-center", "settings"]);
        expect(c2b.elasticIds).toEqual(["settings"]);
        expect(c2b.vacated).toEqual([]);

        // 4. Chained ③ 2->3->3: replacing elastic C with D mid-expand keeps D elastic (never fixed overflow!).
        const c3a = step(base2, ["agent", "app-center", "settings"]);
        const c3b = step(c3a, ["agent", "app-center", "notes"]);
        expect(c3b.elasticIds).toEqual(["notes"]);
        expect(c3b.growRevealIds).toEqual(["notes"]);
        expect(c3b.transitioning).toBe(true);

        // 5. Chained ④ 4->3->2 and multi-spacer batch shrink before the same successor.
        const base4 = createDockShellTrack("wide", [
            "agent",
            "app-center",
            "settings",
            "notes",
        ]);
        const c4a = step(base4, ["agent", "app-center", "settings"]);
        const c4b = step(c4a, ["agent", "app-center"]);
        expect(c4b.elasticIds).toEqual([]);
        expect(c4b.vacated).toEqual([""]);
        const multiBeforeSame = step(base4, ["settings", "notes"]);
        expect(multiBeforeSame.vacated).toEqual(["settings", "settings"]);

        // 6. Idle same-width changes (0->1, 1->0, idle reorder) do NOT enter transitioning.
        const empty = createDockShellTrack("wide", []);
        const zeroToOne = step(empty, ["agent"]);
        expect(zeroToOne.transitioning).toBe(false);
        expect(zeroToOne.elasticIds).toEqual([]);
        const oneToZero = step(zeroToOne, []);
        expect(oneToZero.transitioning).toBe(false);
        expect(oneToZero.vacated).toEqual([]);

        // 7. Toggling reduceMotion true -> false clears growRevealIds so completed reveals never replay.
        const withGrow = settleDockShellState(
            step(base2, ["agent", "app-center", "settings"]),
        );
        expect(withGrow.growRevealIds).toEqual(["settings"]);
        const rmOn = step(withGrow, ["agent", "app-center", "settings"], {
            reduceMotion: true,
        });
        expect(rmOn.growRevealIds).toEqual([]);
        const rmOff = step(rmOn, ["agent", "app-center", "settings"], {
            reduceMotion: false,
        });
        expect(rmOff.growRevealIds).toEqual([]);
    });

    it("scopes shared frosted menu and InfoPopover CSS strictly in viewport.css with dark contrast calibration and full solid fallbacks", () => {
        const css = readFileSync(
            new URL("../packages/app-sdk/src/viewport.css", import.meta.url),
            "utf8",
        );
        const launcherCss = readFileSync(
            new URL("../packages/workspace/src/launcher.css", import.meta.url),
            "utf8",
        );
        const menuSelector =
            '[popover]:popover-open > .astryx-popover:has([role="menu"])';
        const infoSelector = ':has([data-info-popover-content="true"])';

        // Helper to extract the balanced block body for an at-rule header.
        const extractBlock = (source: string, header: string): string => {
            const start = source.indexOf(header);
            expect(start, `Missing block ${header}`).toBeGreaterThanOrEqual(0);
            const open = source.indexOf("{", start);
            let depth = 0;
            for (let i = open; i < source.length; i++) {
                if (source[i] === "{") depth++;
                else if (source[i] === "}") {
                    depth--;
                    if (depth === 0) return source.slice(open + 1, i);
                }
            }
            throw new Error(`Unclosed block ${header}`);
        };

        // 0. Host launcher.css no longer duplicates shared menu rules (viewport.css is the single source of truth).
        expect(launcherCss).not.toContain(menuSelector);

        // 1. Frosted menu & InfoPopover rules live exclusively inside @supports backdrop-filter in viewport.css.
        const supportsBlock = extractBlock(
            css,
            "@supports (\n    (backdrop-filter: blur(1px))",
        );
        const frostedMenuStart = supportsBlock.indexOf(menuSelector);
        expect(frostedMenuStart).toBeGreaterThanOrEqual(0);
        const frostedMenuRule = supportsBlock.slice(
            frostedMenuStart,
            supportsBlock.indexOf("}", frostedMenuStart) + 1,
        );
        expect(frostedMenuRule).toContain("light-dark(");
        expect(frostedMenuRule).toContain("var(--color-background-surface)");
        expect(frostedMenuRule).toContain("var(--color-background-body)");
        expect(frostedMenuRule).toContain("var(--color-on-dark)");
        expect(frostedMenuRule).toContain("var(--color-on-light)");
        expect(frostedMenuRule).toContain("var(--shadow-low)");
        expect(frostedMenuRule).toContain(
            "var(--skynet-menu-alpha-light, 76%)",
        );
        expect(frostedMenuRule).toContain("var(--skynet-menu-alpha-dark, 66%)");
        expect(frostedMenuRule).toContain(
            "blur(var(--skynet-menu-blur, 36px))",
        );
        expect(frostedMenuRule).toContain("saturate(1.5)");
        expect(frostedMenuRule).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(frostedMenuRule).not.toContain("!important");

        const frostedInfoStart = supportsBlock.indexOf(infoSelector);
        expect(frostedInfoStart).toBeGreaterThanOrEqual(0);
        const frostedInfoRule = supportsBlock.slice(
            frostedInfoStart,
            supportsBlock.indexOf("}", frostedInfoStart) + 1,
        );
        expect(frostedInfoRule).toContain(
            "var(--skynet-menu-alpha-light, 76%)",
        );
        // Dark InfoPopover stays anchored to --color-background-popover (no white wash) for WCAG AA secondary text.
        expect(frostedInfoRule).toContain("var(--color-background-popover)");
        expect(frostedInfoRule).toContain(
            "var(--skynet-popover-alpha-dark, 82%)",
        );
        expect(frostedInfoRule).toContain(
            "blur(var(--skynet-menu-blur, 36px))",
        );
        expect(frostedInfoRule).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(frostedInfoRule).not.toContain("!important");

        // 2. Shared rules never leak into bare global .astryx-popover or [role="menu"] selectors.
        expect(css).not.toMatch(/^\s*\.astryx-popover\s*\{/m);
        expect(css).not.toMatch(/^\s*\[role="menu"\]\s*\{/m);

        // 3. All three accessibility solid fallbacks exist after @supports for BOTH menus and InfoPopovers.
        const afterSupports = css.slice(
            css.indexOf(supportsBlock) + supportsBlock.length,
        );
        expect(afterSupports).toContain(
            ':root[data-reduce-transparency="true"]',
        );
        expect(afterSupports).toContain(menuSelector);
        expect(afterSupports).toContain(infoSelector);
        expect(afterSupports).toContain("var(--color-background-popover)");
        expect(afterSupports).toContain("backdrop-filter: none");
        expect(afterSupports).not.toContain("!important");

        const reducedMedia = extractBlock(
            afterSupports,
            "@media (prefers-reduced-transparency: reduce)",
        );
        expect(reducedMedia).toContain(menuSelector);
        expect(reducedMedia).toContain(infoSelector);
        expect(reducedMedia).toContain("var(--color-background-popover)");
        expect(reducedMedia).toContain("backdrop-filter: none");

        const contrastMedia = extractBlock(
            afterSupports,
            "@media (prefers-contrast: more)",
        );
        expect(contrastMedia).toContain(menuSelector);
        expect(contrastMedia).toContain(infoSelector);
        expect(contrastMedia).toContain(
            ':root[data-reduce-transparency="true"]',
        );
        expect(contrastMedia).toContain("var(--color-background-popover)");
        expect(contrastMedia).toContain("var(--color-border-emphasized");
        expect(contrastMedia).toContain("backdrop-filter: none");

        // 4. High-contrast fallback in launcher.css explicitly resets inactive split-pane capsules to opacity: 1.
        const launcherContrast = extractBlock(
            launcherCss.slice(
                launcherCss.indexOf(
                    "macOS Window Toolbars & Spotlight Palette",
                ),
            ),
            "@media (prefers-contrast: more)",
        );
        expect(launcherContrast).toContain(
            '[data-pane-toolbar][data-split-pane="true"][data-active-pane="false"]',
        );
        expect(launcherContrast).toContain('[data-toolbar-capsule="start"]');
        expect(launcherContrast).toContain('[data-toolbar-capsule="end"]');
        expect(launcherContrast).toContain(".astryx-overflow-list");
        expect(launcherContrast).toContain("opacity: 1");
    });

    it("keeps macOS workspace chrome and shared viewport tokens free of hardcoded hex and StyleX hashes with full a11y fallbacks", () => {
        const stripComments = (source: string) =>
            source.replace(/\/\*[\s\S]*?\*\//g, "");
        const launcherCss = readFileSync(
            new URL("../packages/workspace/src/launcher.css", import.meta.url),
            "utf8",
        );
        const chromeSectionIndex = launcherCss.indexOf(
            "macOS Window Toolbars & Spotlight Palette",
        );
        expect(chromeSectionIndex).toBeGreaterThan(0);
        const chromeCss = stripComments(
            launcherCss.slice(
                launcherCss.indexOf("*/", chromeSectionIndex) + 2,
            ),
        );
        expect(chromeCss).not.toContain('[role="toolbar"][aria-label="桌面"]');
        expect(chromeCss).toContain(".skynet-pane-toolbar");
        expect(chromeCss).toContain('[data-toolbar-capsule="start"]');
        expect(chromeCss).toContain('[data-toolbar-capsule="end"]');
        expect(chromeCss).toContain('[data-window-drag-region="true"]');
        expect(chromeCss).toContain('[data-macos-login-card="true"]');
        expect(chromeCss).toContain('[data-workspace-overlay="split-preview"]');
        expect(chromeCss).toContain(
            '[data-workspace-overlay="placement-preview"]',
        );
        expect(chromeCss).toContain("dialog[data-command-palette]");
        expect(chromeCss).toContain(':root[data-reduce-transparency="true"]');
        expect(chromeCss).toContain(
            "@media (prefers-reduced-transparency: reduce)",
        );
        expect(chromeCss).toContain("@media (prefers-contrast: more)");
        expect(chromeCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(chromeCss).not.toContain("!important");
        expect(chromeCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);

        const uiGlassCss = stripComments(
            readFileSync(
                new URL("../packages/ui/src/glass.css", import.meta.url),
                "utf8",
            ),
        );
        expect(uiGlassCss).toContain('[data-liquid-glass="true"]');
        expect(uiGlassCss).toContain(
            '[data-liquid-glass="true"][data-glass-surface="webgl"]',
        );
        expect(uiGlassCss).toContain(':root[data-reduce-transparency="true"]');
        expect(uiGlassCss).toContain(
            "@media (prefers-reduced-transparency: reduce)",
        );
        expect(uiGlassCss).toContain("@media (prefers-contrast: more)");
        expect(uiGlassCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(uiGlassCss).not.toContain("!important");
        expect(uiGlassCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);

        const uiRegionCss = stripComments(
            readFileSync(
                new URL(
                    "../packages/ui/src/liquidGlassRegion.css",
                    import.meta.url,
                ),
                "utf8",
            ),
        );
        expect(uiRegionCss).toContain("[data-liquid-glass-region]");
        expect(uiRegionCss).toContain("[data-liquid-glass-canvas]");
        expect(uiRegionCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(uiRegionCss).not.toContain("!important");
        expect(uiRegionCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);

        const viewportCss = readFileSync(
            new URL("../packages/app-sdk/src/viewport.css", import.meta.url),
            "utf8",
        );
        const macosSectionIndex = viewportCss.indexOf(
            "macOS 27 Unified Surface",
        );
        expect(macosSectionIndex).toBeGreaterThan(0);
        const macosCss = stripComments(
            viewportCss.slice(viewportCss.indexOf("*/", macosSectionIndex) + 2),
        );
        expect(macosCss).toContain("--focus-outline-color");
        expect(macosCss).toContain(
            '.astryx-side-nav-item[data-selected="selected"]',
        );
        expect(macosCss).toContain(
            '.astryx-text-input:has(> input[type="search"])',
        );
        expect(macosCss).toContain('[data-macos-group="true"]');
        expect(macosCss).toContain("@media (prefers-contrast: more)");
        expect(macosCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(macosCss).not.toContain("!important");
        expect(macosCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);
    });
});
