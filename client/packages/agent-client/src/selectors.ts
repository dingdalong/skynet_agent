import type {
    AgentProject,
    AgentState,
    AgentTask,
    ChatMessage,
    ChatSession,
    KernelCapabilities,
    KernelInfo,
    KernelType,
    ModelOption,
    PendingQuestion,
    ReasoningEffort,
    SteerMessage,
    WorkflowMilestone,
    WorkflowProject,
    WorkflowProposal,
    WorkflowRole,
    WorkflowRun,
    WorkflowTask,
} from "./types";

export const DEFAULT_NATIVE_CAPABILITIES: KernelCapabilities = {
    supports_steer: true,
    supports_fork: true,
    supports_rewind: true,
    supports_ask_user: true,
    supports_structured_output: true,
    supports_image_input: true,
    supports_model_switch: true,
};

const DEFAULT_EXTERNAL_CAPABILITIES: Record<
    Exclude<KernelType, "native">,
    KernelCapabilities
> = {
    agy: {
        supports_steer: false,
        supports_fork: false,
        supports_rewind: false,
        supports_ask_user: false,
        supports_structured_output: true,
        supports_image_input: true,
        supports_model_switch: true,
    },
    codex: {
        supports_steer: true,
        supports_fork: false,
        supports_rewind: false,
        supports_ask_user: false,
        supports_structured_output: true,
        supports_image_input: true,
        supports_model_switch: true,
    },
};

export function normalizeKernelType(raw?: string | null): KernelType {
    if (raw === "agy" || raw === "codex") return raw;
    return "native";
}

export function kernelDisplayName(
    kernelType?: string | null,
    kernels?: readonly KernelInfo[],
): string {
    const normalized = normalizeKernelType(kernelType);
    const matched = kernels?.find((item) => item.type === normalized);
    if (matched?.display_name) return matched.display_name;
    if (normalized === "agy") return "Antigravity";
    if (normalized === "codex") return "Codex";
    return "内置引擎";
}

export function kernelShortLabel(kernelType?: string | null): string {
    const normalized = normalizeKernelType(kernelType);
    if (normalized === "agy") return "Antigravity";
    if (normalized === "codex") return "Codex";
    return "内置";
}

export function activeKernelType(
    state: Pick<AgentState, "draftKernelType">,
    session?: Pick<ChatSession, "kernel_type">,
): KernelType {
    if (session) return normalizeKernelType(session.kernel_type);
    return normalizeKernelType(state.draftKernelType);
}

export function activeKernelInfo(
    state: Pick<AgentState, "kernels" | "draftKernelType">,
    session?: Pick<ChatSession, "kernel_type">,
): KernelInfo | undefined {
    const kernelType = activeKernelType(state, session);
    return state.kernels?.find((item) => item.type === kernelType);
}

export function activeKernelCapabilities(
    state: Pick<AgentState, "kernels" | "draftKernelType">,
    session?: Pick<ChatSession, "kernel_type" | "kernel_capabilities">,
): KernelCapabilities {
    if (session?.kernel_capabilities) return session.kernel_capabilities;
    const info = activeKernelInfo(state, session);
    if (info?.capabilities) return info.capabilities;
    const kernelType = activeKernelType(state, session);
    if (kernelType === "native") return DEFAULT_NATIVE_CAPABILITIES;
    return DEFAULT_EXTERNAL_CAPABILITIES[kernelType];
}

export function activeKernelModels(
    state: Pick<AgentState, "models" | "kernels" | "draftKernelType">,
    session?: Pick<ChatSession, "kernel_type">,
): ModelOption[] {
    const kernelType = activeKernelType(state, session);
    if (kernelType === "native") {
        if (state.models.length > 0) return state.models;
        return activeKernelInfo(state, session)?.models ?? [];
    }
    return activeKernelInfo(state, session)?.models ?? [];
}

