export type Json =
    null | boolean | number | string | Json[] | { [key: string]: Json };
export type Appearance = "system" | "light" | "dark";
export type Wallpaper = "coast" | "dusk" | "forest";

/**
 * Calibrated default Liquid Glass intensity (0 = ultra-clear, 100 = dense frosted).
 * Anchored at 35 so default surfaces match the accepted unified S1 optical baseline identically
 * while leaving smooth visual headroom on both translucent (0..35) and frosted (35..100) ends.
 */
export const DEFAULT_GLASS_INTENSITY = 35;
export const GLASS_INTENSITY_MIN = 0;
export const GLASS_INTENSITY_MAX = 100;

export function isValidGlassIntensity(value: unknown): value is number {
    return (
        typeof value === "number" &&
        Number.isFinite(value) &&
        value >= GLASS_INTENSITY_MIN &&
        value <= GLASS_INTENSITY_MAX
    );
}

export function normalizeGlassIntensity(value: unknown): number {
    if (!isValidGlassIntensity(value)) return DEFAULT_GLASS_INTENSITY;
    return Math.round(value);
}

export interface Preferences {
    appearance: Appearance;
    wallpaper: Wallpaper;
    reduceMotion: boolean;
    glassIntensity?: number;
}

export const STORE_CATEGORIES = [
    "productivity",
    "developer",
    "utilities",
    "media",
    "collaboration",
    "information",
    "lifestyle",
] as const;

export type StoreCategory = (typeof STORE_CATEGORIES)[number];

export const STORE_CATEGORY_LABELS: Record<StoreCategory, string> = {
    productivity: "效率工具",
    developer: "开发调试",
    utilities: "实用工具",
    media: "创作与媒体",
    collaboration: "沟通协作",
    information: "信息与阅读",
    lifestyle: "生活与娱乐",
};

export function isStoreCategory(value: unknown): value is StoreCategory {
    return (
        typeof value === "string" && Object.hasOwn(STORE_CATEGORY_LABELS, value)
    );
}

export function storeCategoryLabel(category?: string): string {
    if (!category) return "未分类";
    return isStoreCategory(category)
        ? STORE_CATEGORY_LABELS[category]
        : category;
}

export interface StoreMetadata {
    category?: StoreCategory;
    introduction?: string;
    releaseNotes?: string;
    icon?: string;
    screenshots?: string[];
}

export interface AppSummary {
    id: string;
    name: string;
    version: string;
    build?: string;
    digest?: string;
    description?: string;
    category?: StoreCategory;
    introduction?: string;
    releaseNotes?: string;
    icon?: string;
    screenshots?: string[];
    source: "builtin" | "catalog";
    distributor?: string;
    size: number;
    networkOrigins: string[];
    permissions: string[];
    status: "stopped" | "starting" | "running" | "failed";
    error?: string;
    pid: number;
    actions: Record<string, { title: string; input: Json; output: Json }>;
}

const permissionLabels: Record<string, string> = {
    storage: "保存应用数据",
    network: "网络访问",
    gateway: "访问当前登录的平台网关",
    "user.identity": "读取当前用户身份",
    "host.preferences": "修改工作区偏好",
    "host.apps": "管理已安装应用",
};

export function permissionLabel(permission: string): string {
    const [, target, action] =
        /^apps\.call:([^:]+):([^:]+)$/.exec(permission) ?? [];
    if (target && action) return `调用 ${target} 的 ${action} 动作`;
    return Object.hasOwn(permissionLabels, permission)
        ? permissionLabels[permission]
        : permission;
}

export function formatPackageSize(size: number): string {
    if (!Number.isFinite(size) || size < 0) return "—";
    const units = ["B", "KiB", "MiB", "GiB"];
    let unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
        size /= 1024;
        unit += 1;
    }
    return `${Math.round(size * 10) / 10} ${units[unit]}`;
}

export function appSourceLabel(source: AppSummary["source"]): string {
    return { builtin: "内置", catalog: "应用中心" }[source];
}

const STAMPED_BUILD_SUFFIX = /^(.+?)\+[0-9a-f]{12}$/i;

/**
 * 仅在界面输出边界格式化发布号：
 * 去掉服务端 stamp-version.sh 追加的 `+12 位十六进制` 摘要后缀，
 * 保留预发布标识和其他合法元信息；不改变协议原值、摘要、排序或升级判定。
 */
export function formatReleaseVersion(raw?: string): string {
    const trimmed = raw?.trim() ?? "";
    if (!trimmed) return "";
    const match = STAMPED_BUILD_SUFFIX.exec(trimmed);
    return match ? match[1] : trimmed;
}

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

