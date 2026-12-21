import {
    validateUsername,
    type Appearance,
    type AppSnapshot,
    type AppSummary,
    type HostCapabilities,
    type Wallpaper,
} from "@skynet/contracts";

export { validateUsername };
import type { Section } from "./runtime";

export type SettingsGroup = "personalization" | "system";

export interface SectionMeta {
    id: Section;
    label: string;
    group: SettingsGroup;
    keywords: string[];
}

export interface SettingSearchEntry {
    id: string;
    section: Section;
    label: string;
    sectionLabel: string;
    keywords: string[];
}

export interface OnlineNode {
    app_id: string;
    name: string;
    version: string;
}

export interface ManageableApplication {
    id: string;
    name: string;
}

const BUILTIN_MANAGEABLE_APPLICATIONS: ReadonlyArray<ManageableApplication> = [
    { id: "app-center", name: "应用中心" },
    { id: "agent", name: "Agent" },
];

export function buildManageableApplications(
    accounts: ReadonlyArray<{ app_admin_ids?: ReadonlyArray<string> }>,
    installedApps: ReadonlyArray<Pick<AppSummary, "id" | "name">> = [],
): ManageableApplication[] {
    const installedNames = new Map<string, string>();
    for (const entry of installedApps) {
        const id = entry.id.trim();
        const name = entry.name.trim();
        if (id && name) installedNames.set(id, name);
    }

    const builtinIds = new Set<string>();
    const builtins = BUILTIN_MANAGEABLE_APPLICATIONS.map((entry) => {
        builtinIds.add(entry.id);
        return {
            id: entry.id,
            name: installedNames.get(entry.id) ?? entry.name,
        };
    });

    const extraIds = new Set<string>();
    for (const account of accounts) {
        for (const rawId of account.app_admin_ids ?? []) {
            const id = rawId.trim();
            if (id && !builtinIds.has(id)) extraIds.add(id);
        }
    }

    const extras = [...extraIds]
        .sort((a, b) => a.localeCompare(b))
        .map((id) => ({
            id,
            name: installedNames.get(id) ?? id,
        }));

    return [...builtins, ...extras];
}

export interface AboutAppRow extends Record<string, unknown> {
    id: string;
    name: string;
    localVersion: string;
    serverVersion: string;
    installed: boolean;
    statusLabel: string;
    statusVariant: "neutral" | "success" | "warning" | "error" | "info";
}

export type SettingsAppFilter = "all" | "builtin" | "installed" | "failed";

export const SETTINGS_GROUPS: ReadonlyArray<{
    id: SettingsGroup;
    title: string;
}> = [
    { id: "personalization", title: "个性化" },
    { id: "system", title: "系统" },
];

export const SETTINGS_SECTIONS: ReadonlyArray<SectionMeta> = [
    {
        id: "appearance",
        label: "外观与显示",
        group: "personalization",
        keywords: [
            "外观",
            "主题",
            "浅色",
            "深色",
            "壁纸",
            "海岸",
            "暮色",
            "森林",
            "动态效果",
            "减少动态效果",
            "appearance",
            "theme",
            "wallpaper",
            "motion",
        ],
    },
    {
        id: "apps",
        label: "应用",
        group: "system",
        keywords: [
            "应用",
            "应用管理",
            "权限",
            "网络访问",
            "apps",
            "permissions",
        ],
    },
    {
        id: "users",
        label: "用户管理",
        group: "system",
        keywords: ["账号", "用户", "权限", "注册", "管理员", "users"],
    },
    {
        id: "about",
        label: "关于",
        group: "system",
        keywords: ["关于", "版本", "诊断", "gateway", "about", "version"],
    },
];

export const SETTING_SEARCH_ENTRIES: ReadonlyArray<SettingSearchEntry> = [
    {
        id: "appearance-mode",
        section: "appearance",
        label: "外观模式",
        sectionLabel: "外观与显示",
        keywords: [
            "外观",
            "主题",
            "浅色",
            "深色",
            "暗色",
            "跟随系统",
            "dark",
            "light",
            "theme",
        ],
    },
    {
        id: "wallpaper-choice",
        section: "appearance",
        label: "桌面壁纸",
        sectionLabel: "外观与显示",
        keywords: [
            "壁纸",
            "背景",
            "桌面",
            "海岸",
            "暮色",
            "森林",
            "wallpaper",
            "coast",
            "dusk",
            "forest",
        ],
    },
    {
        id: "reduce-motion",
        section: "appearance",
        label: "减少动态效果",
        sectionLabel: "外观与显示",
        keywords: [
            "减少动态效果",
            "动态效果",
            "动画",
            "辅助功能",
            "motion",
            "reduce",
        ],
    },
    {
        id: "installed-apps",
        section: "apps",
        label: "应用与权限",
        sectionLabel: "应用",
        keywords: [
            "应用管理",
            "已安装应用",
            "权限",
            "网络访问",
            "apps",
            "permissions",
        ],
    },
    {
        id: "user-management",
        section: "users",
        label: "用户与权限",
        sectionLabel: "用户管理",
        keywords: ["用户", "账号", "注册", "管理员", "users"],
    },
    {
        id: "about-versions",
        section: "about",
        label: "版本与诊断",
        sectionLabel: "关于",
        keywords: [
            "关于",
            "版本",
            "gateway",
            "诊断",
            "平台",
            "about",
            "version",
        ],
    },
];

