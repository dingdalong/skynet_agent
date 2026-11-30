import type {
    AgentProject,
    AgentState,
    ChatMessage,
    ChatSession,
    DesktopDevice,
    ExecutionTarget,
    LocalContext,
    ToolCall,
} from "@skynet/agent-client/types";
import {
    parseApplyPatch,
    presentAppliedPatch,
    type AppliedPatchFile,
    type PatchFile,
} from "./patch";

const VALID_TIMESTAMP_FLOOR_MS = 946_684_800_000;
const DAY_MS = 86_400_000;

export function formatStorageBytes(bytes: number) {
    const units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
    let unit = 0;
    while (bytes >= 1024 && unit < units.length - 1) {
        bytes /= 1024;
        unit++;
    }
    return `${bytes.toLocaleString("zh-CN", { maximumFractionDigits: 2 })} ${units[unit]}`;
}

export interface StarterPrompt {
    id: string;
    title: string;
    description: string;
    prompt: string;
    icon: "debug" | "architecture" | "test" | "refactor";
}

export const STARTER_PROMPTS: readonly StarterPrompt[] = [
    {
        id: "debug",
        title: "排查问题与定位根因",
        description: "分析报错日志与调用链路，给出最小改动修复方案",
        prompt: "帮我排查下面这个问题，先定位根因并说明最小修复方案：\n",
        icon: "debug",
    },
    {
        id: "architecture",
        title: "梳理项目结构与入口",
        description: "快速了解当前目录模块划分、核心数据流和关键入口",
        prompt: "帮我梳理当前工作目录的模块结构、核心入口和数据流。",
        icon: "architecture",
    },
    {
        id: "test",
        title: "补充测试并运行验证",
        description: "针对关键分支和边界条件编写测试用例并执行回归",
        prompt: "帮我检查最近改动，补充覆盖正常、边界与异常场景的测试并运行验证。",
        icon: "test",
    },
    {
        id: "refactor",
        title: "重构与简化实现",
        description: "在不改变外部行为的前提下消除重复逻辑并提升可读性",
        prompt: "帮我审阅并简化以下代码的复杂度，保持行为一致：\n",
        icon: "refactor",
    },
];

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
            label: "同步会话",
            dotVariant: "accent",
            badgeVariant: "info",
            pulsing: true,
            description: "正在与服务器同步最新会话状态。",
        };
    }
    switch (status) {
        case "online":
            return {
                label: "已连接",
                dotVariant: "success",
                badgeVariant: "success",
                pulsing: false,
                description: "已连接到服务器，可以发送任务并接收实时响应。",
            };
        case "connecting":
            return {
                label: "连接中",
                dotVariant: "accent",
                badgeVariant: "info",
                pulsing: true,
                description: "正在建立与服务器的安全连接。",
            };
        case "restoring":
            return {
                label: "恢复会话",
                dotVariant: "accent",
                badgeVariant: "info",
                pulsing: true,
                description: "正在恢复会话快照与任务状态。",
            };
        case "retrying":
            return {
                label: "重新连接中",
                dotVariant: "warning",
                badgeVariant: "warning",
                pulsing: true,
                description: "连接暂时中断，系统正在自动重试。",
            };
        case "unavailable":
            return {
                label: "服务已下线",
                dotVariant: "warning",
                badgeVariant: "warning",
                pulsing: false,
                description: "Agent 服务当前不可用，上线后会自动恢复。",
            };
        case "error":
            return {
                label: "连接失败",
                dotVariant: "error",
                badgeVariant: "error",
                pulsing: false,
                description: "无法连接到服务器，请检查网络或手动重新连接。",
            };
        case "offline":
        default:
            return {
                label: "未连接",
                dotVariant: "neutral",
                badgeVariant: "neutral",
                pulsing: false,
                description: "当前处于离线状态。",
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
                right.session.updated_at - left.session.updated_at ||
                right.session.id.localeCompare(left.session.id),
        );
}

export type ProjectGroupKind = "local" | "remote" | "cloud";

