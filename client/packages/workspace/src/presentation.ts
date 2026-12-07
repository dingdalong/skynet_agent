import type {
    AppSummary,
    HostSnapshot,
    Json,
    Workspace,
    WorkspaceCommandName,
} from "@skynet/contracts";
import type { SearchableItem } from "@astryxdesign/core/Typeahead";
import type { Placement } from "./geometry";

export type ServerAddressResult =
    | {
          ok: true;
          origin: string;
          isLoopback: boolean;
          isSecure: boolean;
      }
    | {
          ok: false;
          error: string;
      };

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "[::1]"]);
const MAX_SERVER_ADDRESS_BYTES = 4096;

function hasControlOrWhitespace(value: string): boolean {
    for (let i = 0; i < value.length; i++) {
        const code = value.charCodeAt(i);
        if (code <= 0x20 || code === 0x7f) return true;
    }
    return false;
}

function hasEmptyPort(authority: string): boolean {
    if (authority.startsWith("[")) {
        const end = authority.indexOf("]");
        return end >= 0 && authority.slice(end + 1) === ":";
    }
    return authority.endsWith(":");
}

export function parseServerAddress(
    rawUrl: string,
    options?: { isFixed?: boolean },
): ServerAddressResult {
    const trimmed = rawUrl.trim();
    if (!trimmed) {
        return { ok: false, error: "请输入服务器地址" };
    }
    if (
        new TextEncoder().encode(trimmed).length > MAX_SERVER_ADDRESS_BYTES ||
        hasControlOrWhitespace(trimmed)
    ) {
        return { ok: false, error: "请填写有效的服务器域名或 https:// 地址" };
    }

    const hasScheme = trimmed.includes("://");
    let explicitScheme: "http:" | "https:" | undefined;
    let authority: string;
    let rawPath = "";

    if (hasScheme) {
        const schemeEnd = trimmed.indexOf("://");
        const rawScheme = trimmed.slice(0, schemeEnd).toLowerCase();
        if (rawScheme !== "http" && rawScheme !== "https") {
            return {
                ok: false,
                error: "请填写服务器域名或 https:// 地址（仅本机允许 http://）",
            };
        }
        explicitScheme = `${rawScheme}:` as "http:" | "https:";
        const rest = trimmed.slice(schemeEnd + 3);
        if (rest.includes("?") || rest.includes("#")) {
            return {
                ok: false,
                error: "请填写有效的服务器域名或 https:// 地址",
            };
        }
        const slashIndex = rest.indexOf("/");
        authority = slashIndex >= 0 ? rest.slice(0, slashIndex) : rest;
        rawPath = slashIndex >= 0 ? rest.slice(slashIndex) : "";
    } else {
        if (
            trimmed.includes("?") ||
            trimmed.includes("#") ||
            trimmed.includes("@")
        ) {
            return {
                ok: false,
                error: "请填写有效的服务器域名或 https:// 地址",
            };
        }
        const slashIndex = trimmed.indexOf("/");
        authority = slashIndex >= 0 ? trimmed.slice(0, slashIndex) : trimmed;
        rawPath = slashIndex >= 0 ? trimmed.slice(slashIndex) : "";
    }

    if (rawPath !== "" && rawPath !== "/") {
        return {
            ok: false,
            error: "服务器地址无需填写路径，请填写域名或 https:// 地址",
        };
    }

    if (!authority || authority.includes("@") || hasEmptyPort(authority)) {
        return { ok: false, error: "请填写有效的服务器域名或 https:// 地址" };
    }

    let probe: URL;
    try {
        probe = new URL(`${explicitScheme ?? "https:"}//${authority}`);
    } catch {
        return { ok: false, error: "请填写有效的服务器域名或 https:// 地址" };
    }

    if (
        !probe.hostname ||
        probe.username ||
        probe.password ||
        probe.search ||
        probe.hash
    ) {
        return { ok: false, error: "请填写有效的服务器域名或 https:// 地址" };
    }

    const host = probe.hostname.toLowerCase();
    const isLoopback = LOOPBACK_HOSTS.has(host);
    const scheme = explicitScheme ?? (isLoopback ? "http:" : "https:");

    if (scheme === "http:" && !isLoopback && !options?.isFixed) {
        return {
            ok: false,
            error: "远程服务器请填写域名或 https:// 地址（仅本机允许 http://）",
        };
    }

    let parsed: URL;
    try {
        parsed = new URL(`${scheme}//${authority}`);
    } catch {
        return { ok: false, error: "请填写有效的服务器域名或 https:// 地址" };
    }

    if (parsed.port) {
        const portNum = Number(parsed.port);
        if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
            return {
                ok: false,
                error: "请填写有效的服务器域名或 https:// 地址",
            };
        }
    }

    return {
        ok: true,
        origin: parsed.origin,
        isLoopback,
        isSecure: scheme === "https:",
    };
}

