import { describe, it, expect } from "vitest";
import type { AppSummary, HostSnapshot, Workspace } from "@skynet/contracts";
import { visiblePanes } from "../packages/workspace/src/Workspace";
import {
    insertionBefore,
    launcherDragCenter,
    previewPlacement,
} from "../packages/workspace/src/launcherLayout";
import {
    activePaneId,
    buildWorkspaceCommands,
    defaultOverviewViewMode,
    dockMetrics,
    filterAndSortOverviewApps,
    filterWorkspaceCommands,
    formatAccountSummary,
    formatServerHost,
    isOverviewSplitApp,
    overviewFilterCounts,
    overviewSplitPlan,
    parseServerAddress,
    splitRatioPercentages,
    validateLoginInput,
    validateUsername,
} from "../packages/workspace/src/presentation";
import { collectShellOverlays } from "../packages/workspace/src/overlays";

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
            parseServerAddress("http://skynet-18788.localhost:18788", {
                isFixed: true,
            }),
        ).toEqual({
            ok: true,
            origin: "http://skynet-18788.localhost:18788",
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

    it("collects tooltip and dialog overlays with non-capturing tooltips", () => {
        const makeEl = ({
            tag = "DIV",
            role = null as string | null,
            popover = null as string | null,
            popoverOpen = false,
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
                          : null,
                hasAttribute: (name: string) =>
                    (name === "popover" && popover !== null) ||
                    (name === "open" && tag === "DIALOG"),
                contains: () => false,
                querySelector: () => null,
                closest: () => null,
                matches: (sel: string) => {
                    if (sel === ":popover-open") return popoverOpen;
                    if (sel === "dialog[open]") return tag === "DIALOG";
                    if (sel === 'dialog[open], [role="menu"]')
                        return tag === "DIALOG" || role === "menu";
                    if (sel === '[role="tooltip"], [data-toast-id]')
                        return role === "tooltip";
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
        const dialog = makeEl({
            tag: "DIALOG",
            rect: { left: 100, top: 80, width: 320, height: 240 },
            radius: 12,
        });
        const fakeDoc = {
            querySelectorAll: () => [tooltip, closedPopover, dialog],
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
        expect(overlays).toHaveLength(2);
        expect(overlays[0]).toMatchObject({
            x: 10,
            y: 20,
            width: 100,
            height: 32,
            capture: false,
        });
        expect(overlays[1]).toMatchObject({
            x: 100,
            y: 80,
            width: 320,
            height: 240,
            capture: true,
        });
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

    it("scales Dock icons proportionally at 320px with 7-10 pinned apps without overflow", () => {
        for (const count of [7, 8, 9, 10]) {
            const { iconSize, slotHalfGap } = dockMetrics(320, count);
            expect(iconSize).toBeGreaterThanOrEqual(24);
            expect(slotHalfGap).toBe(3);
            expect(
                count * (iconSize + slotHalfGap * 2) + 20,
            ).toBeLessThanOrEqual(320);
        }
        expect(dockMetrics(1024, 4)).toEqual({ iconSize: 60, slotHalfGap: 6 });
    });

    it("omits orphan separators when account url is empty", () => {
        expect(formatAccountSummary("alice", "")).toBe("alice");
        expect(formatAccountSummary("alice", "http://127.0.0.1:18787")).toBe(
            "alice · 127.0.0.1:18787",
        );
    });
});