export interface ProjectGroup {
    key: string;
    kind: ProjectGroupKind;
    name: string;
    detail: string;
    selectable: boolean;
    metadata?: AgentProject;
    sessionCount: number;
    displayName: string;
    project?: { location: "local" | "cloud"; id: string };
    sessions: ChatSession[];
}

function remoteDeviceLabel(
    deviceId: string,
    desktops?: DesktopDevice[],
): string {
    return (
        desktops?.find((device) => device.id === deviceId)?.name || "远程桌面"
    );
}

function parentPathSegments(directory: string): string[] {
    const trimmed = directory.replace(/[\\/]+$/u, "");
    const parts = trimmed.split(/[\\/]+/u).filter(Boolean);
    return parts.slice(0, -1);
}

function uniqueParentSuffix(
    directory: string,
    peers: readonly string[],
): string {
    const own = parentPathSegments(directory);
    if (!own.length) return directory;
    const others = peers
        .filter((peer) => peer !== directory)
        .map(parentPathSegments);
    for (let depth = 1; depth <= own.length; depth += 1) {
        const candidate = own.slice(-depth).join("/");
        const collides = others.some(
            (segments) => segments.slice(-depth).join("/") === candidate,
        );
        if (!collides) return candidate;
    }
    return directory;
}

export function projectGroupKey(
    target: ExecutionTarget | null,
    cloud?: string,
): string {
    return target
        ? JSON.stringify(["local", target.device_id, target.workspace_id])
        : JSON.stringify(["cloud", cloud || null]);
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
        new TextEncoder().encode(value).length > 255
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

export function groupSessionsByProject(
    sessions: ChatSession[],
    cloudProjects: string[],
    localWorkspaces: ExecutionTarget[],
    query: string,
    localDeviceId?: string,
    desktops?: DesktopDevice[],
    projects: AgentProject[] = [],
): ProjectGroup[] {
    type InternalGroup = ProjectGroup & {
        directory?: string;
        deviceLabel?: string;
    };
    const groups = new Map<string, InternalGroup>();
    const localDevice = localDeviceId || localWorkspaces[0]?.device_id;
    const cloudSet = new Set(cloudProjects);
    const metadata = new Map(
        projects.map((item) => [
            projectGroupKey(item.target ?? null, item.cloud_project),
            item,
        ]),
    );
    function group(target: ExecutionTarget | null, cloud?: string) {
        const key = projectGroupKey(target, cloud);
        let item = groups.get(key);
        if (!item) {
            const isLocal = Boolean(target && target.device_id === localDevice);
            const kind: ProjectGroupKind = target
                ? isLocal
                    ? "local"
                    : "remote"
                : "cloud";
            const project = metadata.get(key);
            const displayName =
                project?.display_name ||
                (target ? directoryBasename(target.directory) : cloud!);
            const selectable =
                kind === "local"
                    ? localWorkspaces.some(
                          (workspace) =>
                              !workspace.unavailable &&
                              workspace.device_id === target!.device_id &&
                              workspace.workspace_id === target!.workspace_id &&
                              workspace.directory === target!.directory,
                      )
                    : cloudSet.has(cloud!);
            const deviceLabel =
                target && !isLocal
                    ? remoteDeviceLabel(target.device_id, desktops)
                    : undefined;
            item = {
                key,
                kind,
                metadata: project,
                sessionCount: 0,
                displayName,
                name: displayName,
                detail: target
                    ? isLocal
                        ? target.directory
                        : `${deviceLabel} · ${target.directory}`
                    : "云端",
                selectable,
                project: selectable
                    ? kind === "local"
                        ? { location: "local", id: target!.workspace_id }
                        : { location: "cloud", id: cloud! }
                    : undefined,
                sessions: [],
                directory: target?.directory,
                deviceLabel,
            };
            groups.set(key, item);
        }
        return item;
    }
    for (const project of projects) {
        if (!project.removed)
            group(project.target ?? null, project.cloud_project);
    }
    for (const target of localWorkspaces) group(target);
    for (const name of cloudProjects) group(null, name);
    for (const chat of sortSessions(sessions)) {
        if (!chat.execution_target && !chat.cloud_project) continue;
        group(chat.execution_target, chat.cloud_project).sessions.push(chat);
    }
    const byName = new Map<string, InternalGroup[]>();
    for (const item of groups.values()) {
        const list = byName.get(item.name);
        if (list) list.push(item);
        else byName.set(item.name, [item]);
    }
    function disambiguator(item: InternalGroup): string {
        const siblings = byName.get(item.name) ?? [];
        if (siblings.length <= 1) return "";
        if (item.kind === "cloud") return "云端";
        if (item.kind === "local") {
            const localPeers = siblings.filter(
                (peer) => peer.kind === "local" && peer.directory,
            );
            if (localPeers.length <= 1) return "此计算机";
            return uniqueParentSuffix(
                item.directory ?? item.detail,
                localPeers.map((peer) => peer.directory!),
            );
        }
        const sameDevicePeers = siblings.filter(
            (peer) =>
                peer.kind === "remote" &&
                peer.deviceLabel === item.deviceLabel &&
                peer.directory,
        );
        const device = item.deviceLabel || "远程桌面";
        if (sameDevicePeers.length <= 1) return device;
        return `${device} · ${uniqueParentSuffix(
            item.directory ?? item.detail,
            sameDevicePeers.map((peer) => peer.directory!),
        )}`;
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
            const suffix = disambiguator(item);
            const name = suffix ? `${item.name} · ${suffix}` : item.name;
            const result: ProjectGroup = {
                key: item.key,
                kind: item.kind,
                name,
                detail: item.detail,
                metadata: item.metadata,
                sessionCount: item.sessions.length,
                displayName: item.displayName,
                selectable: item.selectable,
                project: item.project,
                sessions: item.sessions,
            };
            if ((name + " " + item.detail).toLowerCase().includes(keyword))
                return [result];
            const matches = item.sessions.filter((chat) =>
                (chat.session.title || "新会话")
                    .toLowerCase()
                    .includes(keyword),
            );
            return matches.length ? [{ ...result, sessions: matches }] : [];
        });
}