export type LoginValidation = {
    valid: boolean;
    url: string;
    username: string;
    errors: {
        url?: string;
        username?: string;
    };
};

export function validateUsername(rawUsername: string): string | undefined {
    const username = rawUsername.trim();
    if (!username) {
        return "请输入用户名";
    }
    const chars = Array.from(username);
    if (chars.length > 32) {
        return "用户名长度不能超过 32 个字符";
    }
    for (const ch of chars) {
        const code = ch.codePointAt(0) ?? 0;
        if (code <= 0x1f || code === 0x7f) {
            return "用户名不能包含控制字符";
        }
    }
    return undefined;
}

export function validateLoginInput(
    rawUrl: string,
    rawUsername: string,
    options?: { isFixed?: boolean },
): LoginValidation {
    const trimmedUrl = rawUrl.trim();
    const username = rawUsername.trim();
    const errors: LoginValidation["errors"] = {};
    const parsed = parseServerAddress(trimmedUrl, options);
    if (!parsed.ok) {
        errors.url = parsed.error;
    }
    const usernameError = validateUsername(rawUsername);
    if (usernameError) {
        errors.username = usernameError;
    }
    return {
        valid: !errors.url && !errors.username,
        url: parsed.ok ? parsed.origin : trimmedUrl,
        username,
        errors,
    };
}

export function formatAccountSummary(
    username: string,
    rawUrl?: string,
): string {
    const host = rawUrl ? formatServerHost(rawUrl) : "";
    return [username.trim(), host].filter(Boolean).join(" · ");
}

export function dockMetrics(
    dockRowWidth: number,
    visibleDockCount: number,
    defaultIconSize = 60,
): { iconSize: number; slotHalfGap: number } {
    const count = Math.max(1, visibleDockCount);
    if (dockRowWidth <= 0) {
        return { iconSize: defaultIconSize, slotHalfGap: 6 };
    }
    const cardPadding = 20;
    const wideSlotHalfGap = 6;
    const wideSize = Math.floor(
        (dockRowWidth - cardPadding - count * wideSlotHalfGap * 2) / count,
    );
    if (wideSize >= 36) {
        return {
            iconSize: Math.min(defaultIconSize, wideSize),
            slotHalfGap: wideSlotHalfGap,
        };
    }
    const compactSlotHalfGap = 3;
    const compactSize = Math.floor(
        (dockRowWidth - cardPadding - count * compactSlotHalfGap * 2) / count,
    );
    return {
        iconSize: Math.max(24, Math.min(defaultIconSize, compactSize)),
        slotHalfGap: compactSlotHalfGap,
    };
}

export function formatServerHost(rawUrl: string): string {
    const trimmed = rawUrl.trim();
    if (!trimmed) return "";
    try {
        const parsed = new URL(trimmed);
        return parsed.host || trimmed;
    } catch {
        return trimmed;
    }
}

export function activePaneId(
    workspace: Workspace,
    visible: (string | null)[],
): string | null {
    const visibleApps = visible.filter((id): id is string => Boolean(id));
    if (!visibleApps.length) return null;
    const recentHit = workspace.recent.find((id) => visibleApps.includes(id));
    return recentHit ?? visibleApps[0];
}