export function activeModelId(
    state: Pick<
        AgentState,
        | "models"
        | "defaultModelId"
        | "kernels"
        | "draftKernelType"
        | "draftKernelModels"
    >,
    session?: Pick<ChatSession, "kernel_type" | "model_id">,
): string {
    const kernelType = activeKernelType(state, session);
    if (session) {
        if (session.model_id) return session.model_id;
        if (kernelType === "native") return state.defaultModelId;
        const info = activeKernelInfo(state, session);
        return info?.default_model_id || info?.models?.[0]?.id || "";
    }
    if (kernelType === "native") return state.defaultModelId;
    const models = activeKernelModels(state, session);
    const saved = state.draftKernelModels?.[kernelType]?.modelId ?? "";
    if (saved && (models.length === 0 || models.some((m) => m.id === saved))) {
        return saved;
    }
    const info = activeKernelInfo(state, session);
    return info?.default_model_id || models[0]?.id || "";
}

export function activeReasoningEffort(
    state: Pick<
        AgentState,
        "defaultReasoningEffort" | "draftKernelType" | "draftKernelModels"
    >,
    session?: Pick<ChatSession, "kernel_type" | "reasoning_effort">,
): string {
    if (session) return session.reasoning_effort ?? "";
    const kernelType = activeKernelType(state, session);
    if (kernelType === "native") return state.defaultReasoningEffort;
    return state.draftKernelModels?.[kernelType]?.reasoningEffort ?? "";
}

export function activeFastMode(
    state: Pick<AgentState, "draftKernelType" | "draftKernelModels">,
    session?: Pick<ChatSession, "kernel_type" | "fast_mode">,
    model?: Pick<ModelOption, "fast_mode_supported">,
): boolean {
    if (!model?.fast_mode_supported) return false;
    if (session) return Boolean(session.fast_mode);
    const kernelType = activeKernelType(state, session);
    if (kernelType === "native") return false;
    return Boolean(state.draftKernelModels?.[kernelType]?.fastMode);
}

export function isCliAuthRequestPending(
    state: Pick<AgentState, "connection">,
    kernelType?: string,
): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name.startsWith("AgentCliAuth") &&
            (!kernelType ||
                request.name === "AgentCliAuthStatusReq" ||
                request.target === kernelType),
    );
}

export const DEFAULT_MAX_MESSAGE_BYTES = 20_000;
export const DEFAULT_CONTEXT_WINDOW = 128_000;
export const CONTEXT_WARNING_RATIO = 0.8;
export const DEFAULT_MAX_CONCURRENT_REQUESTS = 10;
export const MIN_CONCURRENT_REQUESTS = 1;
export const MAX_CONCURRENT_REQUESTS = 100;
export const REASONING_EFFORTS: readonly ReasoningEffort[] = [
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
];
export const ALL_REASONING_EFFORTS: readonly ReasoningEffort[] = [
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
    "ultra",
    "persistent",
];
export const DEFAULT_REASONING_EFFORT: ReasoningEffort = "medium";
export const MAX_PENDING_STEERS = 5;
export const MAX_QUESTION_OTHER_TEXT_BYTES = 4096;
export const MAX_CHAT_ATTACHMENTS = 6;
export const MAX_CHAT_IMAGES = 4;
export const MAX_CHAT_VIDEOS = 1;
export const MAX_ATTACHMENT_IMAGE_BYTES = 2 * 1024 * 1024;
export const MAX_MESSAGE_IMAGE_BYTES = 4 * 1024 * 1024;
export const MAX_UPLOAD_FILE_BYTES = 50 * 1024 * 1024;

export function resolveMaxMessageBytes(
    state: Pick<AgentState, "maxMessageLength"> | undefined,
): number {
    const raw = state?.maxMessageLength;
    return typeof raw === "number" && Number.isFinite(raw) && raw > 0
        ? Math.floor(raw)
        : DEFAULT_MAX_MESSAGE_BYTES;
}

export function messageBytesWarningThreshold(maxBytes: number): number {
    const limit =
        Number.isFinite(maxBytes) && maxBytes > 0
            ? Math.floor(maxBytes)
            : DEFAULT_MAX_MESSAGE_BYTES;
    return Math.max(1, Math.floor(limit * 0.925));
}

