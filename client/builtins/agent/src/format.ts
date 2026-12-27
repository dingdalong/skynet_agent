import {
    isReasoningEffort,
    isWorkbenchProject,
    isWorkbenchSession,
    modelReasoningEfforts,
    splitGraphemes,
    utf8ByteLength,
    type ContextUsageSummary,
} from "@skynet/agent-client/selectors";
import type {
    AgentProject,
    AgentState,
    AgentTask,
    ChatMessage,
    ChatSession,
    CompactionBlock,
    ModelOption,
    PlanStep,
    ReasoningEffort,
    SteerMessage,
    TokenUsage,
    ToolCall,
    UsageDimensionEntry,
} from "@skynet/agent-client/types";
import {
    parseApplyPatch,
    presentAppliedPatch,
    type AppliedPatchFile,
    type PatchFile,
} from "./patch";

const VALID_TIMESTAMP_FLOOR_MS = 946_684_800_000;
const DAY_MS = 86_400_000;

export function isValidTimestampMs(timestampMs: number): boolean {
    return (
        Number.isFinite(timestampMs) && timestampMs >= VALID_TIMESTAMP_FLOOR_MS
    );
}

export function formatStorageBytes(bytes: number) {
    if (!Number.isFinite(bytes) || bytes < 0) return "—";
    const units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
    let unit = 0;
    while (bytes >= 1024 && unit < units.length - 1) {
        bytes /= 1024;
        unit++;
    }
    return `${bytes.toLocaleString("zh-CN", { maximumFractionDigits: 2 })} ${units[unit]}`;
}

export function buildAttachmentUploadUrl(
    projectId: string,
    filename: string,
): string {
    const params = new URLSearchParams({
        project_id: projectId,
        scope: "attachment",
        filename,
    });
    return `/files/upload?${params.toString()}`;
}

export function buildFileContentUrl(
    projectId: string,
    path: string,
    mode: "preview" | "download",
): string {
    const params = new URLSearchParams({
        project_id: projectId,
        path,
        mode,
    });
    return `/files/content?${params.toString()}`;
}

export function buildFileDeleteUrl(projectId: string, path: string): string {
    const params = new URLSearchParams({
        project_id: projectId,
        path,
    });
    return `/files?${params.toString()}`;
}

export interface ProjectFileEntry {
    readonly name: string;
    readonly path: string;
    readonly kind: "dir" | "file" | "link" | "other";
    readonly size_bytes: number;
    readonly mtime: number;
}

export interface ProjectFileListResponse {
    readonly project_id: string;
    readonly path: string;
    readonly entries: ProjectFileEntry[];
    readonly truncated: boolean;
}

export function buildFileListUrl(projectId: string, path = ""): string {
    const params = new URLSearchParams({
        project_id: projectId,
        path,
    });
    return `/files?${params.toString()}`;
}

export function buildFileMkdirUrl(projectId: string): string {
    const params = new URLSearchParams({
        project_id: projectId,
    });
    return `/files/mkdir?${params.toString()}`;
}

export function buildProjectUploadUrl(
    projectId: string,
    dir: string,
    filename: string,
    overwrite: boolean,
): string {
    const params = new URLSearchParams({
        project_id: projectId,
        scope: "project",
        dir,
        filename,
        overwrite: overwrite ? "1" : "0",
    });
    return `/files/upload?${params.toString()}`;
}

export function buildFileArchiveUrl(projectId: string, path = ""): string {
    const params = new URLSearchParams({
        project_id: projectId,
        path,
    });
    return `/files/archive?${params.toString()}`;
}

export function buildSessionExportUrl(sessionId: string): string {
    const params = new URLSearchParams({
        session_id: sessionId,
    });
    return `/sessions/export?${params.toString()}`;
}

export interface ProjectChangeFile {
    readonly path: string;
    readonly old_path?: string;
    readonly status: "added" | "modified" | "deleted" | "renamed";
    readonly additions: number;
    readonly deletions: number;
    readonly binary: boolean;
}

export interface ProjectCheckpointSummary {
    readonly id: string;
    readonly created_at: number;
}

export interface ProjectChangeSkippedPath {
    readonly path: string;
    readonly reason:
        "nested_repo" | "too_large" | "unreadable" | "special_file" | string;
}

export interface ProjectChangesResponse {
    readonly project_id: string;
    readonly has_baseline: boolean;
    readonly base_checkpoint_id: string;
    readonly checkpoints: ProjectCheckpointSummary[];
    readonly files: ProjectChangeFile[];
    readonly total_additions: number;
    readonly total_deletions: number;
    readonly restored_count?: number;
    readonly deleted_count?: number;
    readonly tree_id?: string;
    readonly skipped_paths?: ProjectChangeSkippedPath[];
    readonly skipped_total?: number;
    readonly skipped_truncated?: boolean;
    readonly truncated: boolean;
}

export interface ProjectChangeDiffResponse {
    readonly project_id: string;
    readonly base_checkpoint_id?: string;
    readonly tree_id?: string;
    readonly path: string;
    readonly operation: "add" | "delete" | "update";
    readonly additions: number;
    readonly deletions: number;
    readonly binary: boolean;
    readonly truncated: boolean;
    readonly unified_diff: string;
}

export function buildProjectChangesUrl(
    projectId: string,
    base?: string,
): string {
    const params = new URLSearchParams({ project_id: projectId });
    if (base) params.set("base", base);
    return `/files/changes?${params.toString()}`;
}

export function buildProjectChangeDiffUrl(
    projectId: string,
    path: string,
    base?: string,
    treeId?: string,
    oldPath?: string,
): string {
    const params = new URLSearchParams({ project_id: projectId, path });
    if (base) params.set("base", base);
    if (treeId) params.set("tree_id", treeId);
    if (oldPath && oldPath !== path) params.set("old_path", oldPath);
    return `/files/change-diff?${params.toString()}`;
}

export function validateSessionTitle(rawTitle: string): {
    value: string;
    error: string;
} {
    const value = rawTitle.trim();
    if (!value) {
        return { value, error: "请输入会话标题" };
    }
    if (/[\u0000-\u001f\u007f]/u.test(value)) {
        return { value, error: "会话标题不能包含控制字符" };
    }
    if (splitGraphemes(value).length > 64 || utf8ByteLength(value) > 255) {
        return { value, error: "会话标题不能超过 64 个字符" };
    }
    return { value, error: "" };
}

export function isPreviewableImageName(filename: string): boolean {
    return /\.(?:png|jpe?g|webp|gif)$/i.test(filename.trim());
}

/** 仅允许合法的 http:// 或 https:// 外部链接；严禁 javascript:、data:、file: 等危险协议。 */
export function parseSafeHttpUrl(
    raw?: string | null,
): { href: string; host: string } | null {
    if (typeof raw !== "string") return null;
    const trimmed = raw.trim();
    if (!trimmed) return null;
    try {
        const parsed = new URL(trimmed);
        if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
            return null;
        }
        if (!parsed.host) return null;
        return { href: parsed.href, host: parsed.host };
    } catch {
        return null;
    }
}

const CODE_LANGUAGE_BY_EXT: Record<string, string> = {
    ts: "typescript",
    tsx: "tsx",
    mts: "typescript",
    cts: "typescript",
    js: "javascript",
    jsx: "jsx",
    mjs: "javascript",
    cjs: "javascript",
    lua: "lua",
    json: "json",
    md: "markdown",
    markdown: "markdown",
    css: "css",
    scss: "scss",
    html: "html",
    htm: "html",
    xml: "xml",
    svg: "xml",
    sh: "bash",
    bash: "bash",
    zsh: "bash",
    yaml: "yaml",
    yml: "yaml",
    toml: "toml",
    py: "python",
    go: "go",
    rs: "rust",
    c: "c",
    h: "c",
    cc: "cpp",
    cpp: "cpp",
    hpp: "cpp",
    swift: "swift",
    sql: "sql",
    proto: "protobuf",
    dockerfile: "dockerfile",
};