export const APPEARANCE_OPTIONS: ReadonlyArray<{
    value: Appearance;
    label: string;
}> = [
    { value: "light", label: "浅色" },
    { value: "dark", label: "深色" },
    { value: "system", label: "跟随系统" },
];

export const WALLPAPER_OPTIONS: ReadonlyArray<{
    value: Wallpaper;
    label: string;
}> = [
    { value: "coast", label: "海岸" },
    { value: "dusk", label: "暮色" },
    { value: "forest", label: "森林" },
];

export function sectionMeta(section: Section): SectionMeta {
    return (
        SETTINGS_SECTIONS.find((item) => item.id === section) ??
        SETTINGS_SECTIONS[0]
    );
}

export function wallpaperMeta(wallpaper: Wallpaper) {
    return (
        WALLPAPER_OPTIONS.find((item) => item.value === wallpaper) ??
        WALLPAPER_OPTIONS[0]
    );
}

export function appearanceMeta(appearance: Appearance) {
    return (
        APPEARANCE_OPTIONS.find((item) => item.value === appearance) ??
        APPEARANCE_OPTIONS[0]
    );
}

export const SYSTEM_ROLE_OPTIONS: ReadonlyArray<{
    value: "user" | "admin" | "super_admin";
    label: string;
}> = [
    { value: "user", label: "普通用户" },
    { value: "admin", label: "系统管理员" },
    { value: "super_admin", label: "超级管理员" },
];

const SYSTEM_ROLE_LABELS: Record<string, string> = Object.fromEntries(
    SYSTEM_ROLE_OPTIONS.map((option) => [option.value, option.label]),
);

export function roleLabel(role: string): string {
    return SYSTEM_ROLE_LABELS[role] ?? role;
}

export function formatServerHost(rawUrl?: string): string {
    const trimmed = rawUrl?.trim() ?? "";
    if (!trimmed) return "";
    try {
        const parsed = new URL(trimmed);
        return parsed.host || trimmed;
    } catch {
        return trimmed;
    }
}

export function searchSettings(query: string): SettingSearchEntry[] {
    const tokens = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    if (!tokens.length) return [];
    return SETTING_SEARCH_ENTRIES.filter((entry) => {
        const haystack = [entry.label, entry.sectionLabel, ...entry.keywords]
            .join(" ")
            .toLowerCase();
        return tokens.every((token) => haystack.includes(token));
    });
}

export function filterSettingsApps(
    apps: ReadonlyArray<AppSummary>,
    query: string,
    filter: SettingsAppFilter,
): AppSummary[] {
    const tokens = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    return apps.filter((entry) => {
        if (filter === "builtin" && entry.source !== "builtin") return false;
        if (filter === "installed" && entry.source === "builtin") return false;
        if (filter === "failed" && entry.status !== "failed") return false;
        if (!tokens.length) return true;
        const haystack =
            `${entry.name} ${entry.id} ${entry.version} ${entry.description ?? ""}`.toLowerCase();
        return tokens.every((token) => haystack.includes(token));
    });
}

export function filterAboutRows(
    rows: ReadonlyArray<AboutAppRow>,
    query: string,
): AboutAppRow[] {
    const tokens = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    if (!tokens.length) return [...rows];
    return rows.filter((row) => {
        const haystack =
            `${row.name} ${row.id} ${row.localVersion} ${row.serverVersion} ${row.statusLabel}`.toLowerCase();
        return tokens.every((token) => haystack.includes(token));
    });
}

export function formatVersion(version?: string, build?: string): string {
    const cleanVersion = version?.trim();
    if (!cleanVersion) return "未上报";
    const cleanBuild = build?.trim();
    return cleanBuild ? `${cleanVersion}+${cleanBuild}` : cleanVersion;
}