export function splitGraphemes(text: string): string[] {
    if (!text) return [];
    try {
        if (
            typeof Intl !== "undefined" &&
            typeof Intl.Segmenter === "function"
        ) {
            const segmenter = new Intl.Segmenter("zh-CN", {
                granularity: "grapheme",
            });
            return Array.from(segmenter.segment(text), (item) => item.segment);
        }
    } catch {
        // Sandboxed JavaScriptCore environments may fail to initialize ICU Segmenter.
    }
    return Array.from(text);
}

export function utf8ByteLength(text: string): number {
    let bytes = 0;
    for (let index = 0; index < text.length; index++) {
        const code = text.charCodeAt(index);
        if (code < 0x80) {
            bytes += 1;
        } else if (code < 0x800) {
            bytes += 2;
        } else if (
            code >= 0xd800 &&
            code <= 0xdbff &&
            index + 1 < text.length &&
            text.charCodeAt(index + 1) >= 0xdc00 &&
            text.charCodeAt(index + 1) <= 0xdfff
        ) {
            bytes += 4;
            index++;
        } else {
            bytes += 3;
        }
    }
    return bytes;
}

export function clampUtf8Bytes(
    text: string,
    maxBytes = DEFAULT_MAX_MESSAGE_BYTES,
): string {
    if (maxBytes <= 0 || !text) return "";
    if (utf8ByteLength(text) <= maxBytes) return text;
    const segments = splitGraphemes(text);
    let result = "";
    let total = 0;
    for (const segment of segments) {
        const bytes = utf8ByteLength(segment);
        if (total + bytes > maxBytes) break;
        result += segment;
        total += bytes;
    }
    return result;
}

export function isSending(state: AgentState, target: string): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentChatReq" && request.target === target,
    );
}

export function latestAssistant(
    session?: ChatSession,
): ChatMessage | undefined {
    return session?.session.messages
        .slice()
        .reverse()
        .find((message) => message.role === 2);
}

export function projectPreferenceKey(state: AgentState): string {
    return JSON.stringify([
        state.configuration.url,
        state.configuration.userId,
    ]);
}

export const WORKFLOW_ROLES: readonly WorkflowRole[] = [
    "planner",
    "drafter",
    "reviewer",
    "final_reviewer",
    "developer",
];

export const WORKFLOW_OCCUPYING_STATUSES = new Set<string>([
    "queued",
    "running",
    "cooling_down",
    "pending_start",
    "needs_human",
    "awaiting_acceptance",
]);

export function isWorkbenchProject(
    project?: Pick<AgentProject, "scope"> | null,
): boolean {
    return project?.scope === "workbench";
}

export function isWorkbenchSession(
    session?: Pick<ChatSession, "session"> | null,
): boolean {
    return session?.session?.scope === "workbench";
}

export function isWorkflowAutomatedSession(
    session?: Pick<ChatSession, "session"> | null,
): boolean {
    return (
        isWorkbenchSession(session) &&
        session?.session?.workflow_role !== "planner"
    );
}

export function activeChatProjects(
    state: Pick<AgentState, "projects">,
): AgentProject[] {
    return state.projects.filter(
        (project) => !project.removed && !isWorkbenchProject(project),
    );
}

export function activeWorkbenchProjects(
    state: Pick<AgentState, "projects">,
): AgentProject[] {
    return state.projects.filter(
        (project) => !project.removed && isWorkbenchProject(project),
    );
}

export function activeCloudProjects(
    state: Pick<AgentState, "projects">,
): string[] {
    const names: string[] = [];
    for (const project of activeChatProjects(state)) {
        if (project.cloud_project && !names.includes(project.cloud_project)) {
            names.push(project.cloud_project);
        }
    }
    return names;
}

export function findChatProject(
    state: Pick<AgentState, "projects">,
    idOrName?: string | null,
): AgentProject | undefined {
    if (!idOrName) return undefined;
    const chatProjects = activeChatProjects(state);
    const byId = chatProjects.find((item) => item.id === idOrName);
    if (byId) return byId;
    return chatProjects.find((item) => item.cloud_project === idOrName);
}

export function draftProjectRecord(
    state: AgentState,
): AgentProject | undefined {
    const selected = state.projectPreferences[projectPreferenceKey(state)];
    return findChatProject(state, selected);
}

export function draftProjectId(state: AgentState): string {
    return draftProjectRecord(state)?.id ?? "";
}