export function inferCodeLanguage(filename: string): string {
    const lower = filename.trim().toLowerCase();
    if (lower === "dockerfile" || lower.endsWith(".dockerfile")) {
        return "dockerfile";
    }
    if (lower === "makefile") {
        return "makefile";
    }
    const ext = lower.match(/\.([a-z0-9]+)$/)?.[1];
    return (ext && CODE_LANGUAGE_BY_EXT[ext]) || "text";
}

export function formatFileMtime(mtimeSeconds: number): string {
    if (!Number.isFinite(mtimeSeconds) || mtimeSeconds <= 0) return "—";
    const ms = mtimeSeconds * 1000;
    if (!isValidTimestampMs(ms)) return "—";
    const date = new Date(ms);
    const y = date.getFullYear();
    const m = String(date.getMonth() + 1).padStart(2, "0");
    const d = String(date.getDate()).padStart(2, "0");
    const hh = String(date.getHours()).padStart(2, "0");
    const mm = String(date.getMinutes()).padStart(2, "0");
    return `${y}/${m}/${d} ${hh}:${mm}`;
}

export function formatAttachmentMeta(attachment: {
    kind: string;
    size_bytes: number;
}): string {
    const kindLabel =
        attachment.kind === "image"
            ? "图片"
            : attachment.kind === "video"
              ? "视频"
              : "文件";
    return `${kindLabel} · ${formatStorageBytes(attachment.size_bytes)}`;
}

export interface StarterPrompt {
    id: string;
    shortTitle: string;
    title: string;
    description: string;
    prompt: string;
    icon: "debug" | "architecture" | "test" | "refactor";
}

export const STARTER_PROMPTS: readonly StarterPrompt[] = [
    {
        id: "debug",
        shortTitle: "排查问题",
        title: "排查问题与定位根因",
        description: "分析报错日志与调用链路，给出最小改动修复方案",
        prompt: "帮我排查下面这个问题，先定位根因并说明最小修复方案：\n",
        icon: "debug",
    },
    {
        id: "architecture",
        shortTitle: "梳理结构",
        title: "梳理项目结构与入口",
        description: "快速了解当前目录模块划分、核心数据流和关键入口",
        prompt: "帮我梳理当前工作目录的模块结构、核心入口和数据流。",
        icon: "architecture",
    },
    {
        id: "test",
        shortTitle: "补充测试",
        title: "补充测试并运行验证",
        description: "针对关键分支和边界条件编写测试用例并执行回归",
        prompt: "帮我检查最近改动，补充覆盖正常、边界与异常场景的测试并运行验证。",
        icon: "test",
    },
    {
        id: "refactor",
        shortTitle: "简化代码",
        title: "重构与简化实现",
        description: "在不改变外部行为的前提下消除重复逻辑并提升可读性",
        prompt: "帮我审阅并简化以下代码的复杂度，保持行为一致：\n",
        icon: "refactor",
    },
];

export function isPresetStarterDraft(draft: string): boolean {
    const trimmed = draft.trim();
    if (!trimmed) return true;
    return STARTER_PROMPTS.some((item) => item.prompt.trim() === trimmed);
}

export function appendStarterPromptToDraft(
    existing: string,
    prompt: string,
): string {
    if (!existing.trim()) return prompt;
    return `${existing.replace(/\n+$/, "")}\n${prompt}`;
}

export type ConnectionStatus = AgentState["connection"]["status"];

export interface ConnectionStatusMeta {
    label: string;
    dotVariant: "success" | "warning" | "error" | "accent" | "neutral";
    badgeVariant: "success" | "warning" | "error" | "info" | "neutral";
    pulsing: boolean;
    description: string;
}

export function connectionStatusMeta(
    status: ConnectionStatus,
    syncing = false,
): ConnectionStatusMeta {
    if (syncing) {
        return {
            label: "同步中",
            dotVariant: "accent",
            badgeVariant: "info",
            pulsing: true,
            description: "正在同步最新会话状态。",
        };
    }
    switch (status) {
        case "online":
            return {
                label: "已连接",
                dotVariant: "success",
                badgeVariant: "success",
                pulsing: false,
                description: "已连接到服务器。",
            };
        case "connecting":
            return {
                label: "连接中",
                dotVariant: "accent",
                badgeVariant: "info",
                pulsing: true,
                description: "正在连接服务器。",
            };
        case "restoring":
            return {
                label: "恢复中",
                dotVariant: "accent",
                badgeVariant: "info",
                pulsing: true,
                description: "正在恢复会话状态。",
            };
        case "retrying":
            return {
                label: "重连中",
                dotVariant: "warning",
                badgeVariant: "warning",
                pulsing: true,
                description: "连接中断，正在自动重试。",
            };
        case "unavailable":
            return {
                label: "服务不可用",
                dotVariant: "warning",
                badgeVariant: "warning",
                pulsing: false,
                description: "Agent 服务暂不可用，可点击重新连接。",
            };
        case "error":
            return {
                label: "连接失败",
                dotVariant: "error",
                badgeVariant: "error",
                pulsing: false,
                description: "无法连接服务器，请检查网络后重试。",
            };
        case "offline":
        default:
            return {
                label: "未连接",
                dotVariant: "neutral",
                badgeVariant: "neutral",
                pulsing: false,
                description: "当前未连接服务器。",
            };
    }
}

function startOfLocalDay(timestampMs: number): number {
    const date = new Date(timestampMs);
    return new Date(
        date.getFullYear(),
        date.getMonth(),
        date.getDate(),
    ).getTime();
}

export function sortSessions(sessions: ChatSession[]): ChatSession[] {
    return sessions
        .slice()
        .sort(
            (left, right) =>
                Number(Boolean(right.session.pinned)) -
                    Number(Boolean(left.session.pinned)) ||
                right.session.updated_at - left.session.updated_at ||
                right.session.id.localeCompare(left.session.id),
        );
}

export interface ProjectGroup {
    key: string;
    name: string;
    detail: string;
    selectable: boolean;
    metadata?: AgentProject;
    sessionCount: number;
    displayName: string;
    project?: string;
    sessions: ChatSession[];
}

export function projectGroupKey(cloud?: string): string {
    return JSON.stringify(["cloud", cloud || null]);
}

export function validateCloudProjectName(
    rawName: string,
    existingProjects: readonly string[],
): { value: string; error: string } {
    const value = rawName.trim();
    if (
        !value ||
        value === "." ||
        value === ".." ||
        /[\\/\u0000-\u001f\u007f]/u.test(value) ||
        utf8ByteLength(value) > 255
    ) {
        return {
            value,
            error: "请输入有效的项目名，例如「演示项目」。",
        };
    }
    if (existingProjects.includes(value)) {
        return {
            value,
            error: `云端项目「${value}」已存在，请直接选择或换一个名称。`,
        };
    }
    return { value, error: "" };
}

export function validateProjectDisplayName(rawName: string): {
    value: string;
    error: string;
} {
    const value = rawName.trim();
    if (!value) {
        return { value, error: "请输入项目名称" };
    }
    if (/[\u0000-\u001f\u007f]/u.test(value)) {
        return { value, error: "项目名称不能包含控制字符" };
    }
    if (utf8ByteLength(value) > 255) {
        return { value, error: "项目名称不能超过 255 字节" };
    }
    return { value, error: "" };
}

