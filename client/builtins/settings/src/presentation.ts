import {
    DEFAULT_GLASS_INTENSITY,
    formatReleaseVersion,
    normalizeGlassIntensity,
    validateUsername,
    type Appearance,
    type AppSnapshot,
    type AppSummary,
    type HostCapabilities,
    type SystemRole,
    type Wallpaper,
} from "@skynet/contracts";

export { validateUsername };
import type { Section } from "./runtime";

export interface SectionMeta {
    id: Section;
    label: string;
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

export interface PermissionsAccount {
    user_id: string;
    username: string;
    system_role: SystemRole;
    app_admin_ids?: string[];
}

export interface PermissionsAppChange {
    app_id: string;
    enabled: boolean;
}

export interface PermissionsSavePayload {
    user_id: string;
    expected_system_role: SystemRole;
    expected_app_admin_ids: string[];
    system_role?: SystemRole;
    app_admin_changes: PermissionsAppChange[];
}

export type PermissionsErrorKind =
    "conflict" | "uncertain" | "forbidden" | "error";

export function normalizeAppIdSet(ids?: ReadonlyArray<string>): string[] {
    const seen = new Set<string>();
    for (const raw of ids ?? []) {
        const trimmed = raw.trim();
        if (trimmed) seen.add(trimmed);
    }
    return [...seen].sort((a, b) => a.localeCompare(b));
}

export function sameAppIdSet(
    left?: ReadonlyArray<string>,
    right?: ReadonlyArray<string>,
): boolean {
    const a = normalizeAppIdSet(left);
    const b = normalizeAppIdSet(right);
    return a.length === b.length && a.every((item, idx) => item === b[idx]);
}

export function buildPermissionsSavePayload(input: {
    account: PermissionsAccount;
    canEditRole: boolean;
    draftRole: SystemRole;
    draftAppIds: ReadonlyArray<string>;
    manageableAppIds: ReadonlyArray<string>;
}): PermissionsSavePayload | null {
    const baselineRole = input.account.system_role;
    const baselineApps = normalizeAppIdSet(input.account.app_admin_ids);
    const baselineSet = new Set(baselineApps);
    const roleChanged = input.canEditRole && input.draftRole !== baselineRole;
    const effectiveRole = roleChanged ? input.draftRole : baselineRole;
    const changes: PermissionsAppChange[] = [];
    if (effectiveRole !== "super_admin") {
        const draftSet = new Set(normalizeAppIdSet(input.draftAppIds));
        const seen = new Set<string>();
        for (const rawId of input.manageableAppIds) {
            const appId = rawId.trim();
            if (!appId || seen.has(appId)) continue;
            seen.add(appId);
            const had = baselineSet.has(appId);
            const want = draftSet.has(appId);
            if (had !== want) {
                changes.push({ app_id: appId, enabled: want });
            }
        }
    }
    if (!roleChanged && changes.length === 0) return null;
    return {
        user_id: input.account.user_id,
        expected_system_role: baselineRole,
        expected_app_admin_ids: baselineApps,
        ...(roleChanged ? { system_role: input.draftRole } : {}),
        app_admin_changes: changes,
    };
}

export function accountMatchesPermissionsPayload(
    account: PermissionsAccount,
    payload: PermissionsSavePayload,
): boolean {
    const expectedRole = payload.system_role ?? payload.expected_system_role;
    if (account.system_role !== expectedRole) return false;
    const expectedApps = new Set(
        normalizeAppIdSet(payload.expected_app_admin_ids),
    );
    for (const change of payload.app_admin_changes) {
        if (change.enabled) expectedApps.add(change.app_id);
        else expectedApps.delete(change.app_id);
    }
    return sameAppIdSet(account.app_admin_ids, [...expectedApps]);
}

export function classifyPermissionsSaveError(
    message: string,
): PermissionsErrorKind {
    if (message.includes("权限已被他人更新")) return "conflict";
    if (/待确认|未确认|超时|已断开|已关闭|不可用|已失效/.test(message)) {
        return "uncertain";
    }
    if (
        /需要系统管理员权限|需要超级管理员权限|账号不可管理|登录会话已过期/.test(
            message,
        )
    ) {
        return "forbidden";
    }
    return "error";
}

export function formatPermissionsConflictDescription(detail: string): string {
    const trimmed = detail
        .trim()
        .replace(/^权限已被他人更新[，,：:。.\s]*/, "")
        .trim();
    return trimmed || "请先加载最新权限后再核对保存。";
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

export interface InfraMongoSummary {
    mode: string;
    host: string;
    port: number;
    authdb: string;
    name: string;
    username: string;
    password_configured: boolean;
    egress_cidrs?: string[];
}

export interface InfraGiteaSummary {
    mode: string;
    url: string;
    org: string;
    registry_host: string;
    insecure: boolean;
    username: string;
    password_configured: boolean;
    token_configured: boolean;
    egress_cidrs?: string[];
    credential_source: string;
}

export interface InfraSnapshot {
    deploy_mode: string;
    mongo?: InfraMongoSummary;
    gitea?: InfraGiteaSummary;
}

export interface InfraTestResult {
    target: string;
    ok: boolean;
    latency_ms: number;
    message: string;
}

export function formatDeployModeLabel(mode?: string): string {
    return mode === "external-local"
        ? "外部依赖模式（external-local）"
        : "全套内置模式（local）";
}

export function formatInfraModeLabel(mode?: string): string {
    return mode === "external" ? "外部托管" : "平台内置容器";
}

export function formatCredentialSourceLabel(source?: string): string {
    return source === "database"
        ? "平台设置热更新（platform_settings）"
        : "集群 Secret（skynet-gitea-admin）";
}

export function validateGiteaRotationDraft(input: {
    username: string;
    password: string;
    token: string;
}): { ok: true } | { ok: false; message: string } {
    const u = input.username.trim();
    const p = input.password;
    const t = input.token.trim();
    const hasBasic = u.length > 0 || p.length > 0;
    if (hasBasic && (u.length === 0 || p.length === 0)) {
        return {
            ok: false,
            message: "使用管理员账号密码时，用户名与密码必须同时填写。",
        };
    }
    if (!hasBasic && t.length === 0) {
        return {
            ok: false,
            message: "请至少填写外部 Gitea 管理员账号密码或管理员令牌。",
        };
    }
    return { ok: true };
}

export type SettingsAppFilter = "all" | "builtin" | "installed" | "failed";

export const SETTINGS_SECTIONS: ReadonlyArray<SectionMeta> = [
    {
        id: "appearance",
        label: "外观与显示",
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
        keywords: ["账号", "用户", "权限", "注册", "管理员", "users"],
    },
    {
        id: "infrastructure",
        label: "基础设施",
        keywords: [
            "基础设施",
            "数据库",
            "mongodb",
            "gitea",
            "镜像仓",
            "凭据",
            "部署模式",
            "infrastructure",
        ],
    },
    {
        id: "about",
        label: "关于",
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
        id: "liquid-glass",
        section: "appearance",
        label: "液态玻璃",
        sectionLabel: "外观与显示",
        keywords: [
            "液态玻璃",
            "玻璃",
            "质感",
            "通透",
            "厚重",
            "透明",
            "模糊",
            "liquid",
            "glass",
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
        id: "infrastructure-mongo",
        section: "infrastructure",
        label: "MongoDB 数据库连接",
        sectionLabel: "基础设施",
        keywords: ["mongodb", "数据库", "连接", "ping", "基础设施", "mongo"],
    },
    {
        id: "infrastructure-gitea",
        section: "infrastructure",
        label: "Gitea 源码与镜像仓",
        sectionLabel: "基础设施",
        keywords: [
            "gitea",
            "镜像仓",
            "源码仓库",
            "凭据",
            "轮换",
            "infrastructure",
        ],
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

export function formatGlassIntensityLabel(intensity: number): string {
    const value = normalizeGlassIntensity(intensity);
    if (value === DEFAULT_GLASS_INTENSITY) return `${value}（默认）`;
    if (value <= 15) return `${value}（偏通透）`;
    if (value >= 80) return `${value}（偏厚重）`;
    return `${value}`;
}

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

export function formatVersion(version?: string): string {
    return formatReleaseVersion(version) || "未上报";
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
        const localVersion = local ? formatVersion(local.version) : "未安装";

        let serverVersion = server ? formatVersion(server.version) : "未上报";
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
    const nameCounts = new Map<string, number>();
    for (const row of input.rows) {
        const key = row.name.trim();
        nameCounts.set(key, (nameCounts.get(key) ?? 0) + 1);
    }
    const lines = [
        "Skynet Agent 版本信息",
        `Skynet Agent: ${formatVersion(input.about?.clientVersion)}`,
        `Gateway: ${formatVersion(input.about?.gatewayVersion)}`,
        `运行平台: ${platformLabel(input.capabilities?.platform)}`,
    ];
    if (input.rows.length) {
        lines.push("", "子应用:");
        for (const row of input.rows) {
            const label =
                (nameCounts.get(row.name.trim()) ?? 0) > 1
                    ? `${row.name} (${row.id})`
                    : row.name;
            lines.push(
                `- ${label}: 客户端 ${row.localVersion} / 服务端 ${row.serverVersion}（${row.statusLabel}）`,
            );
        }
    }
    return lines.join("\n");
}