export function appStatusMeta(status: AppSummary["status"]): {
    label: string;
    dotVariant: "success" | "accent" | "neutral" | "error";
    badgeVariant: "success" | "info" | "neutral" | "error";
    pulsing: boolean;
} {
    switch (status) {
        case "running":
            return {
                label: "运行中",
                dotVariant: "success",
                badgeVariant: "success",
                pulsing: false,
            };
        case "starting":
            return {
                label: "正在启动",
                dotVariant: "accent",
                badgeVariant: "info",
                pulsing: true,
            };
        case "failed":
            return {
                label: "运行异常",
                dotVariant: "error",
                badgeVariant: "error",
                pulsing: false,
            };
        default:
            return {
                label: "未运行",
                dotVariant: "neutral",
                badgeVariant: "neutral",
                pulsing: false,
            };
    }
}

export function groupApps(apps: ReadonlyArray<AppSummary>) {
    return {
        builtin: apps.filter((entry) => entry.source === "builtin"),
        installed: apps.filter((entry) => entry.source !== "builtin"),
    };
}

export function platformLabel(platform?: HostCapabilities["platform"]): string {
    switch (platform) {
        case "macos":
            return "macOS";
        case "ios":
            return "iOS";
        case "android":
            return "Android";
        case "windows":
            return "Windows";
        case "linux":
            return "Linux";
        case "web":
            return "Web";
        default:
            return "未知平台";
    }
}

export function isolationLabel(
    isolation?: HostCapabilities["runtimeIsolation"],
): string {
    switch (isolation) {
        case "process":
            return "独立进程隔离";
        case "in-process":
            return "进程内独立 VM 隔离";
        case "worker":
            return "Worker 隔离";
        case "remote":
            return "远程隔离";
        default:
            return "未上报";
    }
}

export function capabilitiesSummary(capabilities?: HostCapabilities): string {
    if (!capabilities) return "未上报";
    const parts = [
        capabilities.splitView ? "支持分屏" : "单窗模式",
        capabilities.installApplications ? "允许安装扩展应用" : "仅内置应用",
    ];
    return parts.join(" · ");
}

export function buildAboutAppRows(
    apps: ReadonlyArray<AppSummary>,
    online: ReadonlyArray<OnlineNode> | undefined,
    loading: boolean,
    hasError: boolean,
): AboutAppRow[] {
    const servers = new Map((online ?? []).map((node) => [node.app_id, node]));
    const installed = new Map(apps.map((entry) => [entry.id, entry]));
    const ids = [...new Set([...installed.keys(), ...servers.keys()])].sort();
    return ids.map((id) => {
        const local = installed.get(id);
        const server = servers.get(id);
        const name = local?.name ?? server?.name ?? id;
        const localVersion = local
            ? formatVersion(local.version, local.build)
            : "未安装";

        let serverVersion = server?.version?.trim() || "未上报";
        let statusLabel = "在线";
        let statusVariant: AboutAppRow["statusVariant"] = "success";

        if (!server && id === "settings") {
            serverVersion = "仅本机";
            statusLabel = "本机内置";
            statusVariant = "neutral";
        } else if (!server && loading) {
            serverVersion = "正在读取…";
            statusLabel = "读取中";
            statusVariant = "info";
        } else if (!server && hasError) {
            serverVersion = "读取失败";
            statusLabel = "检查失败";
            statusVariant = "error";
        } else if (!server && online !== undefined) {
            serverVersion = "未发现在线服务";
            statusLabel = "未在线";
            statusVariant = "warning";
        } else if (!local && server) {
            statusLabel = "仅服务端";
            statusVariant = "info";
        }

        return {
            id,
            name,
            localVersion,
            serverVersion,
            installed: Boolean(local),
            statusLabel,
            statusVariant,
        };
    });
}

export function formatDiagnosticSummary(input: {
    about?: AppSnapshot["about"];
    capabilities?: HostCapabilities;
    rows: ReadonlyArray<AboutAppRow>;
}): string {
    const lines = [
        "Skynet Agent 环境与版本信息",
        `宿主客户端: ${formatVersion(input.about?.clientVersion, input.about?.build)}`,
        `Gateway 服务端: ${input.about?.gatewayVersion?.trim() || "未上报"}`,
        `运行平台: ${platformLabel(input.capabilities?.platform)} (${isolationLabel(input.capabilities?.runtimeIsolation)})`,
        `系统能力: ${capabilitiesSummary(input.capabilities)}`,
    ];
    if (input.rows.length) {
        lines.push("", "子应用版本:");
        for (const row of input.rows) {
            lines.push(
                `- ${row.name} (${row.id}): 客户端 ${row.localVersion} / 服务端 ${row.serverVersion}`,
            );
        }
    }
    return lines.join("\n");
}