export function groupSessionsByProject(
    sessions: ChatSession[],
    projects: AgentProject[],
    query: string,
): ProjectGroup[] {
    const chatProjects = projects.filter((item) => !isWorkbenchProject(item));
    const chatSessions = sessions.filter((chat) => !isWorkbenchSession(chat));
    const groups = new Map<string, ProjectGroup>();
    const metadata = new Map(
        chatProjects.map((item) => [projectGroupKey(item.cloud_project), item]),
    );
    const projectById = new Map(chatProjects.map((item) => [item.id, item]));
    function group(cloud: string, projectObj?: AgentProject) {
        const key = projectGroupKey(cloud);
        let item = groups.get(key);
        if (!item) {
            const project = projectObj ?? metadata.get(key);
            const displayName = project?.display_name || cloud;
            const selectable = Boolean(project && !project.removed);
            item = {
                key,
                metadata: project,
                sessionCount: 0,
                displayName,
                name: displayName,
                detail: "云端",
                selectable,
                project: selectable ? cloud : undefined,
                sessions: [],
            };
            groups.set(key, item);
        }
        return item;
    }
    for (const project of chatProjects) {
        if (!project.removed && project.cloud_project)
            group(project.cloud_project, project);
    }
    for (const chat of sortSessions(chatSessions)) {
        const matchedProj = chat.project_id
            ? projectById.get(chat.project_id)
            : undefined;
        const cloud = matchedProj?.cloud_project || chat.cloud_project;
        if (!cloud) continue;
        group(cloud, matchedProj).sessions.push(chat);
    }
    const keyword = query.trim().toLowerCase();
    return [...groups.values()]
        .filter((item) => !item.metadata?.removed)
        .sort(
            (left, right) =>
                Number(Boolean(right.metadata?.pinned)) -
                    Number(Boolean(left.metadata?.pinned)) ||
                (right.sessions[0]?.session.updated_at ?? -1) -
                    (left.sessions[0]?.session.updated_at ?? -1) ||
                left.name.localeCompare(right.name),
        )
        .flatMap((item) => {
            const result: ProjectGroup = {
                ...item,
                sessionCount: item.sessions.length,
            };
            if ((item.name + " " + item.detail).toLowerCase().includes(keyword))
                return [result];
            const matches = item.sessions.filter((chat) =>
                (chat.session.title || "新会话")
                    .toLowerCase()
                    .includes(keyword),
            );
            return matches.length ? [{ ...result, sessions: matches }] : [];
        });
}

/** 限制可见项目列表时始终保底包含当前活跃项目（含侧栏收起态）。 */
export function selectVisibleProjectGroups<T extends { key: string }>(
    groups: T[],
    options: {
        isCollapsed: boolean;
        searching: boolean;
        showAllProjects: boolean;
        activeGroupKey?: string;
        limit: number;
    },
): T[] {
    const shouldLimit =
        groups.length > options.limit &&
        (options.isCollapsed ||
            (!options.searching && !options.showAllProjects));
    if (!shouldLimit) return groups;
    const sliced = groups.slice(0, options.limit);
    if (
        options.activeGroupKey &&
        !sliced.some((group) => group.key === options.activeGroupKey)
    ) {
        const active = groups.find(
            (group) => group.key === options.activeGroupKey,
        );
        if (active) return [...sliced, active];
    }
    return sliced;
}

/** 限制单项目下可见会话列表时始终保底包含当前选中会话（含侧栏收起态）。 */
export function selectVisibleGroupSessions(
    sessions: ChatSession[],
    options: {
        isCollapsed: boolean;
        searching: boolean;
        expandedList: boolean;
        selectedId?: string;
        visibleLimit: number;
        collapsedLimit: number;
    },
): ChatSession[] {
    if (!options.isCollapsed && (options.searching || options.expandedList)) {
        return sessions;
    }
    const limit = options.isCollapsed
        ? options.collapsedLimit
        : options.visibleLimit;
    if (sessions.length <= limit) return sessions;
    const sliced = sessions.slice(0, limit);
    if (
        options.selectedId &&
        !sliced.some((chat) => chat.session.id === options.selectedId)
    ) {
        const active = sessions.find(
            (chat) => chat.session.id === options.selectedId,
        );
        if (active) return [...sliced, active];
    }
    return sliced;
}

export function messageDateLabel(
    timestampMs: number,
    nowMs: number = Date.now(),
): string | null {
    if (!isValidTimestampMs(timestampMs)) {
        return null;
    }
    const todayStart = startOfLocalDay(nowMs);
    const messageDayStart = startOfLocalDay(timestampMs);
    const diffDays = Math.round((todayStart - messageDayStart) / DAY_MS);
    if (diffDays === 0) return "今天";
    if (diffDays === 1) return "昨天";
    const date = new Date(timestampMs);
    const now = new Date(nowMs);
    const monthDay = `${date.getMonth() + 1}月${date.getDate()}日`;
    if (date.getFullYear() === now.getFullYear()) return monthDay;
    return `${date.getFullYear()}年${monthDay}`;
}

export function shouldShowDateDivider(
    previous: ChatMessage | undefined,
    current: ChatMessage,
): boolean {
    if (
        !Number.isFinite(current.created_at) ||
        current.created_at < VALID_TIMESTAMP_FLOOR_MS
    ) {
        return false;
    }
    if (
        !previous ||
        !Number.isFinite(previous.created_at) ||
        previous.created_at < VALID_TIMESTAMP_FLOOR_MS
    ) {
        return true;
    }
    return (
        startOfLocalDay(previous.created_at) !==
        startOfLocalDay(current.created_at)
    );
}

export function directoryBasename(directory: string): string {
    const trimmed = directory.replace(/\/+$/, "");
    if (!trimmed) return directory || "/";
    const parts = trimmed.split("/");
    return parts[parts.length - 1] || trimmed;
}

export function projectDisplayName(
    projects: AgentProject[] | undefined,
    cloud?: string,
) {
    const project = projects?.find(
        (item) => !isWorkbenchProject(item) && item.cloud_project === cloud,
    );
    return project?.display_name || cloud || "";
}

export function truncateLine(text: string, maxLength = 88): string {
    const firstLine =
        text
            .split(/\r?\n/)
            .map((line) => line.trim())
            .find((line) => line.length > 0) ?? "";
    const graphemes = splitGraphemes(firstLine);
    if (graphemes.length <= maxLength) return firstLine;
    return `${graphemes.slice(0, Math.max(1, maxLength - 1)).join("")}…`;
}

function truncateSinglePathMiddle(path: string, maxLength: number): string {
    const graphemes = splitGraphemes(path);
    if (graphemes.length <= maxLength) return path;
    if (maxLength <= 1) return "…";
    if (maxLength <= 4) {
        return `${graphemes.slice(0, maxLength - 1).join("")}…`;
    }
    const slashIndex = Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\"));
    if (slashIndex > 0) {
        const tail = path.slice(slashIndex);
        const tailGraphemes = splitGraphemes(tail);
        const headBudget = maxLength - tailGraphemes.length - 1;
        if (headBudget >= 4) {
            return `${graphemes.slice(0, headBudget).join("")}…${tail}`;
        }
    }
    const tailLength = Math.min(
        maxLength - 2,
        Math.max(1, Math.ceil((maxLength - 1) * 0.6)),
    );
    const headLength = Math.max(1, maxLength - 1 - tailLength);
    return `${graphemes.slice(0, headLength).join("")}…${graphemes.slice(-tailLength).join("")}`;
}

export function truncatePathMiddle(path: string, maxLength = 48): string {
    if (maxLength <= 1) return path ? "…" : "";
    if (splitGraphemes(path).length <= maxLength) return path;
    const arrow = " → ";
    const arrowIndex = path.indexOf(arrow);
    if (arrowIndex > 0 && maxLength > arrow.length + 2) {
        const source = path.slice(0, arrowIndex);
        const target = path.slice(arrowIndex + arrow.length);
        const usable = maxLength - arrow.length;
        const budget = Math.floor(usable / 2);
        const targetBudget = usable - budget;
        return `${truncateSinglePathMiddle(source, budget)}${arrow}${truncateSinglePathMiddle(target, targetBudget)}`;
    }
    return truncateSinglePathMiddle(path, maxLength);
}