export function splitRatioPercentages(
    ratio: number,
    collapse?: Placement,
): { left: number; right: number; label: string; collapsing: boolean } {
    if (collapse === "left") {
        return {
            left: 0,
            right: 100,
            label: "松手收起左侧",
            collapsing: true,
        };
    }
    if (collapse === "right") {
        return {
            left: 100,
            right: 0,
            label: "松手收起右侧",
            collapsing: true,
        };
    }
    const clamped = Math.max(0, Math.min(1, ratio));
    const left = Math.round(clamped * 100);
    const right = 100 - left;
    return {
        left,
        right,
        label: `${left}% · ${right}%`,
        collapsing: false,
    };
}

export type CommandStep = {
    name: WorkspaceCommandName;
    input?: Record<string, Json>;
};

export function overviewSplitPlan(
    workspace: Workspace,
    appId: string,
): CommandStep[] {
    if (
        workspace.panes.length === 2 &&
        workspace.panes.includes(appId) &&
        !workspace.panes.includes(null)
    ) {
        return [{ name: "restore", input: { appId } }];
    }
    const partner =
        workspace.panes.find((id) => id !== null && id !== appId) ??
        workspace.recent.find((id) => id !== appId);
    if (partner) {
        return [
            { name: "split", input: { appId: partner, edge: "left" } },
            { name: "open", input: { appId } },
        ];
    }
    return [{ name: "split", input: { appId, edge: "left" } }];
}

export type PaletteAction =
    | { kind: "steps"; steps: CommandStep[] }
    | { kind: "closeAll" }
    | { kind: "requestLogout" };

export type WorkspaceCommandIcon =
    | "home"
    | "overview"
    | "split"
    | "swap"
    | "balance"
    | "collapse"
    | "closeAll"
    | "logout";

export type WorkspaceCommandAux = {
    group: "应用" | "工作区" | "账号";
    description?: string;
    shortcut?: string;
    badge?: string;
    keywords: string[];
    app?: AppSummary;
    icon?: WorkspaceCommandIcon;
    action: PaletteAction;
};

export type WorkspaceCommandItem = SearchableItem<WorkspaceCommandAux>;