export function messageDateLabel(
    timestampMs: number,
    nowMs: number = Date.now(),
): string | null {
    if (
        !Number.isFinite(timestampMs) ||
        timestampMs < VALID_TIMESTAMP_FLOOR_MS
    ) {
        return null;
    }
    const todayStart = startOfLocalDay(nowMs);
    const messageDayStart = startOfLocalDay(timestampMs);
    const diffDays = Math.floor((todayStart - messageDayStart) / DAY_MS);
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
    target: ExecutionTarget | null,
    cloud?: string,
) {
    const project = projects?.find((item) =>
        target
            ? item.target?.device_id === target.device_id &&
              item.target.workspace_id === target.workspace_id
            : item.cloud_project === cloud,
    );
    return (
        project?.display_name ||
        (target ? directoryBasename(target.directory) : cloud || "")
    );
}

export function formatWorkspaceLabel(
    chat: ChatSession,
    localDevice?: string,
    desktops?: DesktopDevice[],
    projects?: AgentProject[],
): string {
    const target = chat.execution_target;
    const name = projectDisplayName(projects, target, chat.cloud_project);
    if (!target) return name ? "云端 · " + name : "";
    return (
        (target.device_id === localDevice
            ? "此计算机"
            : remoteDeviceLabel(target.device_id, desktops)) +
        " · " +
        name
    );
}

function truncateLine(text: string, maxLength = 88): string {
    const firstLine =
        text
            .split(/\r?\n/)
            .map((line) => line.trim())
            .find((line) => line.length > 0) ?? "";
    if (firstLine.length <= maxLength) return firstLine;
    return `${firstLine.slice(0, maxLength - 1)}…`;
}