export function draftProject(state: AgentState): string {
    return draftProjectRecord(state)?.cloud_project ?? "";
}

export function activeProjectId(
    state: AgentState,
    session?: ChatSession,
): string {
    if (session) {
        if (session.project_id) {
            const direct = state.projects.find(
                (item) => !item.removed && item.id === session.project_id,
            );
            return direct?.id ?? "";
        }
        if (!session.cloud_project) return "";
        const wantWorkbench = isWorkbenchSession(session);
        return (
            state.projects.find(
                (item) =>
                    !item.removed &&
                    isWorkbenchProject(item) === wantWorkbench &&
                    item.cloud_project === session.cloud_project,
            )?.id ?? ""
        );
    }
    return draftProjectId(state);
}

export function isWorkflowTaskOccupying(
    task?: Pick<WorkflowTask, "status" | "base_checkpoint_id"> | null,
): boolean {
    if (!task) return false;
    if (WORKFLOW_OCCUPYING_STATUSES.has(task.status)) return true;
    return task.status === "paused" && Boolean(task.base_checkpoint_id);
}

export function selectedWorkflowProject(
    state: Pick<AgentState, "workflow">,
): WorkflowProject | undefined {
    const wf = state.workflow;
    if (!wf || !wf.selectedProjectId) return undefined;
    return wf.projects.find((item) => item.id === wf.selectedProjectId);
}

export function workflowProjectMilestones(
    state: Pick<AgentState, "workflow">,
    projectId?: string | null,
): WorkflowMilestone[] {
    if (!projectId) return [];
    return state.workflow?.milestonesByProject[projectId] ?? [];
}

export function workflowProjectTasks(
    state: Pick<AgentState, "workflow">,
    projectId?: string | null,
): WorkflowTask[] {
    if (!projectId) return [];
    return state.workflow?.tasksByProject[projectId] ?? [];
}

export function workflowProjectProposals(
    state: Pick<AgentState, "workflow">,
    projectId?: string | null,
): WorkflowProposal[] {
    if (!projectId) return [];
    return state.workflow?.proposalsByProject[projectId] ?? [];
}

export function workflowProjectPendingProposals(
    state: Pick<AgentState, "workflow">,
    projectId?: string | null,
): WorkflowProposal[] {
    return workflowProjectProposals(state, projectId).filter(
        (item) => item.status === "pending",
    );
}

export function workflowTaskRuns(
    state: Pick<AgentState, "workflow">,
    taskId?: string | null,
): WorkflowRun[] {
    if (!taskId) return [];
    return state.workflow?.runsByTask[taskId] ?? [];
}

export function isWorkflowProjectOccupied(
    state: Pick<AgentState, "workflow">,
    projectId?: string | null,
): boolean {
    return workflowProjectTasks(state, projectId).some((task) =>
        isWorkflowTaskOccupying(task),
    );
}

export function isWorkflowRequestPending(
    state: Pick<AgentState, "connection">,
    nameOrPrefix?: string,
    target?: string,
): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name.startsWith(nameOrPrefix || "AgentWorkflow") &&
            (!target ||
                request.target === target ||
                request.projectId === target),
    );
}

export function structuredOutputKernels(
    state: Pick<AgentState, "kernels">,
): KernelInfo[] {
    return (state.kernels ?? []).filter(
        (item) => item.capabilities?.supports_structured_output !== false,
    );
}

export function canRetryUserMessage(message?: ChatMessage): boolean {
    if (!message || message.role !== 1) return false;
    return (
        message.content.trim().length > 0 ||
        (message.attachments?.length ?? 0) > 0
    );
}

export function creatingProject(state: AgentState): boolean {
    return Object.values(state.connection.pending).some(
        (request) => request.name === "AgentCloudProjectCreateReq",
    );
}

export function pendingQuestion(session?: ChatSession): PendingQuestion | null {
    const pending = session?.session.pending_question;
    if (!pending || !pending.call_id || !pending.questions?.length) return null;
    return pending;
}

export function pendingSteers(session?: ChatSession): SteerMessage[] {
    return session?.session.pending_steers ?? [];
}