export type AssistantPart =
    | {
          kind: "reasoning";
          position: number;
          block: ChatMessage["reasoning"][number];
      }
    | {
          kind: "tools";
          position: number;
          tools: ToolCall[];
          compressed?: boolean;
      }
    | {
          kind: "tasks";
          position: number;
          tasks: AgentTask[];
      }
    | { kind: "reply"; position: number; text: string }
    | { kind: "compaction"; position: number; block: CompactionBlock }
    | { kind: "steer"; position: number; steer: SteerMessage };

const RISK_BOUNDARY_TOOLS = new Set([
    "ask_user",
    "apply_patch",
    "app_repo",
    "deploy_test_app",
    "submit_release",
    "ai_review_release",
]);

function formatVideoFrameTimestamp(seconds: number): string {
    if (!Number.isFinite(seconds) || seconds < 0) return "00:00";
    const mins = Math.floor(seconds / 60);
    const secs = seconds - mins * 60;
    const wholeSecs = Math.floor(secs);
    const frac = Math.round((secs - wholeSecs) * 100);
    const mm = String(mins).padStart(2, "0");
    const ss = String(wholeSecs).padStart(2, "0");
    if (frac > 0) {
        const ff = String(frac).padStart(2, "0").replace(/0+$/, "");
        return `${mm}:${ss}.${ff}`;
    }
    return `${mm}:${ss}`;
}

