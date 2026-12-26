import type {
    AgentState,
    AgentTask,
    ChatMessage,
    ChatSession,
    ModelOption,
    PendingQuestion,
    ReasoningEffort,
    SteerMessage,
} from "./types";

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

export function activeCloudProjects(
    state: Pick<AgentState, "projects">,
): string[] {
    const names: string[] = [];
    for (const project of state.projects) {
        if (
            !project.removed &&
            project.cloud_project &&
            !names.includes(project.cloud_project)
        ) {
            names.push(project.cloud_project);
        }
    }
    return names;
}

export function draftProject(state: AgentState): string {
    const selected = state.projectPreferences[projectPreferenceKey(state)];
    return selected && activeCloudProjects(state).includes(selected)
        ? selected
        : "";
}

export function activeProjectId(
    state: AgentState,
    session?: ChatSession,
): string {
    const cloudName = session ? session.cloud_project : draftProject(state);
    if (!cloudName) return "";
    return (
        state.projects.find(
            (item) => !item.removed && item.cloud_project === cloudName,
        )?.id ?? ""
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
    return REASONING_EFFORTS.filter((effort) => seen.has(effort));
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