export function buildWorkspaceCommands(
    snapshot: HostSnapshot,
    options: { wide: boolean; activePane: string | null },
): WorkspaceCommandItem[] {
    const { workspace, apps, capabilities, user } = snapshot;
    const { wide, activePane } = options;
    const canSplit = wide && capabilities.splitView;
    const running = new Set(workspace.recent);
    const visibleApps = new Set(
        workspace.mode === "apps"
            ? workspace.panes.filter((id): id is string => Boolean(id))
            : [],
    );
    const items: WorkspaceCommandItem[] = [];

    for (const app of apps) {
        const isVisible = visibleApps.has(app.id);
        const isRunning = running.has(app.id);
        const isActive = workspace.mode === "apps" && activePane === app.id;
        items.push({
            id: `app:open:${app.id}`,
            label: `打开 ${app.name}`,
            auxiliaryData: {
                group: "应用",
                description: isActive
                    ? "当前活动面板"
                    : isVisible
                      ? "切换到此分屏面板"
                      : isRunning
                        ? "从后台恢复"
                        : "启动应用",
                badge: isRunning ? "运行中" : undefined,
                keywords: [app.id, app.name, "open", "打开", "应用"],
                app,
                action: {
                    kind: "steps",
                    steps: [
                        {
                            name: isRunning ? "restore" : "open",
                            input: { appId: app.id },
                        },
                    ],
                },
            },
        });
    }

    if (canSplit && workspace.mode === "apps" && activePane) {
        for (const app of apps) {
            if (app.id === activePane || visibleApps.has(app.id)) continue;
            const hasEmptySlot =
                workspace.panes.length === 2 && workspace.panes.includes(null);
            const steps: CommandStep[] = hasEmptySlot
                ? [{ name: "open", input: { appId: app.id } }]
                : [
                      {
                          name: "split",
                          input: { appId: activePane, edge: "left" },
                      },
                      { name: "open", input: { appId: app.id } },
                  ];
            items.push({
                id: `app:split:${app.id}`,
                label: `与 ${app.name} 并排分屏`,
                auxiliaryData: {
                    group: "应用",
                    description: "在右侧打开并保持当前应用可见",
                    keywords: [app.id, app.name, "split", "分屏", "并排"],
                    app,
                    icon: "split",
                    action: { kind: "steps", steps },
                },
            });
        }
    }

    if (workspace.mode !== "desktop") {
        items.push({
            id: "workspace:home",
            label: "返回桌面",
            auxiliaryData: {
                group: "工作区",
                description: "回到主屏幕与应用网格",
                shortcut: "mod+shift+h",
                keywords: ["home", "desktop", "桌面", "主屏幕", "返回"],
                icon: "home",
                action: { kind: "steps", steps: [{ name: "home" }] },
            },
        });
    }

    if (workspace.mode !== "overview") {
        items.push({
            id: "workspace:overview",
            label: "后台应用",
            auxiliaryData: {
                group: "工作区",
                description: workspace.recent.length
                    ? `查看 ${workspace.recent.length} 个运行中的应用`
                    : "查看后台应用列表",
                shortcut: "mod+e",
                keywords: ["overview", "recent", "后台", "切换", "任务"],
                icon: "overview",
                action: { kind: "steps", steps: [{ name: "overview" }] },
            },
        });
    }

    if (canSplit && workspace.mode === "apps") {
        if (workspace.panes.length === 1 && activePane) {
            items.push({
                id: "workspace:split-start",
                label: "开启分屏",
                auxiliaryData: {
                    group: "工作区",
                    description: "将当前应用放到左侧并在右侧选择应用",
                    keywords: ["split", "分屏", "并排"],
                    icon: "split",
                    action: {
                        kind: "steps",
                        steps: [
                            {
                                name: "split",
                                input: { appId: activePane, edge: "left" },
                            },
                        ],
                    },
                },
            });
        } else if (workspace.panes.length === 2) {
            const emptyIndex = workspace.panes.indexOf(null);
            if (emptyIndex >= 0) {
                items.push({
                    id: "workspace:split-cancel",
                    label: "取消分屏",
                    auxiliaryData: {
                        group: "工作区",
                        description: "收起空白分屏区域并恢复单栏",
                        keywords: ["cancel", "collapse", "取消分屏", "单栏"],
                        icon: "collapse",
                        action: {
                            kind: "steps",
                            steps: [
                                {
                                    name: "collapse",
                                    input: {
                                        edge:
                                            emptyIndex === 0 ? "left" : "right",
                                    },
                                },
                            ],
                        },
                    },
                });
            } else {
                const leftApp = workspace.panes[0];
                if (leftApp) {
                    items.push({
                        id: "workspace:split-swap",
                        label: "交换左右分屏",
                        auxiliaryData: {
                            group: "工作区",
                            description: "对调当前两个并排应用的位置",
                            keywords: ["swap", "交换", "分屏", "左右"],
                            icon: "swap",
                            action: {
                                kind: "steps",
                                steps: [
                                    {
                                        name: "split",
                                        input: {
                                            appId: leftApp,
                                            edge: "right",
                                        },
                                    },
                                ],
                            },
                        },
                    });
                }
                if (Math.abs(workspace.ratio - 0.5) > 0.01) {
                    items.push({
                        id: "workspace:split-balance",
                        label: "恢复等宽分屏 (50% / 50%)",
                        auxiliaryData: {
                            group: "工作区",
                            description: "将左右两栏重置为均分宽度",
                            keywords: ["balance", "50", "等宽", "均分", "比例"],
                            icon: "balance",
                            action: {
                                kind: "steps",
                                steps: [
                                    { name: "resize", input: { ratio: 0.5 } },
                                ],
                            },
                        },
                    });
                }
                const collapseEdge: Placement =
                    workspace.panes[0] === activePane ? "right" : "left";
                items.push({
                    id: "workspace:split-exit",
                    label: "退出分屏（保留当前应用）",
                    auxiliaryData: {
                        group: "工作区",
                        description: "收起另一侧面板，回到单栏视图",
                        keywords: ["collapse", "single", "退出分屏", "单栏"],
                        icon: "collapse",
                        action: {
                            kind: "steps",
                            steps: [
                                {
                                    name: "collapse",
                                    input: { edge: collapseEdge },
                                },
                            ],
                        },
                    },
                });
            }
        }
    }

    if (workspace.recent.length > 0) {
        items.push({
            id: "workspace:close-all",
            label: "关闭全部后台应用",
            auxiliaryData: {
                group: "工作区",
                description: `关闭当前 ${workspace.recent.length.toLocaleString("zh-CN")} 个运行中的应用`,
                keywords: ["close", "clear", "全部关闭", "关闭"],
                icon: "closeAll",
                action: { kind: "closeAll" },
            },
        });
    }

    if (user) {
        items.push({
            id: "account:logout",
            label: "退出登录",
            auxiliaryData: {
                group: "账号",
                description: formatAccountSummary(user.username, user.url),
                keywords: ["logout", "signout", "退出", "登出", "账号"],
                icon: "logout",
                action: { kind: "requestLogout" },
            },
        });
    }

    return items;
}