/** 从不可变副本相对路径提取可读展示文件名（去除系统随机前缀，视频关键帧格式化为帧号与时间戳）。 */
export function formatToolImageName(path: string): string {
    const file = path.replace(/^\.skynet-attachments\//, "");
    const videoFrame = file.match(
        /^video-[0-9a-f]{16}-(\d+)_t(\d+(?:\.\d+)?)s\.jpe?g$/i,
    );
    if (videoFrame) {
        const frameNum = Number.parseInt(videoFrame[1], 10);
        const seconds = Number.parseFloat(videoFrame[2]);
        return `第 ${frameNum} 帧 · ${formatVideoFrameTimestamp(seconds)}`;
    }
    const strippedTool = file.replace(
        /^(?:read|browser|frame|video)-[0-9a-f]{16}-/i,
        "",
    );
    if (strippedTool !== file && strippedTool) return strippedTool;
    const strippedUpload = file.replace(/^[0-9a-f]{32,}-/i, "");
    return strippedUpload || file || "图片";
}

/**
 * 只有已成功完成、无错误、未被拒绝授权且不属于提问/文件修改/发布风险边界的工具调用
 * 才允许参与连续成功步骤的折叠合并。
 */
export function isCompressibleSuccessTool(tool: ToolCall): boolean {
    if (tool.status !== "completed") return false;
    if (tool.error) return false;
    if (tool.permission_allowed === false) return false;
    if (RISK_BOUNDARY_TOOLS.has(tool.name)) return false;
    if ((tool.changed_files?.length ?? 0) > 0) return false;
    if ((tool.image_paths?.length ?? 0) > 0) return false;
    return true;
}

export function partitionToolCalls(
    tools: ReadonlyArray<ToolCall>,
): Array<{ compressible: boolean; tools: ToolCall[] }> {
    const segments: Array<{ compressible: boolean; tools: ToolCall[] }> = [];
    for (const tool of tools) {
        const compressible = isCompressibleSuccessTool(tool);
        const previous = segments.at(-1);
        if (compressible && previous?.compressible) {
            previous.tools.push(tool);
        } else {
            segments.push({ compressible, tools: [tool] });
        }
    }
    return segments;
}

/**
 * 按风险、失败、提问和文字边界整理助手输出：
 * - 非压缩项（失败、拒绝、运行中、提问、文件修改、发布动作）始终独立可见，不混入折叠组；
 * - 完成后将紧邻且连续的成功只读/命令步骤合并为一个可展开摘要，跨文字、思考、插话、压缩、提问、失败或风险边界立即停止合并。
 */
export function compressAssistantParts(
    parts: ReadonlyArray<AssistantPart>,
    streaming: boolean,
): AssistantPart[] {
    const result: AssistantPart[] = [];
    for (const part of parts) {
        if (part.kind === "tasks") {
            const previous = result.at(-1);
            if (previous?.kind === "tasks") {
                previous.tasks.push(...part.tasks);
            } else {
                result.push({
                    kind: "tasks",
                    position: part.position,
                    tasks: [...part.tasks],
                });
            }
            continue;
        }
        if (part.kind !== "tools") {
            result.push(part);
            continue;
        }
        if (streaming) {
            for (const tool of part.tools) {
                result.push({
                    kind: "tools",
                    position: part.position,
                    tools: [tool],
                    compressed: false,
                });
            }
            continue;
        }
        const segments = partitionToolCalls(part.tools);
        for (const segment of segments) {
            const previous = result.at(-1);
            if (
                segment.compressible &&
                previous?.kind === "tools" &&
                previous.compressed
            ) {
                previous.tools.push(...segment.tools);
            } else {
                result.push({
                    kind: "tools",
                    position: part.position,
                    tools: [...segment.tools],
                    compressed: segment.compressible,
                });
            }
        }
    }
    return result;
}

export function formatCompactTokens(tokens: number): string {
    const safe = Math.max(0, Math.round(tokens));
    if (safe >= 10000) return `${Math.round(safe / 1000)}k`;
    if (safe >= 1000) return `${Number((safe / 1000).toFixed(1))}k`;
    return String(safe);
}

export function formatCacheHitRate(
    usage: Pick<TokenUsage, "input_tokens" | "cached_tokens">,
): string {
    if (!usage.input_tokens || usage.input_tokens <= 0) return "0%";
    const ratio = Math.min(
        100,
        Math.round((usage.cached_tokens / usage.input_tokens) * 100),
    );
    return `${ratio}%`;
}

export function formatTokenUsageBrief(usage: TokenUsage): string {
    const total = (usage.input_tokens || 0) + (usage.output_tokens || 0);
    return `${formatCompactTokens(total)} tokens`;
}

export function formatTokenUsageDetail(usage: TokenUsage): string {
    const cachePart =
        usage.cached_tokens > 0
            ? `（缓存命中 ${formatCompactTokens(usage.cached_tokens)} · ${formatCacheHitRate(usage)}）`
            : "";
    return `输入 ${formatCompactTokens(usage.input_tokens)}${cachePart} · 输出 ${formatCompactTokens(usage.output_tokens)} · 请求 ${usage.requests.toLocaleString("zh-CN")} 次`;
}

export const USAGE_PURPOSE_LABELS: Record<string, string> = {
    main: "主对话",
    permission: "权限判断",
    compaction: "上下文压缩",
    title: "自动标题",
    ai_review: "AI 审查",
    subagent: "子智能体",
    monitor: "任务监控",
    workflow: "工作台编排",
};

/**
 * 在只读损坏会话的消息列表中，定位首个缺口/未结算工具/未落盘 finish 占位轮次之前
 * 最后一条可安全分叉的完整助手消息。
 * 当历史为分页截断状态（messageStart > 0）或损坏发生在首轮完成之前时返回 null。
 */
export function findLastValidForkAnchor(
    messages: readonly ChatMessage[],
    messageStart = 0,
): ChatMessage | null {
    if (messageStart > 0) return null;
    let lastValid: ChatMessage | null = null;
    for (const msg of messages) {
        if (!msg.id || msg.id.startsWith("gap-")) break;
        if (msg.role === 2) {
            const hasInterruptedTool = (msg.tool_calls ?? []).some(
                (tool) => tool.status === "interrupted",
            );
            const errMsg = msg.error?.message ?? "";
            // 服务端重放 ask 时会先构造 status=4 + 「服务中断...」占位，未读到合法 finish 的轮次不可作为分叉点。
            const isUnfinishedInterrupt =
                msg.status === 4 &&
                (errMsg.startsWith("服务中断") ||
                    errMsg === "保存结果未确认，请重新同步");
            if (
                msg.status === 1 ||
                hasInterruptedTool ||
                isUnfinishedInterrupt
            ) {
                break;
            }
            if (msg.status === 2 || msg.status === 3 || msg.status === 4) {
                lastValid = msg;
            }
        }
    }
    return lastValid;
}

/**
 * 构造中断/取消轮次一键「继续执行」的尾部续跑指令（不改历史前缀以兼顾 Prompt Cache）。
 * 同一 task_id 存在多轮卡片时按最高 turn_count 取最新态，避免已续跑完成的旧轮次误报。
 */
export function buildContinueExecutionPrompt(message: ChatMessage): string {
    const latestById = new Map<
        string,
        NonNullable<ChatMessage["tasks"]>[number]
    >();
    for (const task of message.tasks ?? []) {
        if (!task.id) continue;
        const prev = latestById.get(task.id);
        if (!prev || (task.turn_count ?? 0) >= (prev.turn_count ?? 0)) {
            latestById.set(task.id, task);
        }
    }
    const resumableSubagents = [...latestById.values()].filter(
        (task) =>
            task.kind === "subagent" &&
            task.resumable &&
            task.status !== "completed" &&
            task.status !== "running",
    );
    const base =
        "上一轮任务被中断，请先核查当前工作区文件、已有任务报告/日志与进度，避免重复已完成的操作，然后接着继续完成原任务。";
    if (resumableSubagents.length === 0) return base;
    const ids = resumableSubagents
        .map((task) => `${task.id}（${task.title?.trim() || task.id}）`)
        .join("、");
    return `${base}\n以下中断的子智能体已保存断点，可直接调用 message_subagent 续跑：${ids}`;
}

export function formatUsagePurposeLabel(
    entry: Pick<UsageDimensionEntry, "key" | "label">,
): string {
    const trimmed = entry.label?.trim();
    if (trimmed && trimmed !== entry.key) return trimmed;
    return USAGE_PURPOSE_LABELS[entry.key] ?? trimmed ?? entry.key;
}

export function formatTaskKind(kind: AgentTask["kind"]): string {
    if (kind === "subagent") return "子智能体";
    if (kind === "command") return "后台命令";
    return "协作任务";
}

export function formatTaskStatus(status: AgentTask["status"]): string {
    switch (status) {
        case "running":
            return "运行中";
        case "completed":
            return "已完成";
        case "failed":
            return "失败";
        case "cancelled":
            return "已取消";
        case "interrupted":
            return "已中断";
        default:
            return status || "未知";
    }
}

export function formatTaskDuration(
    createdAt?: number,
    finishedAt?: number,
): string {
    if (
        typeof createdAt !== "number" ||
        typeof finishedAt !== "number" ||
        !Number.isFinite(createdAt) ||
        !Number.isFinite(finishedAt) ||
        createdAt <= 0 ||
        finishedAt <= 0 ||
        finishedAt < createdAt
    ) {
        return "";
    }
    const elapsedMs = finishedAt - createdAt;
    if (elapsedMs < 1000) return `${elapsedMs}ms`;
    const seconds = elapsedMs / 1000;
    if (seconds < 60) {
        return seconds < 10
            ? `${seconds.toFixed(1)}s`
            : `${Math.round(seconds)}s`;
    }
    const totalSeconds = Math.round(seconds);
    const mins = Math.floor(totalSeconds / 60);
    const rem = totalSeconds % 60;
    return rem > 0 ? `${mins}m ${rem}s` : `${mins}m`;
}

export function taskOutputFileEntry(task: AgentTask): ProjectFileEntry | null {
    const path = task.output_path?.trim();
    if (!path) return null;
    const name = directoryBasename(path);
    return {
        name: name || path,
        path,
        kind: "file",
        size_bytes: 0,
        mtime: 0,
    };
}

export const REASONING_EFFORT_LABELS: Record<ReasoningEffort, string> = {
    low: "低",
    medium: "中",
    high: "高",
    xhigh: "超高",
    max: "极限",
    ultra: "超强",
    persistent: "持续",
};

export function formatReasoningEffort(effort?: string): string {
    return isReasoningEffort(effort) ? REASONING_EFFORT_LABELS[effort] : "";
}

export function formatModelCapabilities(
    model: Pick<
        ModelOption,
        | "id"
        | "name"
        | "image_input"
        | "web_search"
        | "reasoning_efforts"
        | "model_id"
        | "fast_mode_supported"
    >,
): string {
    const parts: string[] = [];
    const displayId = model.model_id || model.id;
    if (displayId && displayId !== model.name) parts.push(displayId);
    const efforts = modelReasoningEfforts(model);
    parts.push(
        efforts.length > 0 ? `支持思考（${efforts.length} 档）` : "不支持思考",
    );
    if (model.fast_mode_supported) parts.push("支持快速模式");
    if (model.image_input) parts.push("支持图片");
    if (model.web_search) parts.push("联网搜索");
    return parts.join(" · ");
}

export function formatContextUsageTooltip(usage: ContextUsageSummary): string {
    return `上下文占用 ${usage.percent}% · 约 ${formatCompactTokens(usage.usedTokens)} / ${formatCompactTokens(usage.compactionTokens)} tokens（满额自动压缩，窗口 ${formatCompactTokens(usage.contextWindow)}）`;
}

export function formatCompactionLabel(block: CompactionBlock): string {
    if (block.status === "running") return "正在压缩上下文…";
    if (block.status === "failed") return "上下文压缩失败";
    if (block.before_tokens > 0 && block.after_tokens > 0) {
        return `已压缩上下文（约 ${formatCompactTokens(block.before_tokens)} → ${formatCompactTokens(block.after_tokens)}）`;
    }
    return "已压缩上下文";
}

export interface PlanSummary {
    total: number;
    done: number;
    skipped: number;
    inProgress: number;
    finished: number;
    allFinished: boolean;
    activeStep: PlanStep | null;
}

export function summarizePlanSteps(
    steps: ReadonlyArray<PlanStep> | undefined,
): PlanSummary {
    const list = steps ?? [];
    let done = 0;
    let skipped = 0;
    let inProgress = 0;
    let activeStep: PlanStep | null = null;
    for (const step of list) {
        if (step.status === "done") done += 1;
        else if (step.status === "skipped") skipped += 1;
        else if (step.status === "in_progress") {
            inProgress += 1;
            if (!activeStep) activeStep = step;
        }
    }
    if (!activeStep) {
        activeStep = list.find((step) => step.status === "pending") ?? null;
    }
    const total = list.length;
    const finished = done + skipped;
    return {
        total,
        done,
        skipped,
        inProgress,
        finished,
        allFinished: total > 0 && finished === total,
        activeStep,
    };
}

export function assistantParts(message: ChatMessage): AssistantPart[] {
    const parts: AssistantPart[] = message.reasoning
        .filter((block) => block.text)
        .map((block) => ({
            kind: "reasoning",
            position: block.position || 0,
            block,
        }));
    const toolGroups = new Map<number, ToolCall[]>();
    for (const tool of message.tool_calls) {
        const position = tool.position || 0;
        const tools = toolGroups.get(position);
        if (tools) {
            tools.push(tool);
        } else {
            toolGroups.set(position, [tool]);
        }
    }
    for (const [position, tools] of toolGroups) {
        parts.push({ kind: "tools", position, tools });
    }
    for (const task of message.tasks ?? []) {
        if (task?.id) {
            parts.push({
                kind: "tasks",
                position: task.position || 0,
                tasks: [task],
            });
        }
    }
    for (const reply of message.replies ?? []) {
        if (reply.text) parts.push({ kind: "reply", ...reply });
    }
    for (const block of message.compactions ?? []) {
        parts.push({
            kind: "compaction",
            position: block.position || 0,
            block,
        });
    }
    for (const steer of message.steers ?? []) {
        if (steer.text) {
            parts.push({
                kind: "steer",
                position: steer.position || 0,
                steer,
            });
        }
    }
    if (!message.replies?.length && message.content) {
        parts.push({
            kind: "reply",
            position: Infinity,
            text: message.content,
        });
    }
    return parts.sort((left, right) => left.position - right.position);
}

const STEP_PART_ORDER: Record<
    Exclude<AssistantPart["kind"], "compaction" | "steer">,
    number
> = {
    reasoning: 0,
    reply: 1,
    tools: 2,
    tasks: 3,
};

// 模型每一步按「思考 → 说明 → 调用工具」推进；某部分不晚于上一部分时，说明已开始下一步。
// 上下文压缩分隔线与中途插话始终独占一步，保证上下留白清晰。
export function assistantSteps(parts: AssistantPart[]): AssistantPart[][] {
    const steps: AssistantPart[][] = [];
    for (const part of parts) {
        const step = steps.at(-1);
        const previous = step?.at(-1);
        if (
            step &&
            previous &&
            part.kind !== "compaction" &&
            part.kind !== "steer" &&
            previous.kind !== "compaction" &&
            previous.kind !== "steer" &&
            STEP_PART_ORDER[part.kind] > STEP_PART_ORDER[previous.kind]
        ) {
            step.push(part);
        } else {
            steps.push([part]);
        }
    }
    return steps;
}

export interface ToolCallPresentation {
    status: "pending" | "running" | "complete" | "error";
    statusLabel: string;
    target?: string;
    node?: string;
    additions?: number;
    deletions?: number;
    errorMessage?: string;
    failureReason?: string;
    permission?: { allowed: boolean; reason: string };
    patchFiles?: PatchFile[];
    appliedPatchFiles?: AppliedPatchFile[];
    detailCode?: {
        title: string;
        language: string;
        code: string;
    };
}

export type SessionStatusKind = "running" | "error" | "warning" | null;

export function sessionStatusKind(chat: ChatSession): SessionStatusKind {
    if (chat.session.run_id) return "running";
    const messages = chat.session.messages;
    for (let index = messages.length - 1; index >= 0; index -= 1) {
        const message = messages[index];
        if (message.role === 2) {
            if (message.status === 4) return "error";
            break;
        }
    }
    if (chat.read_only || chat.needs_workspace) return "warning";
    return null;
}

export function projectGroupStatusKind(
    sessions: ChatSession[],
): SessionStatusKind {
    let result: SessionStatusKind = null;
    for (const chat of sessions) {
        const status = sessionStatusKind(chat);
        if (status === "running") return "running";
        if (status === "error") result = "error";
        else if (status === "warning" && !result) result = "warning";
    }
    return result;
}

const TOOL_STATUS_LABELS: Record<string, string> = {
    interrupted: "执行中断",
    pending: "等待执行",
    judging: "检查权限",
    waiting_user: "等待回答",
    running: "执行中",
    completed: "已完成",
    failed: "执行失败",
    cancelled: "已取消",
};

export function presentToolCall(tool: ToolCall): ToolCallPresentation {
    let parsed: Record<string, unknown> | null = null;
    if (tool.arguments) {
        try {
            const value = JSON.parse(tool.arguments);
            if (value && typeof value === "object" && !Array.isArray(value)) {
                parsed = value as Record<string, unknown>;
            }
        } catch {
            parsed = null;
        }
    }

    const status: ToolCallPresentation["status"] =
        tool.error ||
        ["failed", "denied", "cancelled", "interrupted"].includes(tool.status)
            ? "error"
            : tool.status === "pending"
              ? "pending"
              : ["running", "judging", "waiting_user"].includes(tool.status)
                ? "running"
                : "complete";

    const denied = tool.status === "denied";
    const cancelled = tool.status === "cancelled";
    const displayedStatus = denied ? "failed" : tool.status;
    const statusLabel = TOOL_STATUS_LABELS[displayedStatus] ?? displayedStatus;
    const deniedMessage = [
        "权限拒绝",
        tool.permission_reason?.trim() || tool.error?.trim(),
    ]
        .filter(Boolean)
        .join(" · ");
    const failureReason = denied
        ? "权限拒绝"
        : cancelled
          ? undefined
          : tool.error || undefined;

    const directoryLabel = tool.working_directory
        ? directoryBasename(tool.working_directory)
        : "";
    const node =
        directoryLabel && directoryLabel !== "/" ? directoryLabel : undefined;
    const presentation: ToolCallPresentation = {
        status,
        statusLabel,
        node,
        errorMessage: denied
            ? deniedMessage
            : failureReason ||
              (cancelled || tool.status === "interrupted"
                  ? tool.error || statusLabel
                  : undefined),
        failureReason,
        permission:
            tool.permission_allowed === undefined
                ? undefined
                : {
                      allowed: tool.permission_allowed,
                      reason: (tool.permission_reason ?? "").trim(),
                  },
    };

    if (tool.name === "spawn_subagent" && parsed) {
        const title =
            typeof parsed.title === "string" && parsed.title.trim()
                ? truncateLine(parsed.title.trim(), 64)
                : "只读调研任务";
        return {
            ...presentation,
            node: "子智能体",
            target: title,
            detailCode: {
                title: "派发子智能体参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "message_subagent" && parsed) {
        const target =
            (typeof parsed.title === "string" &&
                parsed.title.trim() &&
                truncateLine(parsed.title.trim(), 64)) ||
            (typeof parsed.task_id === "string" && parsed.task_id) ||
            "追问子智能体";
        return {
            ...presentation,
            node: "追问子智能体",
            target,
            detailCode: {
                title: "追问子智能体参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "wait_tasks" && parsed) {
        const ids = Array.isArray(parsed.task_ids) ? parsed.task_ids : [];
        const mode = parsed.mode === "any" ? "任一完成" : "全部完成";
        const delay =
            typeof parsed.delay_seconds === "number"
                ? `${parsed.delay_seconds}s`
                : "";
        const target =
            ids.length > 0
                ? `等待 ${ids.length} 个任务（${mode}${delay ? ` · 最长 ${delay}` : ""}）`
                : delay
                  ? `等待任务或定时 ${delay}`
                  : `等待运行中任务（${mode}）`;
        return {
            ...presentation,
            node: "等待任务",
            target,
            detailCode: {
                title: "等待任务参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "cancel_task" && typeof parsed?.task_id === "string") {
        return {
            ...presentation,
            node: "停止任务",
            target: parsed.task_id,
            detailCode: {
                title: "停止任务参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "exec_command" && parsed) {
        const commandText =
            typeof parsed.cmd === "string"
                ? parsed.cmd
                : typeof parsed.command === "string"
                  ? parsed.command
                  : null;
        if (commandText !== null) {
            return {
                ...presentation,
                target:
                    truncateLine(commandText) ||
                    tool.working_directory ||
                    undefined,
                detailCode: {
                    title: "执行命令",
                    language: "bash",
                    code: commandText,
                },
            };
        }
    }

    if (tool.name === "file_change") {
        const rawChanges = Array.isArray(parsed?.changes)
            ? (parsed.changes as Array<Record<string, unknown>>)
            : [];
        const paths = rawChanges
            .map((item) =>
                typeof item?.path === "string" ? item.path.trim() : "",
            )
            .filter(Boolean);
        const files = paths.length > 0 ? paths : (tool.changed_files ?? []);
        const target =
            files.length === 1
                ? files[0]
                : files.length > 1
                  ? `${directoryBasename(files[0])} 等 ${files.length} 个文件`
                  : tool.working_directory || undefined;
        let additions = 0;
        let deletions = 0;
        const diffSections: string[] = [];
        for (const item of rawChanges) {
            const diffText =
                typeof item?.diff === "string" ? item.diff.trimEnd() : "";
            if (!diffText) continue;
            const pathLabel =
                typeof item?.path === "string" && item.path.trim()
                    ? item.path.trim()
                    : "";
            diffSections.push(
                pathLabel ? `--- ${pathLabel}\n${diffText}` : diffText,
            );
            for (const line of diffText.split(/\r?\n/)) {
                if (line.startsWith("+") && !line.startsWith("+++")) {
                    additions += 1;
                } else if (line.startsWith("-") && !line.startsWith("---")) {
                    deletions += 1;
                }
            }
        }
        return {
            ...presentation,
            node: "修改文件",
            target,
            additions: additions > 0 ? additions : undefined,
            deletions: deletions > 0 ? deletions : undefined,
            detailCode:
                diffSections.length > 0
                    ? {
                          title: "文件变更",
                          language: "diff",
                          code: diffSections.join("\n\n"),
                      }
                    : parsed
                      ? {
                            title: "文件变更参数",
                            language: "json",
                            code: JSON.stringify(parsed, null, 2),
                        }
                      : undefined,
        };
    }

    if (tool.name === "web_search" && typeof parsed?.query === "string") {
        return {
            ...presentation,
            node: "联网搜索",
            target: truncateLine(parsed.query, 64),
            detailCode: {
                title: "联网搜索参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "apply_patch" && typeof parsed?.patch === "string") {
        const patchFiles = parseApplyPatch(parsed.patch);
        const appliedPatchFiles = presentAppliedPatch(
            tool.patch_diffs,
            patchFiles,
        );
        const displayedFiles =
            appliedPatchFiles?.map((file) => ({
                ...file,
                moveTo: file.move_to,
            })) ?? patchFiles;
        const files =
            displayedFiles?.map(({ path, moveTo }) =>
                moveTo ? `${path} → ${moveTo}` : path,
            ) ?? tool.changed_files;
        const target =
            files.length === 1
                ? files[0]
                : files.length > 1
                  ? `${directoryBasename(displayedFiles?.[0].path ?? files[0])} 等 ${files.length} 个文件`
                  : tool.working_directory || undefined;
        return {
            ...presentation,
            target,
            additions:
                displayedFiles?.reduce(
                    (sum, file) => sum + file.additions,
                    0,
                ) || undefined,
            deletions:
                displayedFiles?.reduce(
                    (sum, file) => sum + file.deletions,
                    0,
                ) || undefined,
            patchFiles: appliedPatchFiles ? undefined : patchFiles,
            appliedPatchFiles,
            detailCode: displayedFiles
                ? undefined
                : {
                      title: "原始补丁",
                      language: "plaintext",
                      code: parsed.patch,
                  },
        };
    }

    if (tool.name === "browser" && typeof parsed?.action === "string") {
        const action = parsed.action;
        const frame =
            typeof parsed.frame === "string" && parsed.frame.trim()
                ? parsed.frame.trim()
                : undefined;
        const ref =
            typeof parsed.ref === "string" && parsed.ref.trim()
                ? parsed.ref.trim().startsWith("@")
                    ? parsed.ref.trim()
                    : `@${parsed.ref.trim()}`
                : undefined;
        const selector =
            typeof parsed.selector === "string" && parsed.selector.trim()
                ? truncateLine(parsed.selector.trim(), 48)
                : undefined;
        const element = ref || selector;
        const clickVerb = parsed.double_click
            ? "双击"
            : parsed.button === "right"
              ? "右键点击"
              : parsed.button === "middle"
                ? "中键点击"
                : "点击";
        const fillBase = element ? `填写 ${element}` : "填写输入";
        const waitSelector =
            typeof parsed.selector === "string" && parsed.selector.trim()
                ? parsed.selector.trim()
                : "";
        const waitText =
            typeof parsed.text === "string" && parsed.text.trim()
                ? parsed.text.trim()
                : "";
        const waitUrl =
            typeof parsed.url === "string" && parsed.url.trim()
                ? parsed.url.trim()
                : "";
        const browserLabels: Record<string, string> = {
            navigate:
                typeof parsed.url === "string"
                    ? `打开 ${truncateLine(parsed.url, 64)}`
                    : "打开网页",
            snapshot: "查看页面快照",
            click: element ? `${clickVerb} ${element}` : `${clickVerb}元素`,
            fill: parsed.submit ? `${fillBase} 并提交` : fillBase,
            press:
                typeof parsed.key === "string" ? `按键 ${parsed.key}` : "按键",
            select:
                typeof parsed.value === "string"
                    ? `选择 ${truncateLine(parsed.value, 48)}`
                    : "选择选项",
            hover: element ? `悬停 ${element}` : "悬停元素",
            scroll: element ? `滚动到 ${element}` : "滚动页面",
            wait: waitSelector
                ? `等待 ${truncateLine(waitSelector, 48)}`
                : waitText
                  ? `等待文本「${truncateLine(waitText, 40)}」`
                  : waitUrl
                    ? `等待网址 ${truncateLine(waitUrl, 48)}`
                    : "等待页面",
            screenshot:
                typeof parsed.path === "string"
                    ? `截取截图 → ${parsed.path}`
                    : "截取页面截图",
            console: "查看控制台日志",
            evaluate: "执行页面脚本",
            viewport:
                typeof parsed.width === "number" &&
                typeof parsed.height === "number"
                    ? `调整视口 ${parsed.width}×${parsed.height}`
                    : "调整视口",
            close: "关闭浏览器会话",
        };
        const detailCode =
            action === "evaluate" && typeof parsed.script === "string"
                ? {
                      title: "页面脚本",
                      language: "javascript",
                      code: parsed.script,
                  }
                : {
                      title: "浏览器操作",
                      language: "json",
                      code: JSON.stringify(parsed, null, 2),
                  };
        return {
            ...presentation,
            node: frame ? `浏览器 · ${frame}` : "浏览器",
            target: browserLabels[action] ?? `浏览器 · ${action}`,
            detailCode,
        };
    }

    if (tool.name === "update_plan") {
        const rawSteps = Array.isArray(parsed?.steps)
            ? (parsed.steps as PlanStep[])
            : [];
        const summary = summarizePlanSteps(rawSteps);
        const target =
            summary.total > 0
                ? summary.activeStep
                    ? `${truncateLine(summary.activeStep.title, 44)}（${summary.finished}/${summary.total}）`
                    : `已完成 ${summary.finished}/${summary.total} 步`
                : "更新任务计划";
        return {
            ...presentation,
            node: "计划",
            target,
            detailCode: parsed
                ? {
                      title: "任务计划清单",
                      language: "json",
                      code: JSON.stringify(parsed, null, 2),
                  }
                : undefined,
        };
    }

    if (tool.name === "ask_user") {
        const rawQuestions = Array.isArray(parsed?.questions)
            ? parsed.questions
            : [];
        const titles = rawQuestions
            .map((item) =>
                item &&
                typeof item === "object" &&
                typeof (item as Record<string, unknown>).question === "string"
                    ? (
                          (item as Record<string, unknown>).question as string
                      ).trim()
                    : "",
            )
            .filter(Boolean);
        const target =
            titles.length === 1
                ? truncateLine(titles[0], 64)
                : titles.length > 1
                  ? `${truncateLine(titles[0], 48)} 等 ${titles.length} 个问题`
                  : "向用户提问";
        return {
            ...presentation,
            node: "提问",
            target,
            detailCode: parsed
                ? {
                      title: "提问内容",
                      language: "json",
                      code: JSON.stringify(parsed, null, 2),
                  }
                : undefined,
        };
    }

    if (tool.name === "web_fetch" && typeof parsed?.url === "string") {
        let hostLabel = truncateLine(parsed.url, 64);
        try {
            const u = new URL(parsed.url);
            hostLabel =
                u.pathname && u.pathname !== "/"
                    ? truncateLine(`${u.host}${u.pathname}`, 64)
                    : u.host;
        } catch {
            // keep truncated raw url
        }
        return {
            ...presentation,
            node: "网页抓取",
            target: hostLabel,
            detailCode: {
                title: "网页抓取参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "workflow_get_state") {
        return {
            ...presentation,
            node: "工作台状态",
            target: "查询项目、里程碑、任务与待审批提案",
            detailCode: parsed
                ? {
                      title: "工作台查询参数",
                      language: "json",
                      code: JSON.stringify(parsed, null, 2),
                  }
                : undefined,
        };
    }

    if (tool.name === "workflow_propose_changes") {
        const kind = typeof parsed?.kind === "string" ? parsed.kind : "";
        const rationale =
            typeof parsed?.rationale === "string"
                ? truncateLine(parsed.rationale, 56)
                : "";
        return {
            ...presentation,
            node: "工作台提案",
            target:
                [kind, rationale].filter(Boolean).join(" · ") || "提交变更提案",
            detailCode: parsed
                ? {
                      title: "工作台变更提案",
                      language: "json",
                      code: JSON.stringify(parsed, null, 2),
                  }
                : undefined,
        };
    }

    if (tool.name === "read_skill" && typeof parsed?.name === "string") {
        return {
            ...presentation,
            node: "内置技能",
            target: parsed.name,
            detailCode: {
                title: "读取内置技能",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (
        tool.name === "app_repo" &&
        typeof parsed?.app_id === "string" &&
        typeof parsed?.action === "string"
    ) {
        const actionLabel =
            parsed.action === "clone"
                ? "克隆应用仓库"
                : parsed.action === "pull"
                  ? "拉取应用仓库"
                  : parsed.action === "push"
                    ? "推送应用仓库"
                    : `同步应用仓库(${parsed.action})`;
        return {
            ...presentation,
            node: "应用仓库",
            target: `${actionLabel} ${parsed.app_id} (main)`,
            detailCode: {
                title: "应用仓库同步参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "deploy_test_app" && typeof parsed?.app_id === "string") {
        const prefix =
            parsed.reset === true ? "重置并部署测试槽" : "部署测试槽";
        const suffix = parsed.as_admin === false ? "（普通用户视角）" : "";
        return {
            ...presentation,
            node: "测试部署",
            target: `${prefix} ${parsed.app_id}${suffix}`,
            detailCode: {
                title: "测试槽部署参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "get_test_logs" && typeof parsed?.app_id === "string") {
        return {
            ...presentation,
            node: "测试日志",
            target: `查看测试槽日志 ${parsed.app_id}`,
            detailCode: {
                title: "测试日志查询参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (
        tool.name === "ai_review_release" &&
        typeof parsed?.app_id === "string"
    ) {
        return {
            ...presentation,
            node: "AI 审查",
            target: `上架前 AI 审查 ${parsed.app_id}`,
            detailCode: {
                title: "上架前 AI 审查参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "submit_release" && typeof parsed?.app_id === "string") {
        return {
            ...presentation,
            node: "正式发布",
            target: `提交正式发布 ${parsed.app_id}`,
            detailCode: {
                title: "正式发布参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "inspect_video" && typeof parsed?.path === "string") {
        const hasFrameParams =
            typeof parsed.start_seconds === "number" ||
            typeof parsed.end_seconds === "number" ||
            typeof parsed.fps === "number" ||
            typeof parsed.max_frames === "number";
        const action =
            parsed.action === "metadata" || parsed.action === "frames"
                ? parsed.action
                : hasFrameParams
                  ? "frames"
                  : "metadata";
        let target: string;
        if (action === "metadata") {
            target = `查看元信息 · ${parsed.path}`;
        } else {
            const start =
                typeof parsed.start_seconds === "number"
                    ? `${parsed.start_seconds}s`
                    : "";
            const end =
                typeof parsed.end_seconds === "number"
                    ? `${parsed.end_seconds}s`
                    : "";
            const range =
                start && end
                    ? `${start}–${end}`
                    : start
                      ? `${start} 起`
                      : end
                        ? `0s–${end}`
                        : "全段抽帧";
            const maxFrames =
                typeof parsed.max_frames === "number"
                    ? `最多 ${parsed.max_frames} 帧`
                    : "";
            target = [parsed.path, range, maxFrames]
                .filter(Boolean)
                .join(" · ");
        }
        return {
            ...presentation,
            node: "视频查看",
            target,
            detailCode: {
                title: "视频查看参数",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "read_file" && typeof parsed?.path === "string") {
        const startLine =
            typeof parsed.start_line === "number" ? parsed.start_line : null;
        const endLine =
            typeof parsed.end_line === "number" ? parsed.end_line : null;
        const range =
            startLine !== null && endLine !== null
                ? `:${startLine}-${endLine}`
                : startLine !== null && startLine > 1
                  ? `:${startLine}-`
                  : endLine !== null
                    ? `:1-${endLine}`
                    : "";
        return {
            ...presentation,
            target: `${parsed.path}${range}`,
            detailCode: {
                title: "读取文件",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "find_files" && parsed) {
        const parts = [
            typeof parsed.glob === "string" && parsed.glob.trim()
                ? parsed.glob.trim()
                : undefined,
            typeof parsed.path === "string" &&
            parsed.path.trim() &&
            parsed.path.trim() !== "."
                ? parsed.path.trim()
                : undefined,
        ].filter(Boolean);
        return {
            ...presentation,
            target: parts.length > 0 ? parts.join(" · ") : "工作区文件",
            detailCode: {
                title: "查找文件",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    if (tool.name === "grep_search" && typeof parsed?.pattern === "string") {
        const parts = [
            truncateLine(parsed.pattern, 48),
            typeof parsed.path === "string" &&
            parsed.path.trim() &&
            parsed.path.trim() !== "."
                ? parsed.path.trim()
                : undefined,
            typeof parsed.glob === "string" && parsed.glob.trim()
                ? parsed.glob.trim()
                : undefined,
        ].filter(Boolean);
        return {
            ...presentation,
            target: parts.join(" · "),
            detailCode: {
                title: "搜索代码",
                language: "json",
                code: JSON.stringify(parsed, null, 2),
            },
        };
    }

    const fallbackTarget =
        (typeof parsed?.cmd === "string" && truncateLine(parsed.cmd)) ||
        (typeof parsed?.command === "string" && truncateLine(parsed.command)) ||
        (typeof parsed?.path === "string" && parsed.path) ||
        (typeof parsed?.file_path === "string" && parsed.file_path) ||
        (typeof parsed?.filePath === "string" && parsed.filePath) ||
        (typeof parsed?.file === "string" && parsed.file) ||
        (typeof parsed?.pattern === "string" &&
            truncateLine(parsed.pattern, 48)) ||
        (typeof parsed?.query === "string" && truncateLine(parsed.query, 64)) ||
        (typeof parsed?.url === "string" && truncateLine(parsed.url, 64)) ||
        tool.working_directory ||
        undefined;

    const prettyArguments = parsed
        ? JSON.stringify(parsed, null, 2)
        : tool.arguments;

    return {
        ...presentation,
        target: fallbackTarget,
        detailCode: prettyArguments
            ? {
                  title: "调用参数",
                  language: "json",
                  code: prettyArguments,
              }
            : undefined,
    };
}