export function isAnsweringQuestion(
    state: AgentState,
    target: string,
): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentQuestionAnswerReq" &&
            request.target === target,
    );
}

export function isCancellingRun(state: AgentState, target: string): boolean {
    const session = state.sessions[target];
    if (session?.session.cancelling) return true;
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentMessageCancelReq" &&
            request.target === target,
    );
}

export function isForkingSession(state: AgentState, target: string): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentSessionForkReq" && request.target === target,
    );
}

export function isRewindingSession(state: AgentState, target: string): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentSessionRewindReq" &&
            request.target === target,
    );
}

export function isRollingBackWorkspace(
    state: AgentState,
    target: string,
): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentWorkspaceRollbackReq" &&
            request.target === target,
    );
}

export function isMutatingSteer(state: AgentState, target: string): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            (request.name === "AgentSteerCancelReq" ||
                request.name === "AgentSteerEditReq") &&
            request.target === target,
    );
}

export function activeTasks(session?: ChatSession): AgentTask[] {
    if (!session?.session.run_id) return [];
    const direct = session.session.active_tasks;
    if (Array.isArray(direct) && direct.length > 0) {
        return direct.filter((task) => task.status === "running");
    }
    const last = latestAssistant(session);
    if (!last || !Array.isArray(last.tasks)) return [];
    return last.tasks.filter((task) => task.status === "running");
}

export function waitingSummary(session?: ChatSession): string {
    if (!session?.session.run_id) return "";
    return (session.session.waiting_summary ?? "").trim();
}

export function isCancellingTask(
    state: AgentState,
    sessionId: string,
    taskId: string,
): boolean {
    const session = state.sessions[sessionId];
    const activeRunId = session?.session.run_id ?? "";
    if (!activeRunId) return false;
    const runningTask = activeTasks(session).find((task) => task.id === taskId);
    if (!runningTask) return false;
    const runningTurn = runningTask.turn_count || 1;
    if (
        Array.isArray(state.cancellingTasks?.[sessionId]) &&
        state.cancellingTasks[sessionId].some(
            (entry) =>
                entry.taskId === taskId &&
                entry.runId === activeRunId &&
                entry.turnCount === runningTurn,
        )
    ) {
        return true;
    }
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentTaskCancelReq" &&
            request.target === sessionId &&
            request.text === taskId &&
            request.runId === activeRunId &&
            (request.turnCount || 1) === runningTurn,
    );
}

export function cancellingTaskIds(
    state: AgentState,
    sessionId: string,
): Set<string> {
    const ids = new Set<string>();
    const session = state.sessions[sessionId];
    const activeRunId = session?.session.run_id ?? "";
    if (!activeRunId) return ids;
    const runningTurns = new Map<string, number>();
    for (const task of activeTasks(session)) {
        runningTurns.set(task.id, task.turn_count || 1);
    }
    if (runningTurns.size === 0) return ids;
    for (const entry of state.cancellingTasks?.[sessionId] ?? []) {
        if (
            entry.runId === activeRunId &&
            runningTurns.get(entry.taskId) === entry.turnCount
        ) {
            ids.add(entry.taskId);
        }
    }
    for (const request of Object.values(state.connection.pending)) {
        if (
            request.name === "AgentTaskCancelReq" &&
            request.target === sessionId &&
            request.text &&
            request.runId === activeRunId &&
            runningTurns.get(request.text) === (request.turnCount || 1)
        ) {
            ids.add(request.text);
        }
    }
    return ids;
}

export function effectiveSubagentModelId(
    session?: Pick<ChatSession, "model_id" | "subagent_model_id">,
    fallbackSubagentModelId?: string,
): string {
    return (
        session?.subagent_model_id ||
        fallbackSubagentModelId ||
        session?.model_id ||
        ""
    );
}

const REASONING_EFFORT_RANK: Record<ReasoningEffort, number> = {
    low: 0,
    medium: 1,
    high: 2,
    xhigh: 3,
    max: 4,
    ultra: 5,
    persistent: 6,
};

export function isReasoningEffort(value: unknown): value is ReasoningEffort {
    return (
        typeof value === "string" &&
        Object.prototype.hasOwnProperty.call(REASONING_EFFORT_RANK, value)
    );
}