export type LayoutTier = "wide" | "narrow";

export interface LauncherLayout {
    dock: string[];
    desktop: string[];
}

export const DOCK_LIMITS: Record<LayoutTier, number> = {
    wide: 8,
    narrow: 4,
};

export interface Workspace {
    mode: "desktop" | "apps" | "overview";
    panes: (string | null)[];
    ratio: number;
    recent: string[];
    layouts: Record<LayoutTier, LauncherLayout>;
}

export interface HostAuthState {
    status: "idle" | "restoring" | "retry" | "test_expired";
    url?: string;
    username?: string;
    message?: string;
    testSubdomain?: boolean;
}

export interface HostTestScope {
    appId: string;
    asAdmin: boolean;
}

export interface HostSnapshot {
    user?: HostUser | null;
    auth?: HostAuthState;
    testScope?: HostTestScope | null;
    revision: number;
    workspace: Workspace;
    preferences: Preferences;
    apps: AppSummary[];
    capabilities: HostCapabilities;
}

export interface HostUser {
    userId: string;
    username: string;
    url: string;
}

export type PaneToolbarIcon =
    "sidebar" | "newChat" | "refresh" | "settings" | "connection" | "search";

export type PaneToolbarItem = {
    id: string;
    label: string;
    icon?: PaneToolbarIcon;
    placement?: "start" | "end";
    badge?: string | number;
    selected?: boolean;
    spinning?: boolean;
    choices?: { id: string; label: string; selected?: boolean }[];
};

export type PaneToolbar = {
    presentationId: string;
    items: PaneToolbarItem[];
};

export interface HostCapabilities {
    platform: "macos" | "ios" | "android" | "windows" | "linux" | "web";
    splitView: boolean;
    installApplications: boolean;
    runtimeIsolation: "process" | "in-process" | "worker" | "remote";
}

export type WorkspaceCommandName =
    | "login"
    | "register"
    | "logout"
    | "auth.retry"
    | "auth.forget"
    | "home"
    | "overview"
    | "open"
    | "restore"
    | "close"
    | "split"
    | "resize"
    | "dock"
    | "undock"
    | "collapse";

export type WorkspaceRect = {
    x: number;
    y: number;
    width: number;
    height: number;
};

export type OverlayInput = "window" | "area" | "none";

export type WorkspaceLayout = {
    kind: "layout";
    revision: number;
    frames: Record<string, WorkspaceRect>;
    background: string;
    chrome: readonly string[];
    lightStatus: boolean;
    overlays: (WorkspaceRect & {
        radius: number;
        input: OverlayInput;
        topLayer?: boolean;
    })[];
    modal: boolean;
    titlebars: WorkspaceRect[];
    buttons: WorkspaceRect[];
};

export type WorkspaceHostMessage =
    | { kind: "initial" }
    | {
          kind: "command";
          name: WorkspaceCommandName | "registration.status";
          input: Record<string, Json>;
      }
    | WorkspaceLayout
    | {
          kind: "toolbarAction";
          appId: string;
          presentationId: string;
          action: string;
      }
    | { kind: "retry"; id: string };

export type SystemRole = "user" | "admin" | "super_admin";

export interface AppSnapshot<State = Json> {
    systemRole?: SystemRole;
    permissionsRevision?: number;
    about?: {
        clientVersion: string;
        build: string;
        gatewayVersion: string;
        catalogRevision: number;
    };
    user?: HostUser | null;
    appId: string;
    generation: number;
    revision: number;
    state: State;
    preferences: Preferences;
    apps: AppSummary[];
    error: string | null;
    capabilities?: HostCapabilities;
}

export interface Effect {
    id: string;
    kind:
        | "socket.open"
        | "socket.send"
        | "socket.close"
        | "timer.wait"
        | "gateway.request"
        | "apps.call";
    input: Record<string, Json>;
}

export interface Transition<State> {
    state: State;
    result?: Json;
    effects?: Effect[];
}

export interface Command {
    type: string;
    payload: Json;
}

export interface AppDefinition<State> {
    initialState(): State;
    /** Runs once per business process, never when a presentation subscribes. */
    start?(state: State): Transition<State>;
    reduce(state: State, command: Command): Transition<State>;
    actions?: Record<string, (state: State, input: Json) => Transition<State>>;
}

export interface Manifest {
    schemaVersion: 1;
    minimumHostVersion: 1;
    stateVersion: 1;
    sessionDefaults?: Record<string, Json>;
    id: string;
    name: string;
    version: string;
    description?: string;
    store?: StoreMetadata;
    permissions: string[];
    networkOrigins: string[];
    actions: Record<string, { title: string; input: Json; output: Json }>;
}