export function filterWorkspaceCommands(
    items: WorkspaceCommandItem[],
    query: string,
): WorkspaceCommandItem[] {
    const tokens = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    if (!tokens.length) return items;
    return items.filter((item) => {
        const haystack = [
            item.label,
            item.auxiliaryData?.description ?? "",
            ...(item.auxiliaryData?.keywords ?? []),
        ]
            .join(" ")
            .toLowerCase();
        return tokens.every((token) => haystack.includes(token));
    });
}

export type OverviewFilter = "all" | "split" | "running" | "failed";

export function isOverviewSplitApp(
    workspace: Workspace,
    appId: string,
): boolean {
    return workspace.panes.length === 2 && workspace.panes.includes(appId);
}

export function overviewFilterCounts(
    apps: ReadonlyArray<AppSummary>,
    workspace: Workspace,
): Record<OverviewFilter, number> {
    let split = 0;
    let running = 0;
    let failed = 0;
    for (const app of apps) {
        if (isOverviewSplitApp(workspace, app.id)) split += 1;
        if (app.status === "running" || app.status === "starting") running += 1;
        if (app.status === "failed") failed += 1;
    }
    return { all: apps.length, split, running, failed };
}

export function filterAndSortOverviewApps(
    apps: ReadonlyArray<AppSummary>,
    workspace: Workspace,
    query: string,
    filter: OverviewFilter,
): AppSummary[] {
    const tokens = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    const filtered = apps.filter((app) => {
        if (filter === "split" && !isOverviewSplitApp(workspace, app.id))
            return false;
        if (
            filter === "running" &&
            app.status !== "running" &&
            app.status !== "starting"
        )
            return false;
        if (filter === "failed" && app.status !== "failed") return false;
        if (!tokens.length) return true;
        const haystack =
            `${app.name} ${app.id} ${app.description ?? ""}`.toLowerCase();
        return tokens.every((token) => haystack.includes(token));
    });
    // Pin active split-screen pair at the front while keeping MRU order inside each bucket.
    return [...filtered].sort((left, right) => {
        const leftSplit = isOverviewSplitApp(workspace, left.id) ? 0 : 1;
        const rightSplit = isOverviewSplitApp(workspace, right.id) ? 0 : 1;
        return leftSplit - rightSplit;
    });
}

export type OverviewViewMode = "cards" | "list" | "carousel" | "grid";

export function defaultOverviewViewMode(
    count: number,
    compact: boolean,
): OverviewViewMode {
    if (compact) return count >= 9 ? "grid" : "carousel";
    return count >= 9 ? "list" : "cards";
}