export type AssistantPart =
    | {
          kind: "reasoning";
          position: number;
          block: ChatMessage["reasoning"][number];
      }
    | { kind: "tools"; position: number; tools: ToolCall[] }
    | { kind: "reply"; position: number; text: string };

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
    for (const reply of message.replies ?? []) {
        if (reply.text) parts.push({ kind: "reply", ...reply });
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

const STEP_PART_ORDER: Record<AssistantPart["kind"], number> = {
    reasoning: 0,
    reply: 1,
    tools: 2,
};

// 模型每一步按「思考 → 说明 → 调用工具」推进；某部分不晚于上一部分时，说明已开始下一步。
// 同一步的内容排得紧凑、步与步之间留白，读者才能看出哪段说明对应哪次工具调用。
export function assistantSteps(parts: AssistantPart[]): AssistantPart[][] {
    const steps: AssistantPart[][] = [];
    for (const part of parts) {
        const step = steps.at(-1);
        const previous = step?.at(-1);
        if (
            step &&
            previous &&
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
    justification?: string;
    terminalSessionId?: string;
}

export type SessionStatusKind = "running" | "error" | "warning" | null;

function isSessionLocalDirectoryMissing(
    chat: ChatSession,
    local?: LocalContext | null,
): boolean {
    const target = chat.execution_target;
    if (!target || !local || target.device_id !== local.deviceId) return false;
    return !local.workspaces.some(
        (workspace) =>
            workspace.workspace_id === target.workspace_id &&
            workspace.directory === target.directory,
    );
}

export function sessionStatusKind(
    chat: ChatSession,
    local?: LocalContext | null,
): SessionStatusKind {
    if (chat.session.run_id) return "running";
    const messages = chat.session.messages;
    for (let index = messages.length - 1; index >= 0; index -= 1) {
        const message = messages[index];
        if (message.role === 2) {
            if (message.status === 4) return "error";
            break;
        }
    }
    if (
        chat.read_only ||
        chat.needs_workspace ||
        isSessionLocalDirectoryMissing(chat, local)
    )
        return "warning";
    return null;
}

export function projectGroupStatusKind(
    sessions: ChatSession[],
    local?: LocalContext | null,
): SessionStatusKind {
    let result: SessionStatusKind = null;
    for (const chat of sessions) {
        const status = sessionStatusKind(chat, local);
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
              : ["running", "judging"].includes(tool.status)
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

    const justification =
        typeof parsed?.justification === "string" && parsed.justification.trim()
            ? parsed.justification.trim()
            : undefined;

    const directoryLabel = tool.working_directory
        ? directoryBasename(tool.working_directory)
        : "";
    const node =
        tool.permission_mode === "require_escalated"
            ? "沙盒外"
            : directoryLabel && directoryLabel !== "/"
              ? directoryLabel
              : undefined;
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

    if (tool.name === "exec_command" && typeof parsed?.cmd === "string") {
        return {
            ...presentation,
            target:
                truncateLine(parsed.cmd) || tool.working_directory || undefined,
            justification,
            detailCode: {
                title: "执行命令",
                language: "bash",
                code: parsed.cmd,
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
            justification,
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

    if (
        tool.name === "write_stdin" &&
        (typeof parsed?.session_id === "string" ||
            typeof parsed?.session_id === "number")
    ) {
        const sessionId = String(parsed.session_id);
        const chars = typeof parsed.chars === "string" ? parsed.chars : "";
        const preview = chars ? truncateLine(chars, 48) : "";
        return {
            ...presentation,
            target: preview
                ? `输入 → 会话 ${sessionId} · ${preview}`
                : `读取输出 · 会话 ${sessionId}`,
            terminalSessionId: sessionId,
            detailCode: chars
                ? {
                      title: "终端输入",
                      language: "plaintext",
                      code: chars,
                  }
                : undefined,
        };
    }

    const fallbackTarget =
        (typeof parsed?.cmd === "string" && truncateLine(parsed.cmd)) ||
        (typeof parsed?.path === "string" && parsed.path) ||
        (typeof parsed?.file === "string" && parsed.file) ||
        tool.working_directory ||
        undefined;

    const prettyArguments = parsed
        ? JSON.stringify(parsed, null, 2)
        : tool.arguments;

    return {
        ...presentation,
        target: fallbackTarget,
        justification,
        detailCode: prettyArguments
            ? {
                  title: "调用参数",
                  language: "json",
                  code: prettyArguments,
              }
            : undefined,
    };
}