export function normalizeReasoningEfforts(
    efforts?: readonly string[],
): ReasoningEffort[] {
    if (!Array.isArray(efforts) || efforts.length === 0) return [];
    const seen = new Set<ReasoningEffort>();
    for (const item of efforts) {
        if (isReasoningEffort(item)) seen.add(item);
    }
    return ALL_REASONING_EFFORTS.filter((effort) => seen.has(effort));
}

export function modelReasoningEfforts(
    model?: Pick<ModelOption, "reasoning_efforts">,
): ReasoningEffort[] {
    return normalizeReasoningEfforts(model?.reasoning_efforts);
}

export function resolveReasoningEffort(
    model?: Pick<ModelOption, "reasoning_efforts">,
    preferred?: string,
): ReasoningEffort | "" {
    const supported = modelReasoningEfforts(model);
    if (!supported.length) return "";
    let targetRank = REASONING_EFFORT_RANK[DEFAULT_REASONING_EFFORT];
    if (isReasoningEffort(preferred)) {
        if (supported.includes(preferred)) return preferred;
        targetRank = REASONING_EFFORT_RANK[preferred];
    }
    let best = supported[0];
    let bestDistance = Math.abs(REASONING_EFFORT_RANK[best] - targetRank);
    for (let index = 1; index < supported.length; index += 1) {
        const candidate = supported[index];
        const distance = Math.abs(
            REASONING_EFFORT_RANK[candidate] - targetRank,
        );
        if (distance < bestDistance) {
            best = candidate;
            bestDistance = distance;
        }
    }
    return best;
}

export function compactionTriggerTokens(contextWindow: number): number {
    const safeWindow =
        Number.isFinite(contextWindow) && contextWindow > 0
            ? Math.floor(contextWindow)
            : DEFAULT_CONTEXT_WINDOW;
    const reserve = Math.min(24_000, Math.floor(safeWindow * 0.3));
    return Math.max(
        1,
        Math.min(Math.floor(safeWindow * 0.85), safeWindow - reserve),
    );
}

export interface ContextUsageSummary {
    usedTokens: number;
    compactionTokens: number;
    contextWindow: number;
    ratio: number;
    percent: number;
    ringPercent: number;
    isWarning: boolean;
}

export function computeContextUsage(
    state: Pick<AgentState, "defaultContextWindow">,
    session?: Pick<
        ChatSession,
        "context_tokens" | "context_compaction_tokens" | "context_window"
    >,
    model?: Pick<ModelOption, "context_window">,
): ContextUsageSummary {
    const fallbackWindow =
        typeof state.defaultContextWindow === "number" &&
        Number.isFinite(state.defaultContextWindow) &&
        state.defaultContextWindow > 0
            ? Math.floor(state.defaultContextWindow)
            : DEFAULT_CONTEXT_WINDOW;
    const modelWindow =
        typeof model?.context_window === "number" &&
        Number.isFinite(model.context_window) &&
        model.context_window > 0
            ? Math.floor(model.context_window)
            : fallbackWindow;
    const contextWindow =
        typeof session?.context_window === "number" &&
        Number.isFinite(session.context_window) &&
        session.context_window > 0
            ? Math.floor(session.context_window)
            : modelWindow;
    const compactionTokens =
        typeof session?.context_compaction_tokens === "number" &&
        Number.isFinite(session.context_compaction_tokens) &&
        session.context_compaction_tokens > 0
            ? Math.floor(session.context_compaction_tokens)
            : compactionTriggerTokens(contextWindow);
    const usedTokens =
        typeof session?.context_tokens === "number" &&
        Number.isFinite(session.context_tokens) &&
        session.context_tokens > 0
            ? Math.floor(session.context_tokens)
            : 0;
    const ratio = compactionTokens > 0 ? usedTokens / compactionTokens : 0;
    return {
        usedTokens,
        compactionTokens,
        contextWindow,
        ratio,
        percent: Math.max(0, Math.round(ratio * 100)),
        ringPercent: Math.min(100, Math.max(0, ratio * 100)),
        isWarning: ratio >= CONTEXT_WARNING_RATIO,
    };
}
