import type { Command, Effect, Json, Transition } from "@skynet/contracts";
import {
    decodeBody,
    encodeBody,
    gatewayMaxMessageBytes,
    type Packet,
} from "./protocol";
import type {
    AgentModelProvider,
    AgentProject,
    AgentSnapshot,
    AgentState,
    AgentTask,
    BuiltinSkillSummary,
    ChatAttachment,
    ChatSession,
    CliAuthKernelStatus,
    CliAuthModelInfo,
    CliAuthState,
    CloudStorage,
    CloudStorageLimit,
    CloudStorageUsage,
    CustomSkill,
    CustomSkillsState,
    KernelInfo,
    ModelOption,
    PendingRequest,
    QuestionAnswer,
    ReasoningBlock,
    RemoteModelInfo,
    SessionSearchHit,
    SessionSearchState,
    TokenUsage,
    ToolCall,
    UsageDimensionEntry,
    UsageRange,
    UsageScope,
    UsageStatsState,
    UsageUserEntry,
} from "./types";
export type * from "./types";
import {
    DEFAULT_CONTEXT_WINDOW,
    DEFAULT_MAX_MESSAGE_BYTES,
    MAX_CHAT_ATTACHMENTS,
    MAX_PENDING_STEERS,
    MAX_QUESTION_OTHER_TEXT_BYTES,
    activeCloudProjects,
    activeFastMode,
    activeKernelCapabilities,
    activeKernelInfo,
    activeKernelModels,
    activeKernelType,
    activeModelId,
    activeReasoningEffort,
    activeTasks,
    creatingProject,
    draftProject,
    isAnsweringQuestion,
    isCancellingRun,
    isCancellingTask,
    isForkingSession,
    isReasoningEffort,
    isRewindingSession,
    isRollingBackWorkspace,
    isSending,
    kernelDisplayName,
    modelReasoningEfforts,
    normalizeKernelType,
    pendingQuestion,
    pendingSteers,
    projectPreferenceKey,
    resolveMaxMessageBytes,
    resolveReasoningEffort,
    utf8ByteLength,
} from "./selectors";

function emptyModelProvider(): AgentState["modelProvider"] {
    return { settings: null, error: "", notice: "", remoteModels: {} };
}

function emptyStorage(): CloudStorage {
    return {
        usage: null,
        policy: null,
        usageError: "",
        adminError: "",
        notice: "",
    };
}

const ROLLBACK_RESYNC_DELAY_MS = 3000;
const MAX_ROLLBACK_RESYNC_RETRIES = 6;

function emptySessionSearch(): SessionSearchState {
    return {
        query: "",
        status: "idle",
        hits: [],
        error: "",
    };
}

function emptyUsageStats(): UsageStatsState {
    return {
        scope: "me",
        range: "7d",
        status: "idle",
        total: null,
        by_model: [],
        by_purpose: [],
        by_user: [],
        error: "",
    };
}

function emptyCustomSkills(): CustomSkillsState {
    return {
        status: "idle",
        saving: false,
        skills: [],
        builtin_skills: [],
        error: "",
        notice: "",
    };
}

function emptyCliAuth(): CliAuthState {
    return {
        status: "idle",
        kernels: {},
        flows: {},
        error: "",
        notice: "",
        kernelErrors: {},
        kernelNotices: {},
    };
}

function cliAuthModelsToOptions(
    kernelType: string,
    models?: readonly CliAuthModelInfo[],
): ModelOption[] {
    const providerName = kernelDisplayName(kernelType);
    return (models ?? [])
        .filter((item) => Boolean(item && item.id))
        .map((item) => ({
            id: item.id,
            name: item.name || item.id,
            image_input: Boolean(item.image_input),
            context_window: item.context_window ?? 0,
            reasoning_efforts: item.reasoning_efforts ?? [],
            fast_mode_supported: Boolean(item.fast_mode_supported),
            provider_id: kernelType,
            provider_name: providerName,
            model_id: item.id,
            web_search: false,
        }));
}

export function initialAgentState(): AgentState {
    return {
        version: 1,
        sequence: 0,
        configuration: {
            url: "",
            username: "",
            userId: "",
            enabled: false,
        },
        connection: {
            status: "offline",
            epoch: 0,
            gatewayOnline: false,
            pending: {},
        },
        sessions: {},
        models: [],
        kernels: [],
        draftKernelType: "native",
        draftKernelModels: {},
        defaultModelId: "",
        subagentModelId: "",
        defaultReasoningEffort: "",
        defaultContextWindow: DEFAULT_CONTEXT_WINDOW,
        maxMessageLength: DEFAULT_MAX_MESSAGE_BYTES,
        selectedId: "",
        drafts: { "": "" },
        draftVersion: 0,
        chatAcceptedSeq: 0,
        searchRequestSeq: 0,
        activeSearchSeq: 0,
        searchInvalidationSeq: 0,
        sessionTailSignatures: {},
        cancellingTasks: {},
        buffered: [],
        snapshotBuffer: null,
        syncing: false,
        error: "",
        notice: "",
        projects: [],
        projectPreferences: {},
        sessionSearch: emptySessionSearch(),
        usageStats: emptyUsageStats(),
        customSkills: emptyCustomSkills(),
        cliAuth: emptyCliAuth(),
        cloudStorage: emptyStorage(),
        modelProvider: emptyModelProvider(),
    };
}

/** A turn owns only temporary computation. The committed state contains data only. */
class Turn {
    readonly state: AgentState;
    readonly effects: Effect[] = [];
    constructor(previous: AgentState) {
        this.state = {
            ...initialAgentState(),
            ...JSON.parse(JSON.stringify(previous)),
        };
    }
    restoreSnapshot() {
        const { connection, configuration } = this.state;
        const pendingRequests = Object.values(connection.pending);
        if (
            pendingRequests.some(
                (request) => request.name === "AgentWorkspaceRollbackReq",
            )
        ) {
            this.state.pendingRollbackFilesRefresh = true;
            this.state.notice =
                "回滚结果尚未确认，正在刷新会话并在完成后同步文件列表；为避免重复操作，客户端不会自动重试。";
        } else if (
            pendingRequests.some(
                (request) => request.name === "AgentSessionRewindReq",
            )
        ) {
            this.state.notice =
                "重发结果尚未确认，请先查看服务器恢复的会话，避免重复重发。";
        } else if (
            pendingRequests.some((request) => request.name === "AgentChatReq")
        )
            this.state.notice =
                "发送结果尚未确认，请先查看服务器恢复的会话，避免重复发送。";
        connection.epoch++;
        connection.pending = {};
        this.state.cancellingTasks = {};
        this.state.buffered = [];
        this.state.snapshotBuffer = null;
        this.state.syncing = false;
        this.state.error = "";
        this.state.sessionSearch = emptySessionSearch();
        this.state.usageStats = emptyUsageStats();
        this.state.customSkills = emptyCustomSkills();
        this.state.cliAuth = emptyCliAuth();
        this.state.cloudStorage = emptyStorage();
        this.state.modelProvider = emptyModelProvider();
        if (!configuration.enabled || !configuration.userId) {
            connection.status = "offline";
            return;
        }
        if (!connection.gatewayOnline) {
            connection.status = "retrying";
            return;
        }
        connection.status = "restoring";
        this.request("AgentSnapshotReq", {}, configuration.userId);
    }
    offline(message: string, retry = true) {
        const { connection } = this.state;
        const pendingRequests = Object.values(connection.pending);
        if (
            pendingRequests.some(
                (request) => request.name === "AgentWorkspaceRollbackReq",
            )
        ) {
            this.state.pendingRollbackFilesRefresh = true;
            this.state.notice =
                "回滚结果尚未确认。重连后将刷新会话并在完成后同步文件列表；为避免重复操作，客户端不会自动重试。";
        } else if (
            pendingRequests.some(
                (request) => request.name === "AgentSessionRewindReq",
            )
        ) {
            this.state.notice =
                "重发结果尚未确认。重连后请先查看会话；为避免重复执行，客户端不会自动重发。";
        } else if (
            pendingRequests.some((request) => request.name === "AgentChatReq")
        )
            this.state.notice =
                "发送结果尚未确认。重连后请先查看会话；为避免重复执行，客户端不会自动重发。";
        connection.epoch++;
        connection.pending = {};
        this.state.cancellingTasks = {};
        this.state.syncing = false;
        this.state.buffered = [];
        this.state.snapshotBuffer = null;
        this.state.error = message;
        this.state.sessionSearch = emptySessionSearch();
        this.state.usageStats = emptyUsageStats();
        this.state.customSkills = emptyCustomSkills();
        this.state.cliAuth = emptyCliAuth();
        this.state.cloudStorage = emptyStorage();
        this.state.modelProvider = emptyModelProvider();
        if (retry && this.state.configuration.enabled) {
            connection.status = "retrying";
        } else {
            connection.status = this.state.configuration.enabled
                ? "error"
                : "offline";
        }
    }
    request(
        name: string,
        body: object,
        target = "",
        text = "",
        before?: number,
        cursor?: string,
        page?: number,
        chain?: number,
        reasoningEffort?: string,
        fastMode?: boolean,
    ) {
        const { connection } = this.state;
        if (!connection.gatewayOnline) throw Error("请先连接服务器");
        if (Object.keys(connection.pending).length >= 16)
            throw Error("在途请求过多，请稍后再试");
        // Encoding must succeed before registering the request.
        const data = encodeBody(name, body, "agent", gatewayMaxMessageBytes);
        const seq = ++this.state.sequence;
        const effectId = `gw:${connection.epoch}:${seq}`;
        connection.pending[effectId] = {
            name,
            target,
            text,
            reasoningEffort,
            fastMode,
            before,
            cursor,
            page,
            chain: chain ?? (name === "AgentSnapshotReq" ? seq : undefined),
            draftVersion: this.state.draftVersion,
        };
        this.effects.push({
            id: effectId,
            kind: "gateway.request",
            input: { data },
        });
        return effectId;
    }
    onlineRequest(name: string, body: object = {}) {
        if (this.state.connection.status !== "online")
            throw Error("请先连接 Agent 服务");
        if (
            !Object.values(this.state.connection.pending).some(
                (request) => request.name === name,
            )
        )
            this.request(name, body);
    }
    resync(packet: Packet) {
        if (this.state.buffered.length >= 128) {
            this.restoreSnapshot();
            return;
        }
        this.state.buffered.push(packet);
        const snapshotInFlight = Object.values(
            this.state.connection.pending,
        ).some((request) => request.name === "AgentSnapshotReq");
        if (!this.state.syncing) {
            this.state.syncing = true;
            if (!snapshotInFlight) this.request("AgentSnapshotReq", {});
        }
    }
    history(before = 0) {
        const id = this.state.selectedId;
        if (
            !id ||
            !this.state.connection.gatewayOnline ||
            this.state.connection.status === "unavailable"
        )
            return;
        const pending = Object.values(this.state.connection.pending);
        if (
            pending.some(
                (p) =>
                    p.name === "AgentSessionHistoryReq" &&
                    p.target === id &&
                    p.before === before,
            )
        )
            return;
        this.request(
            "AgentSessionHistoryReq",
            { session_id: id, before },
            id,
            "",
            before,
        );
    }
    discardHistoryRequests() {
        const pending = this.state.connection.pending;
        for (const [id, request] of Object.entries(pending)) {
            if (request.name === "AgentSessionHistoryReq") delete pending[id];
        }
    }
    select(id: string) {
        if (id !== this.state.selectedId) {
            this.discardHistoryRequests();
            const previous = this.state.sessions[this.state.selectedId];
            if (previous) {
                previous.session.messages = [];
                previous.session.active_tasks = [];
                previous.session.waiting_summary = "";
            }
            this.state.selectedId = id;
        }
        this.state.error = "";
        if (
            this.state.connection.status === "online" &&
            id &&
            !this.state.sessions[id].session.messages.length
        )
            this.history();
    }
    clearCancellingTask(sessionId: string, taskId: string, keepTurn?: number) {
        const list = this.state.cancellingTasks?.[sessionId];
        if (!list?.length) return;
        const next = list.filter(
            (entry) =>
                entry.taskId !== taskId ||
                (keepTurn !== undefined && entry.turnCount === keepTurn),
        );
        if (next.length > 0) this.state.cancellingTasks![sessionId] = next;
        else delete this.state.cancellingTasks![sessionId];
    }
    discardSearchRequests() {
        const pending = this.state.connection.pending;
        for (const [id, request] of Object.entries(pending)) {
            if (request.name === "AgentSessionSearchReq") delete pending[id];
        }
        const nextSeq = (this.state.searchRequestSeq ?? 0) + 1;
        this.state.searchRequestSeq = nextSeq;
        this.state.activeSearchSeq = nextSeq;
    }
    invalidateSearchForHistoryChange(sessionId?: string) {
        this.discardSearchRequests();
        const search = this.state.sessionSearch;
        if (sessionId && search?.hits.length) {
            const filtered = search.hits.filter(
                (hit) => hit.session_id !== sessionId,
            );
            if (filtered.length !== search.hits.length) {
                this.state.sessionSearch = { ...search, hits: filtered };
            }
        }
        this.state.searchInvalidationSeq =
            (this.state.searchInvalidationSeq ?? 0) + 1;
    }
    updateSession(
        chat: ChatSession,
        keepMessages = chat.session.id === this.state.selectedId,
    ): boolean {
        const next = chat.session;
        if (!next.id) throw Error("服务器返回了无效会话");
        const existing = this.state.sessions[next.id];
        const old = existing?.session;
        if (old && next.revision < old.revision) return false;
        const hasMessages = next.messages.length > 0;
        const nextStart = next.message_start ?? 0;
        const nextEnd = nextStart + next.messages.length;
        const nextLastId = hasMessages
            ? (next.messages[next.messages.length - 1]?.id ?? "")
            : "";
        const signatures = (this.state.sessionTailSignatures ??= {});
        const prevSig =
            signatures[next.id] ??
            (old?.messages.length
                ? {
                      end: (old.message_start ?? 0) + old.messages.length,
                      lastId: old.messages[old.messages.length - 1]?.id ?? "",
                  }
                : undefined);
        let rewoundTimeline = false;
        let invalidatedSearch = false;
        if (!keepMessages) {
            if (hasMessages && old && next.revision > old.revision) {
                if (!prevSig) {
                    // 登录后尚未见过该会话的消息明细，首次收到更新保守失效一次搜索（每会话最多一次）。
                    this.invalidateSearchForHistoryChange(next.id);
                    invalidatedSearch = true;
                } else {
                    const prevLastIndex = prevSig.end - 1;
                    const shrunk = nextEnd < prevSig.end;
                    const prevLastInWindow =
                        prevLastIndex >= nextStart && prevLastIndex < nextEnd;
                    const tailReplaced =
                        prevLastInWindow &&
                        prevSig.lastId !== "" &&
                        next.messages[prevLastIndex - nextStart]?.id !==
                            prevSig.lastId;
                    if (shrunk || tailReplaced) {
                        this.invalidateSearchForHistoryChange(next.id);
                        invalidatedSearch = true;
                    }
                }
            }
            if (hasMessages) {
                signatures[next.id] = { end: nextEnd, lastId: nextLastId };
            }
            next.messages = [];
        } else if (old?.messages.length) {
            const start = nextStart;
            const previous = old.message_start ?? 0;
            const prevEnd = previous + old.messages.length;
            const overlapStart = Math.max(previous, start);
            const overlapEnd = Math.min(prevEnd, nextEnd);
            let overlapIdChanged = false;
            for (let i = overlapStart; i < overlapEnd; i++) {
                if (
                    old.messages[i - previous]?.id !==
                    next.messages[i - start]?.id
                ) {
                    overlapIdChanged = true;
                    break;
                }
            }
            // 同 revision 幂等合并（如 UpdatedNtf 与 RewindRes 乱序到达）：保留已补页消息且不清在途分页。
            if (
                next.revision === old.revision &&
                !overlapIdChanged &&
                start >= previous &&
                nextEnd <= prevEnd
            ) {
                return false;
            }
            rewoundTimeline = nextEnd < prevEnd || overlapIdChanged;
            if (rewoundTimeline) {
                this.discardHistoryRequests();
                this.invalidateSearchForHistoryChange(next.id);
                invalidatedSearch = true;
            } else if (start > prevEnd) {
                this.history();
            } else if (start > previous) {
                next.messages = [
                    ...old.messages.slice(0, start - previous),
                    ...next.messages,
                ];
                next.message_start = previous;
            }
        }
        if (keepMessages && hasMessages) {
            signatures[next.id] = { end: nextEnd, lastId: nextLastId };
        }
        if (this.state.cancellingTasks?.[next.id]?.length) {
            if (!next.run_id || (old?.run_id && old.run_id !== next.run_id)) {
                delete this.state.cancellingTasks[next.id];
            } else {
                const runningTurns = new Map<string, number>();
                for (const task of activeTasks(chat)) {
                    runningTurns.set(task.id, task.turn_count || 1);
                }
                const remaining = this.state.cancellingTasks[next.id].filter(
                    (entry) =>
                        entry.runId === next.run_id &&
                        runningTurns.get(entry.taskId) === entry.turnCount,
                );
                if (remaining.length > 0)
                    this.state.cancellingTasks[next.id] = remaining;
                else delete this.state.cancellingTasks[next.id];
            }
        }
        this.state.sessions[next.id] = chat;
        if (
            keepMessages &&
            rewoundTimeline &&
            (next.message_start ?? 0) > 0 &&
            this.state.connection.status === "online" &&
            Object.keys(this.state.connection.pending).length < 16
        ) {
            this.history(next.message_start);
        } else if (
            keepMessages &&
            this.state.connection.status === "online" &&
            next.messages.length === 1 &&
            (next.message_start ?? 0) > 0 &&
            !next.run_id &&
            Object.keys(this.state.connection.pending).length < 16
        ) {
            const only = next.messages[0];
            if (only.role === 2 && only.status === 4 && only.error?.retryable)
                this.history(next.message_start);
        }
        return invalidatedSearch;
    }
    snapshot(snapshot: AgentSnapshot, login: boolean) {
        if (
            !snapshot ||
            snapshot.username !== this.state.configuration.username
        )
            throw Error("服务器快照身份不匹配");
        this.discardHistoryRequests();
        this.state.sessions = {};
        this.state.cancellingTasks = {};
        for (const chat of snapshot.chat_sessions)
            this.updateSession(chat, false);
        const previousProjects = this.state.projects;
        this.state.projects = snapshot.projects ?? [];
        const prefKey = projectPreferenceKey(this.state);
        const selectedProject = this.state.projectPreferences[prefKey];
        if (selectedProject) {
            for (const project of this.state.projects) {
                const replaced =
                    project.cloud_project &&
                    previousProjects.some(
                        (old) =>
                            old.cloud_project === project.cloud_project &&
                            old.id !== project.id,
                    );
                if (!project.removed && !replaced) continue;
                if (project.cloud_project === selectedProject) {
                    this.state.drafts[""] = "";
                    this.state.projectPreferences[prefKey] = "";
                }
            }
        }
        for (const id of Object.keys(this.state.drafts)) {
            if (id && !this.state.sessions[id]) delete this.state.drafts[id];
        }
        if (this.state.sessionTailSignatures) {
            for (const id of Object.keys(this.state.sessionTailSignatures)) {
                if (!this.state.sessions[id])
                    delete this.state.sessionTailSignatures[id];
            }
        }
        this.state.models = snapshot.models;
        if (Array.isArray(snapshot.kernels)) {
            this.state.kernels = snapshot.kernels;
        }
        this.state.defaultModelId = snapshot.default_model_id;
        this.state.subagentModelId = snapshot.subagent_model_id ?? "";
        this.state.defaultReasoningEffort =
            snapshot.default_reasoning_effort ?? "";
        if (
            typeof snapshot.default_context_window === "number" &&
            Number.isFinite(snapshot.default_context_window) &&
            snapshot.default_context_window > 0
        ) {
            this.state.defaultContextWindow = Math.floor(
                snapshot.default_context_window,
            );
        }
        if (
            typeof snapshot.max_message_length === "number" &&
            Number.isFinite(snapshot.max_message_length) &&
            snapshot.max_message_length > 0
        ) {
            this.state.maxMessageLength = Math.floor(
                snapshot.max_message_length,
            );
        }
        if (
            this.state.selectedId &&
            !this.state.sessions[this.state.selectedId]
        )
            this.state.selectedId = "";
        if (login) {
            this.state.connection.status = "online";
            this.state.error = "";
        }
        this.state.syncing = false;
        for (const [id, request] of Object.entries(
            this.state.connection.pending,
        )) {
            if (request.name === "RollbackResyncTimer") {
                delete this.state.connection.pending[id];
            }
        }
        if (this.state.pendingRollbackFilesRefresh) {
            this.state.pendingRollbackFilesRefresh = false;
            this.state.filesRefreshSeq = (this.state.filesRefreshSeq ?? 0) + 1;
        }
        if (this.state.selectedId) this.history();
        const buffered = this.state.buffered;
        this.state.buffered = [];
        for (const packet of buffered) this.notification(packet);
    }
    unavailable() {
        this.state.connection.status = "unavailable";
        this.state.connection.pending = {};
        this.state.cancellingTasks = {};
        this.state.sessions = {};
        this.state.sessionTailSignatures = {};
        this.state.selectedId = "";
        this.state.kernels = [];
        this.state.subagentModelId = "";
        this.state.projects = [];
        this.state.buffered = [];
        this.state.snapshotBuffer = null;
        this.state.syncing = false;
        this.state.error = "";
        this.state.sessionSearch = emptySessionSearch();
        this.state.usageStats = emptyUsageStats();
        this.state.customSkills = emptyCustomSkills();
        this.state.cliAuth = emptyCliAuth();
        this.state.cloudStorage = emptyStorage();
        this.state.modelProvider = emptyModelProvider();
    }
    applyCliAuthStatus(status?: CliAuthKernelStatus | null) {
        if (!status || !status.kernel_type) return;
        const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
        cliAuth.kernels[status.kernel_type] = status;
        const kernels = (this.state.kernels ??= []);
        const idx = kernels.findIndex(
            (item) => item.type === status.kernel_type,
        );
        const mappedModels = cliAuthModelsToOptions(
            status.kernel_type,
            status.models,
        );
        const existing = idx >= 0 ? kernels[idx] : undefined;
        const nextKernelInfo: KernelInfo = {
            type: status.kernel_type,
            display_name:
                existing?.display_name || kernelDisplayName(status.kernel_type),
            authorized: Boolean(status.authorized),
            auth_mode: status.auth_mode ?? "",
            account_label: status.account_label ?? "",
            status: status.status ?? "unauthorized",
            message: status.message ?? "",
            capabilities:
                existing?.capabilities ??
                activeKernelCapabilities(
                    { kernels: [], draftKernelType: "native" },
                    { kernel_type: status.kernel_type },
                ),
            models: mappedModels,
            default_model_id: status.default_model_id ?? "",
            busy: Boolean(status.busy),
            quota_summary: status.quota_summary ?? "",
        };
        if (idx >= 0) kernels[idx] = nextKernelInfo;
        else kernels.push(nextKernelInfo);
    }
    clearGlobalUsage() {
        const pending = this.state.connection.pending;
        for (const [id, request] of Object.entries(pending)) {
            if (
                request.name === "AgentUsageSummaryReq" &&
                request.target.startsWith("all:")
            ) {
                delete pending[id];
            }
        }
        if (this.state.usageStats?.scope === "all") {
            const range = this.state.usageStats.range;
            this.state.usageStats = {
                ...emptyUsageStats(),
                scope: "me",
                range,
            };
        }
    }
    notification(packet: Packet) {
        const connection = this.state.connection;
        if (packet.name === "UserManagementChangedNtf") {
            if (connection.status === "online") {
                const adminRequests = new Set([
                    "AgentStoragePolicyGetReq",
                    "AgentStoragePolicySetReq",
                    "AgentModelProviderGetReq",
                    "AgentModelProviderSetReq",
                    "AgentModelProviderFetchModelsReq",
                ]);
                for (const [id, request] of Object.entries(
                    connection.pending,
                )) {
                    if (adminRequests.has(request.name)) {
                        delete connection.pending[id];
                    }
                }
                this.clearGlobalUsage();
                this.state.modelProvider = emptyModelProvider();
                if (Object.keys(connection.pending).length < 16)
                    this.onlineRequest("AgentModelProviderGetReq");
                this.state.cloudStorage.policy = null;
                this.state.cloudStorage.notice = "";
                this.state.cloudStorage.adminError = "";
                if (Object.keys(connection.pending).length < 16)
                    this.onlineRequest("AgentStoragePolicyGetReq");
            }
            return;
        }
        if (packet.name === "AppCenterChangedNtf") {
            if (packet.body.app_id !== "agent") return;
            if (!packet.body.enabled) this.unavailable();
            else if (
                connection.status === "unavailable" &&
                connection.gatewayOnline &&
                this.state.configuration.enabled
            ) {
                this.restoreSnapshot();
            }
            return;
        }
        if (connection.status === "unavailable") return;
        if (
            this.state.connection.status === "restoring" ||
            this.state.snapshotBuffer
        ) {
            if (this.state.buffered.length >= 128) this.restoreSnapshot();
            else this.state.buffered.push(packet);
            return;
        }
        const body = packet.body;
        if (
            (body.session_id === this.state.selectedId ||
                (body.chat_session as ChatSession | undefined)?.session.id ===
                    this.state.selectedId) &&
            Object.values(connection.pending).some(
                (p) =>
                    p.name === "AgentSessionHistoryReq" &&
                    p.before === 0 &&
                    p.target === this.state.selectedId,
            )
        ) {
            if (this.state.buffered.length >= 128) this.restoreSnapshot();
            else this.state.buffered.push(packet);
            return;
        }
        if (packet.name === "AgentProjectsChangedNtf") {
            if (
                connection.status === "online" &&
                !Object.values(connection.pending).some(
                    (request) => request.name === "AgentSnapshotReq",
                )
            ) {
                if (Object.keys(connection.pending).length < 16)
                    this.request("AgentSnapshotReq", {});
                else this.restoreSnapshot();
            }
            return;
        }
        if (packet.name === "AgentSessionUpdatedNtf") {
            this.updateSession(body.chat_session as ChatSession);
            return;
        }
        if (packet.name === "AgentCloudProjectCreatedNtf") {
            this.addCloudProject(
                String(body.name ?? ""),
                body.project as AgentProject | undefined,
            );
            return;
        }
        if (packet.name === "AgentCliAuthUpdatedNtf") {
            const status = body.status as CliAuthKernelStatus | undefined;
            if (status?.kernel_type) {
                this.applyCliAuthStatus(status);
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = status.kernel_type;
                const flowState = String(body.flow_state ?? "");
                const message = String(body.message ?? "");
                if (flowState === "pending") {
                    cliAuth.flows[kernelKey] = {
                        kernel_type: kernelKey,
                        flow_id: String(body.flow_id ?? ""),
                        flow_state: "pending",
                        verification_url: String(body.verification_url ?? ""),
                        user_code: String(body.user_code ?? ""),
                        needs_callback_code: Boolean(body.needs_callback_code),
                        message,
                    };
                    delete cliAuth.kernelErrors[kernelKey];
                } else if (
                    flowState === "completed" ||
                    flowState === "failed" ||
                    flowState === "cancelled"
                ) {
                    delete cliAuth.flows[kernelKey];
                    if (flowState === "completed") {
                        delete cliAuth.kernelErrors[kernelKey];
                        cliAuth.kernelNotices[kernelKey] =
                            message || "授权已完成";
                    } else if (flowState === "failed") {
                        delete cliAuth.kernelNotices[kernelKey];
                        cliAuth.kernelErrors[kernelKey] =
                            message || status.message || "授权失败";
                    } else {
                        delete cliAuth.kernelErrors[kernelKey];
                        cliAuth.kernelNotices[kernelKey] =
                            message || "已取消登录流程";
                    }
                } else if (message) {
                    cliAuth.kernelNotices[kernelKey] = message;
                }
            }
            return;
        }
        const session = this.state.sessions[String(body.session_id)];
        if (body.session_id !== this.state.selectedId) return;
        const revision = Number(body.revision);
        if (session && revision <= session.session.revision) return;
        if (
            this.state.syncing ||
            !session ||
            revision !== session.session.revision + 1
        ) {
            this.resync(packet);
            return;
        }
        const message = session.session.messages.find(
            (message) => message.id === body.message_id,
        );
        if (!message) {
            this.resync(packet);
            return;
        }
        switch (packet.name) {
            case "AgentMessageDeltaNtf": {
                if (
                    message.status !== 1 ||
                    message.run_id !== body.run_id ||
                    session.session.run_id !== body.run_id
                ) {
                    this.resync(packet);
                    return;
                }
                const delta = String(body.delta);
                message.content += delta;
                const position = Number(body.position);
                if (position > 0) {
                    const replies = (message.replies ??= []);
                    const reply = replies.find(
                        (block) => block.position === position,
                    );
                    if (reply) reply.text += delta;
                    else replies.push({ position, text: delta });
                }
                break;
            }
            case "AgentToolUpdatedNtf": {
                const tool = body.tool as ToolCall;
                if (!tool) {
                    this.resync(packet);
                    return;
                }
                const index = message.tool_calls.findIndex(
                    (existing) => existing.id === tool.id,
                );
                const existing = message.tool_calls[index];
                if (
                    tool.run_id !== (existing?.run_id ?? message.run_id) ||
                    (existing && existing.position !== tool.position)
                ) {
                    this.resync(packet);
                    return;
                }
                if (index < 0) message.tool_calls.push(tool);
                else message.tool_calls[index] = tool;
                if (
                    typeof body.context_tokens === "number" &&
                    Number.isFinite(body.context_tokens) &&
                    body.context_tokens > 0
                ) {
                    session.context_tokens = Math.floor(body.context_tokens);
                }
                break;
            }
            case "AgentReasoningDeltaNtf": {
                const block = body.block as ReasoningBlock;
                if (!block || block.run_id !== message.run_id) {
                    this.resync(packet);
                    return;
                }
                const blocks = message.reasoning;
                const existing = blocks.find((value) => value.id === block.id);
                if (existing) {
                    existing.text += block.text;
                    existing.status = block.status;
                } else blocks.push(block);
                break;
            }
            case "AgentTaskUpdatedNtf": {
                const task = body.task as AgentTask | undefined;
                if (
                    !task ||
                    !task.id ||
                    message.status !== 1 ||
                    !session.session.run_id ||
                    session.session.run_id !== message.run_id ||
                    (task.run_id && task.run_id !== message.run_id)
                ) {
                    this.resync(packet);
                    return;
                }
                const taskTurn = task.turn_count || 1;
                const tasks = (message.tasks ??= []);
                const existingIndex = tasks.findIndex(
                    (existing) =>
                        existing.id === task.id &&
                        (existing.turn_count || 1) === taskTurn,
                );
                if (existingIndex < 0) tasks.push(task);
                else tasks[existingIndex] = task;

                const currentActive = (session.session.active_tasks ??= []);
                const activeIndex = currentActive.findIndex(
                    (existing) => existing.id === task.id,
                );
                if (task.status === "running") {
                    if (activeIndex < 0) currentActive.push(task);
                    else currentActive[activeIndex] = task;
                    // 若同一 task_id 进入新一轮追问，清除旧轮次遗留的取消中标记。
                    this.clearCancellingTask(
                        session.session.id,
                        task.id,
                        taskTurn,
                    );
                } else {
                    if (activeIndex >= 0) currentActive.splice(activeIndex, 1);
                    this.clearCancellingTask(session.session.id, task.id);
                }
                if (typeof body.waiting_summary === "string") {
                    session.session.waiting_summary = body.waiting_summary;
                }
                break;
            }
            default:
                throw Error("不支持的服务端通知");
        }
        session.session.revision = revision;
    }
    addCloudProject(name: string, project?: AgentProject) {
        const cloudName = project?.cloud_project || name;
        if (!cloudName) return;
        const existingIndex = this.state.projects.findIndex(
            (item) =>
                (project?.id && item.id === project.id) ||
                item.cloud_project === cloudName,
        );
        if (existingIndex >= 0) {
            const existing = this.state.projects[existingIndex];
            this.state.projects[existingIndex] = {
                ...existing,
                ...(project ?? {}),
                cloud_project: cloudName,
                removed: false,
            };
        } else {
            this.state.projects.push(
                project
                    ? { ...project, cloud_project: cloudName, removed: false }
                    : { id: "", cloud_project: cloudName, removed: false },
            );
        }
        for (const chat of Object.values(this.state.sessions)) {
            if (chat.cloud_project === cloudName && chat.needs_workspace) {
                chat.needs_workspace = false;
                if (
                    chat.recovery_notice ===
                    "原项目目录不可用，请恢复原目录或新建会话"
                )
                    chat.recovery_notice = undefined;
            }
        }
    }
    rememberProject(id: string) {
        this.state.projectPreferences[projectPreferenceKey(this.state)] = id;
    }
    /** 合并业务拒绝与传输失败中语义完全一致的加载态/错误态清理，保留快照、聊天、重发与回滚的差异路径。 */
    handleCommonRequestFailure(
        pending: PendingRequest,
        message: string,
    ): boolean {
        if (pending.name === "AgentModelProviderFetchModelsReq") {
            const remoteMap = (this.state.modelProvider.remoteModels ??= {});
            const prev = remoteMap[pending.target];
            remoteMap[pending.target] = {
                status: "error",
                models: prev?.models ?? [],
                error: message,
            };
            return true;
        }
        if (
            pending.name === "AgentModelProviderGetReq" ||
            pending.name === "AgentModelProviderSetReq"
        ) {
            this.state.modelProvider.error = message;
            this.state.modelProvider.notice = "";
            if (pending.name === "AgentModelProviderGetReq") {
                this.state.modelProvider.settings = null;
                this.clearGlobalUsage();
            }
            return true;
        }
        if (pending.name === "AgentSessionSearchReq") {
            if (
                this.state.sessionSearch?.query === pending.text &&
                pending.searchSeq === this.state.activeSearchSeq
            ) {
                this.state.sessionSearch = {
                    query: pending.text,
                    status: "error",
                    hits: [],
                    error: message,
                };
            }
            return true;
        }
        if (pending.name === "AgentUsageSummaryReq") {
            const current = this.state.usageStats ?? emptyUsageStats();
            if (`${current.scope}:${current.range}` === pending.target) {
                this.state.usageStats = {
                    ...current,
                    status: "error",
                    error: message,
                };
            }
            return true;
        }
        if (
            pending.name === "AgentCustomSkillsListReq" ||
            pending.name === "AgentCustomSkillSaveReq" ||
            pending.name === "AgentCustomSkillDeleteReq"
        ) {
            const current = this.state.customSkills ?? emptyCustomSkills();
            this.state.customSkills = {
                ...current,
                status:
                    pending.name === "AgentCustomSkillsListReq"
                        ? "error"
                        : current.status,
                saving: false,
                error: message,
                notice: "",
            };
            return true;
        }
        if (pending.name === "AgentCliAuthStatusReq") {
            const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
            cliAuth.status = "error";
            cliAuth.error = message;
            return true;
        }
        if (
            pending.name === "AgentCliAuthStartReq" ||
            pending.name === "AgentCliAuthSubmitCodeReq" ||
            pending.name === "AgentCliAuthCancelReq" ||
            pending.name === "AgentCliAuthRefreshReq" ||
            pending.name === "AgentCliAuthLogoutReq" ||
            pending.name === "AgentCliAuthRecoverLockReq"
        ) {
            const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
            const kernelKey = pending.target || "codex";
            cliAuth.kernelErrors[kernelKey] = message;
            delete cliAuth.kernelNotices[kernelKey];
            return true;
        }
        if (pending.name === "AgentStorageUsageReq") {
            this.state.cloudStorage.usageError = message;
            return true;
        }
        if (
            pending.name === "AgentStoragePolicyGetReq" ||
            pending.name === "AgentStoragePolicySetReq"
        ) {
            this.state.cloudStorage.adminError = message;
            this.state.cloudStorage.policy = null;
            return true;
        }
        if (pending.name === "AgentSessionHistoryReq") {
            if (pending.target === this.state.selectedId) {
                this.state.error = message;
                if (!pending.before) this.state.buffered = [];
            }
            return true;
        }
        return false;
    }
    requestRollbackResync(attempt: number) {
        const connection = this.state.connection;
        if (connection.status !== "online" || !connection.gatewayOnline) return;
        const inFlightSnapshot = Object.values(connection.pending).find(
            (request) => request.name === "AgentSnapshotReq",
        );
        if (inFlightSnapshot) {
            this.state.syncing = true;
            inFlightSnapshot.rollbackResync = true;
            inFlightSnapshot.rollbackResyncAttempt =
                inFlightSnapshot.rollbackResyncAttempt ?? attempt;
            return;
        }
        if (Object.keys(connection.pending).length < 16) {
            this.state.syncing = true;
            const effectId = this.request("AgentSnapshotReq", {});
            connection.pending[effectId].rollbackResync = true;
            connection.pending[effectId].rollbackResyncAttempt = attempt;
        } else {
            this.scheduleRollbackResyncRetry(attempt);
        }
    }
    scheduleRollbackResyncRetry(nextAttempt: number) {
        const { connection } = this.state;
        for (const [id, request] of Object.entries(connection.pending)) {
            if (request.name === "RollbackResyncTimer") {
                delete connection.pending[id];
            }
        }
        const seq = ++this.state.sequence;
        const effectId = `tm:${connection.epoch}:${seq}`;
        connection.pending[effectId] = {
            name: "RollbackResyncTimer",
            target: "",
            text: "",
            draftVersion: this.state.draftVersion,
            rollbackResync: true,
            rollbackResyncAttempt: nextAttempt,
        };
        this.effects.push({
            id: effectId,
            kind: "timer.wait",
            input: {
                key: "rollback-resync",
                milliseconds: ROLLBACK_RESYNC_DELAY_MS,
            },
        });
    }
    handleRollbackResyncFailure(pending: PendingRequest, message: string) {
        const attempt = pending.rollbackResyncAttempt ?? 0;
        this.state.pendingRollbackFilesRefresh = true;
        if (attempt < MAX_ROLLBACK_RESYNC_RETRIES) {
            this.state.syncing = true;
            this.state.notice =
                "回滚仍在执行中，正在等待服务端完成后自动同步会话与文件列表…";
            this.state.error = "";
            this.scheduleRollbackResyncRetry(attempt + 1);
            return;
        }
        this.state.syncing = false;
        this.state.notice =
            "同步回滚结果多次超时，页面已保持在线；请稍后手动重连或刷新核查文件状态。";
        this.state.error = message;
    }
    handleRollbackUnconfirmed(pending: PendingRequest, message: string) {
        const connection = this.state.connection;
        const notice =
            "回滚结果尚未确认，正在刷新会话状态并在完成后同步文件列表；为避免重复操作，客户端不会自动重试。";
        this.state.notice = notice;
        this.state.pendingRollbackFilesRefresh = true;
        const nextSeq = (this.state.lastRollbackError?.seq ?? 0) + 1;
        this.state.lastRollbackError = {
            seq: nextSeq,
            sessionId: pending.target,
            checkpointId: pending.text,
            message: `${message}（结果尚未确认，等待同步完成后请核查文件状态）`,
            backupCheckpointId: "",
            partialOrUnconfirmed: true,
        };
        this.state.error = message;
        // 快照请求与回滚共用服务端用户串行锁，等快照返回后再在 snapshot() 中递增 filesRefreshSeq。
        if (connection.status === "online") {
            const hasTimer = Object.values(connection.pending).some(
                (request) => request.name === "RollbackResyncTimer",
            );
            if (!hasTimer) {
                this.requestRollbackResync(0);
            }
        }
    }
    response(pending: PendingRequest, packet: Omit<Packet, "id">) {
        if (
            packet.app !== "agent" ||
            (packet.name !== "RoutingError" &&
                packet.name !== pending.name.replace(/Req$/, "Res"))
        )
            throw Error("服务器响应类型与请求不匹配");
        if (packet.body.ret !== 1) {
            if (
                pending.name.startsWith("AgentCliAuth") &&
                packet.body.status &&
                typeof packet.body.status === "object"
            ) {
                this.applyCliAuthStatus(
                    packet.body.status as CliAuthKernelStatus,
                );
            }
            const error = packet.body.error as { message?: string } | null;
            const message = error?.message || "服务器拒绝了请求";
            if (this.handleCommonRequestFailure(pending, message)) return;
            if (packet.name === "RoutingError") {
                if (pending.name === "AgentWorkspaceRollbackReq") {
                    this.handleRollbackUnconfirmed(pending, message);
                    return;
                }
                if (pending.name === "AgentSessionRewindReq") {
                    this.state.notice =
                        "重发结果尚未确认。请先查看服务器恢复的会话；为避免重复执行，客户端不会自动重发。";
                    this.state.error = message;
                    return;
                }
            }
            if (pending.name === "AgentWorkspaceRollbackReq") {
                const updated = packet.body.chat_session as
                    ChatSession | undefined;
                if (updated?.session?.id) {
                    this.updateSession(updated);
                }
                const backupId = String(packet.body.backup_checkpoint_id ?? "");
                if (backupId || updated?.session?.id) {
                    // 磁盘已回滚或部分变更（已有备份检查点）时同步触发文件与改动面板刷新。
                    this.state.filesRefreshSeq =
                        (this.state.filesRefreshSeq ?? 0) + 1;
                }
                const nextSeq = (this.state.lastRollbackError?.seq ?? 0) + 1;
                this.state.lastRollbackError = {
                    seq: nextSeq,
                    sessionId: pending.target,
                    checkpointId: pending.text,
                    message,
                    backupCheckpointId: backupId,
                    partialOrUnconfirmed: Boolean(
                        backupId || updated?.session?.id,
                    ),
                };
                this.state.error = message;
                // 若因回滚落库未确认进入只读态，主动发一次轻量 history(0) 触发服务端 Store.reload 恢复权威状态。
                if (
                    updated?.read_only &&
                    updated.session?.id &&
                    updated.session.id === this.state.selectedId &&
                    this.state.connection.status === "online" &&
                    Object.keys(this.state.connection.pending).length < 16
                ) {
                    this.history();
                }
                return;
            }
            if (pending.name === "AgentSnapshotReq" && packet.body.ret === 4)
                this.unavailable();
            else if (
                pending.name === "AgentSnapshotReq" &&
                pending.rollbackResync &&
                this.state.connection.status === "online" &&
                this.state.connection.gatewayOnline
            )
                this.handleRollbackResyncFailure(pending, message);
            else if (pending.name === "AgentSnapshotReq")
                this.offline(message, !this.state.connection.gatewayOnline);
            else this.state.error = message;
            return;
        }
        switch (pending.name) {
            case "AgentStorageUsageReq":
                this.state.cloudStorage.usage =
                    packet.body as unknown as CloudStorageUsage;
                this.state.cloudStorage.usageError = "";
                break;
            case "AgentModelProviderGetReq":
                this.state.modelProvider.settings =
                    (packet.body.model_provider as AgentModelProvider | null) ??
                    null;
                this.state.modelProvider.error = "";
                if (!this.state.modelProvider.settings) {
                    this.clearGlobalUsage();
                }
                break;
            case "AgentModelProviderSetReq":
                this.state.modelProvider.notice = "模型服务已更新";
                this.state.modelProvider.error = "";
                this.state.modelProvider.remoteModels = {};
                this.onlineRequest("AgentModelProviderGetReq");
                this.onlineRequest("AgentSnapshotReq");
                break;
            case "AgentModelProviderFetchModelsReq": {
                const remoteMap = (this.state.modelProvider.remoteModels ??=
                    {});
                remoteMap[pending.target] = {
                    status: "ready",
                    models:
                        (packet.body.models as RemoteModelInfo[] | undefined) ??
                        [],
                    error: "",
                };
                break;
            }
            case "AgentStoragePolicyGetReq":
                this.state.cloudStorage.policy =
                    (packet.body.storage_limit as CloudStorageLimit | null) ??
                    null;
                this.state.cloudStorage.adminError = "";
                break;
            case "AgentStoragePolicySetReq":
                this.state.cloudStorage.notice = "个人云端存储上限已更新";
                this.onlineRequest("AgentStoragePolicyGetReq");
                this.onlineRequest("AgentStorageUsageReq");
                break;
            case "AgentSnapshotReq": {
                const page = packet.body.snapshot as AgentSnapshot;
                if (
                    !page ||
                    page.username !== this.state.configuration.username ||
                    (pending.target && pending.target !== page.user_id)
                )
                    throw Error("服务器快照身份不匹配");
                const isLogin = Boolean(pending.target);
                const chain = pending.chain ?? 0;
                const nextCursor = page.next_cursor ?? "";
                if (
                    this.state.snapshotBuffer &&
                    this.state.snapshotBuffer.chain > chain
                )
                    break;
                if (
                    pending.cursor &&
                    (!this.state.snapshotBuffer ||
                        this.state.snapshotBuffer.chain !== chain)
                )
                    break;
                if (!nextCursor && !pending.cursor) {
                    this.state.snapshotBuffer = null;
                    this.snapshot(page, isLogin);
                    break;
                }
                const buffer = pending.cursor
                    ? this.state.snapshotBuffer!
                    : {
                          chain,
                          user_id: page.user_id,
                          username: page.username,
                          projects: [],
                          chat_sessions: [],
                          models: page.models ?? [],
                          default_model_id: page.default_model_id ?? "",
                          permission_model_id: page.permission_model_id ?? "",
                          subagent_model_id: page.subagent_model_id ?? "",
                          max_message_length: page.max_message_length,
                          default_reasoning_effort:
                              page.default_reasoning_effort ?? "",
                          default_context_window: page.default_context_window,
                          kernels: page.kernels ?? [],
                          login: isLogin,
                      };
                buffer.projects.push(...(page.projects ?? []));
                buffer.chat_sessions.push(...(page.chat_sessions ?? []));
                if (nextCursor) {
                    const nextPage = (pending.page ?? 1) + 1;
                    if (nextCursor === (pending.cursor ?? "") || nextPage > 200)
                        throw Error("服务器快照分页游标无效");
                    this.state.snapshotBuffer = buffer;
                    if (!buffer.login) this.state.syncing = true;
                    const nextEffectId = this.request(
                        "AgentSnapshotReq",
                        { cursor: nextCursor },
                        pending.target,
                        "",
                        undefined,
                        nextCursor,
                        nextPage,
                        chain,
                    );
                    if (pending.rollbackResync) {
                        const nextPending =
                            this.state.connection.pending[nextEffectId];
                        if (nextPending) {
                            nextPending.rollbackResync = true;
                            nextPending.rollbackResyncAttempt =
                                pending.rollbackResyncAttempt;
                        }
                    }
                    break;
                }
                this.state.snapshotBuffer = null;
                this.snapshot(
                    {
                        user_id: buffer.user_id,
                        username: buffer.username,
                        projects: buffer.projects,
                        chat_sessions: buffer.chat_sessions,
                        models: buffer.models,
                        default_model_id: buffer.default_model_id,
                        permission_model_id: buffer.permission_model_id,
                        subagent_model_id: buffer.subagent_model_id,
                        max_message_length: buffer.max_message_length,
                        default_reasoning_effort:
                            buffer.default_reasoning_effort,
                        default_context_window: buffer.default_context_window,
                        kernels: buffer.kernels,
                    },
                    buffer.login,
                );
                break;
            }
            case "AgentSessionHistoryReq": {
                if (pending.target !== this.state.selectedId) break;
                const page = packet.body.chat_session as ChatSession;
                if (page?.session.id !== pending.target)
                    throw Error("历史响应会话不匹配");
                if (pending.before) {
                    const current = this.state.sessions[pending.target].session;
                    const start = page.session.message_start ?? 0;
                    if (
                        start + page.session.messages.length !==
                            pending.before ||
                        start >= pending.before
                    )
                        throw Error("历史响应位置无效");
                    if (current.message_start === pending.before) {
                        current.messages = [
                            ...page.session.messages,
                            ...current.messages,
                        ];
                        current.message_start = start;
                    }
                    break;
                }
                this.updateSession(page);
                const buffered = this.state.buffered;
                this.state.buffered = [];
                for (const update of buffered) this.notification(update);
                break;
            }
            case "AgentChatReq": {
                const session = packet.body.chat_session as ChatSession;
                const remaining =
                    (this.state.drafts[pending.target] ?? "") === pending.text
                        ? ""
                        : (this.state.drafts[pending.target] ?? "");
                if (pending.target)
                    this.state.drafts[pending.target] = remaining;
                else if (pending.draftVersion === this.state.draftVersion) {
                    this.state.drafts[session.session.id] = remaining;
                    this.state.drafts[""] = "";
                }
                if (
                    this.state.selectedId === pending.target &&
                    (pending.target !== "" ||
                        pending.draftVersion === this.state.draftVersion)
                )
                    this.state.selectedId = session.session.id;
                this.updateSession(session);
                if (
                    !pending.target &&
                    this.state.selectedId === session.session.id
                )
                    this.history();
                if (!pending.target) this.state.draftVersion++;
                this.state.chatAcceptedSeq =
                    (this.state.chatAcceptedSeq ?? 0) + 1;
                this.state.notice = "";
                break;
            }
            case "AgentSessionForkReq": {
                const forked = packet.body.chat_session as ChatSession;
                const forkedId = forked?.session?.id;
                if (!forkedId) throw Error("服务器返回了无效分支会话");
                this.discardHistoryRequests();
                if (
                    this.state.selectedId &&
                    this.state.selectedId !== forkedId
                ) {
                    const prev = this.state.sessions[this.state.selectedId];
                    if (prev) prev.session.messages = [];
                }
                this.state.selectedId = forkedId;
                this.state.error = "";
                this.updateSession(forked, false);
                this.history(0);
                break;
            }
            case "AgentSessionRewindReq": {
                const rewound = packet.body.chat_session as ChatSession;
                const sid = rewound?.session?.id;
                if (!sid) throw Error("服务器返回了无效会话");
                const prevRevision =
                    this.state.sessions[sid]?.session.revision ?? -1;
                const invalidated = this.updateSession(rewound);
                if (!invalidated && rewound.session.revision !== prevRevision) {
                    this.invalidateSearchForHistoryChange(sid);
                }
                this.state.chatAcceptedSeq =
                    (this.state.chatAcceptedSeq ?? 0) + 1;
                this.state.error = "";
                this.state.notice = "";
                break;
            }
            case "AgentWorkspaceRollbackReq": {
                const updated = packet.body.chat_session as ChatSession;
                if (updated?.session?.id) {
                    this.updateSession(updated);
                }
                const nextSeq = (this.state.lastRollback?.seq ?? 0) + 1;
                this.state.lastRollback = {
                    seq: nextSeq,
                    sessionId: pending.target,
                    checkpointId: pending.text,
                    backupCheckpointId: String(
                        packet.body.backup_checkpoint_id ?? "",
                    ),
                    restoredCount: Number(packet.body.restored_count ?? 0),
                    deletedCount: Number(packet.body.deleted_count ?? 0),
                };
                this.state.filesRefreshSeq =
                    (this.state.filesRefreshSeq ?? 0) + 1;
                this.state.lastRollbackError = undefined;
                this.state.error = "";
                break;
            }
            case "AgentTaskCancelReq": {
                // 仅当目标任务仍属于同一主 Run、仍在运行且轮次未变更时才维持“正在取消”，防终态或追问先到导致误亮。
                if (pending.target && pending.text && pending.runId) {
                    const current = this.state.sessions[pending.target];
                    const targetTurn = pending.turnCount || 1;
                    const liveTask = activeTasks(current).find(
                        (item) => item.id === pending.text,
                    );
                    if (
                        current?.session.run_id === pending.runId &&
                        liveTask &&
                        (liveTask.turn_count || 1) === targetTurn
                    ) {
                        const map = (this.state.cancellingTasks ??= {});
                        const list = (map[pending.target] ??= []);
                        if (
                            !list.some(
                                (entry) =>
                                    entry.taskId === pending.text &&
                                    entry.runId === pending.runId &&
                                    entry.turnCount === targetTurn,
                            )
                        ) {
                            list.push({
                                taskId: pending.text,
                                runId: pending.runId,
                                turnCount: targetTurn,
                            });
                        }
                    }
                }
                break;
            }
            case "AgentSessionModelSetReq":
            case "AgentQuestionAnswerReq":
            case "AgentSessionUpdateReq":
            case "AgentSteerCancelReq":
            case "AgentSteerEditReq":
                this.updateSession(packet.body.chat_session as ChatSession);
                break;
            case "AgentSessionSearchReq": {
                if (
                    this.state.sessionSearch?.query === pending.text &&
                    pending.searchSeq === this.state.activeSearchSeq
                ) {
                    this.state.sessionSearch = {
                        query: pending.text,
                        status: "ready",
                        hits:
                            (packet.body.hits as
                                SessionSearchHit[] | undefined) ?? [],
                        error: "",
                    };
                }
                break;
            }
            case "AgentUsageSummaryReq": {
                const current = this.state.usageStats ?? emptyUsageStats();
                if (`${current.scope}:${current.range}` === pending.target) {
                    const total = (packet.body.total as
                        TokenUsage | undefined) ?? {
                        input_tokens: 0,
                        cached_tokens: 0,
                        output_tokens: 0,
                        requests: 0,
                    };
                    this.state.usageStats = {
                        ...current,
                        status: "ready",
                        total,
                        by_model:
                            (packet.body.by_model as
                                UsageDimensionEntry[] | undefined) ?? [],
                        by_purpose:
                            (packet.body.by_purpose as
                                UsageDimensionEntry[] | undefined) ?? [],
                        by_user:
                            (packet.body.by_user as
                                UsageUserEntry[] | undefined) ?? [],
                        error: "",
                    };
                }
                break;
            }
            case "AgentCustomSkillsListReq": {
                const current = this.state.customSkills ?? emptyCustomSkills();
                this.state.customSkills = {
                    ...current,
                    status: "ready",
                    saving: false,
                    skills:
                        (packet.body.skills as CustomSkill[] | undefined) ?? [],
                    builtin_skills:
                        (packet.body.builtin_skills as
                            BuiltinSkillSummary[] | undefined) ?? [],
                    error: "",
                };
                break;
            }
            case "AgentCustomSkillSaveReq": {
                const current = this.state.customSkills ?? emptyCustomSkills();
                this.state.customSkills = {
                    ...current,
                    status: "ready",
                    saving: false,
                    skills:
                        (packet.body.skills as CustomSkill[] | undefined) ??
                        current.skills,
                    error: "",
                    notice: "已保存个人技能（新开会话后生效）",
                };
                break;
            }
            case "AgentCustomSkillDeleteReq": {
                const current = this.state.customSkills ?? emptyCustomSkills();
                this.state.customSkills = {
                    ...current,
                    status: "ready",
                    saving: false,
                    skills:
                        (packet.body.skills as CustomSkill[] | undefined) ??
                        current.skills,
                    error: "",
                    notice: "已删除个人技能",
                };
                break;
            }
            case "AgentPreferenceSetReq": {
                this.state.defaultModelId = String(
                    packet.body.model_id || this.state.defaultModelId,
                );
                this.state.defaultReasoningEffort = String(
                    packet.body.reasoning_effort ?? "",
                );
                break;
            }
            case "AgentCloudProjectCreateReq": {
                const project = packet.body.project as AgentProject | undefined;
                const name =
                    project?.cloud_project || String(packet.body.name ?? "");
                this.addCloudProject(name, project);
                if (
                    !this.state.selectedId &&
                    this.state.draftVersion === pending.draftVersion
                )
                    this.rememberProject(name);
                break;
            }
            // Cancellation is acknowledged here, but the run stays active until its terminal update.
            case "AgentMessageCancelReq":
                break;
            case "AgentCliAuthStatusReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernels =
                    (packet.body.kernels as
                        CliAuthKernelStatus[] | undefined) ?? [];
                cliAuth.status = "ready";
                cliAuth.error = "";
                for (const item of kernels) {
                    this.applyCliAuthStatus(item);
                    if (item.status !== "pending_login") {
                        delete cliAuth.flows[item.kernel_type];
                    }
                }
                break;
            }
            case "AgentCliAuthStartReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = pending.target;
                const status = packet.body.status as
                    CliAuthKernelStatus | undefined;
                if (status) this.applyCliAuthStatus(status);
                delete cliAuth.kernelErrors[kernelKey];
                const flowId = String(packet.body.flow_id ?? "");
                if (flowId) {
                    cliAuth.flows[kernelKey] = {
                        kernel_type: kernelKey,
                        flow_id: flowId,
                        flow_state: "pending",
                        verification_url: String(
                            packet.body.verification_url ?? "",
                        ),
                        user_code: String(packet.body.user_code ?? ""),
                        needs_callback_code: Boolean(
                            packet.body.needs_callback_code,
                        ),
                        message: "",
                    };
                    delete cliAuth.kernelNotices[kernelKey];
                } else {
                    delete cliAuth.flows[kernelKey];
                    cliAuth.kernelNotices[kernelKey] = "授权已保存";
                }
                break;
            }
            case "AgentCliAuthSubmitCodeReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = pending.target;
                const status = packet.body.status as
                    CliAuthKernelStatus | undefined;
                if (status) this.applyCliAuthStatus(status);
                delete cliAuth.kernelErrors[kernelKey];
                cliAuth.kernelNotices[kernelKey] = "已提交授权码，正在校验…";
                break;
            }
            case "AgentCliAuthCancelReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = pending.target;
                const status = packet.body.status as
                    CliAuthKernelStatus | undefined;
                if (status) this.applyCliAuthStatus(status);
                delete cliAuth.flows[kernelKey];
                delete cliAuth.kernelErrors[kernelKey];
                cliAuth.kernelNotices[kernelKey] = "已取消登录流程";
                break;
            }
            case "AgentCliAuthRefreshReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = pending.target;
                const status = packet.body.status as
                    CliAuthKernelStatus | undefined;
                if (status) this.applyCliAuthStatus(status);
                delete cliAuth.kernelErrors[kernelKey];
                cliAuth.kernelNotices[kernelKey] = "已刷新授权状态与模型清单";
                break;
            }
            case "AgentCliAuthLogoutReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = pending.target;
                const status = packet.body.status as
                    CliAuthKernelStatus | undefined;
                if (status) this.applyCliAuthStatus(status);
                delete cliAuth.flows[kernelKey];
                delete cliAuth.kernelErrors[kernelKey];
                cliAuth.kernelNotices[kernelKey] = "已退出登录并清理凭据";
                break;
            }
            case "AgentCliAuthRecoverLockReq": {
                const cliAuth = (this.state.cliAuth ??= emptyCliAuth());
                const kernelKey = pending.target;
                const status = packet.body.status as
                    CliAuthKernelStatus | undefined;
                if (status) this.applyCliAuthStatus(status);
                const recoverState = String(packet.body.state ?? "");
                if (
                    recoverState === "confirmed_destroyed" ||
                    recoverState === "cleared"
                ) {
                    delete cliAuth.kernelErrors[kernelKey];
                    cliAuth.kernelNotices[kernelKey] =
                        recoverState === "confirmed_destroyed"
                            ? "已确认旧沙盒彻底销毁并解除锁定"
                            : "已核实无残留执行并解除锁定";
                } else {
                    delete cliAuth.kernelNotices[kernelKey];
                    cliAuth.kernelErrors[kernelKey] =
                        recoverState === "busy"
                            ? "当前存在运行中的 Codex 任务，请先停止后再检查"
                            : "仍无法确认旧沙盒已销毁，已保持锁定保护凭据安全";
                }
                break;
            }
        }
    }
    effect(payload: Record<string, unknown>) {
        const connection = this.state.connection;
        const id = String(payload.id ?? "");
        const pending = connection.pending[id];
        if (!pending) return;
        delete connection.pending[id];
        if (pending.name === "RollbackResyncTimer") {
            if (payload.error) return;
            if (
                connection.status === "online" &&
                connection.gatewayOnline &&
                this.state.pendingRollbackFilesRefresh
            ) {
                this.requestRollbackResync(pending.rollbackResyncAttempt ?? 1);
            }
            return;
        }
        if (payload.error) {
            const message = String(payload.error);
            if (pending.name === "AgentWorkspaceRollbackReq") {
                this.handleRollbackUnconfirmed(pending, message);
                return;
            }
            if (pending.name === "AgentSessionRewindReq") {
                this.state.notice =
                    "重发结果尚未确认。请先查看服务器恢复的会话；为避免重复执行，客户端不会自动重发。";
            }
            if (pending.name === "AgentChatReq") {
                this.state.notice =
                    "发送结果尚未确认。重连后请先查看会话；为避免重复执行，客户端不会自动重发。";
            }
            if (this.handleCommonRequestFailure(pending, message)) return;
            if (pending.name === "AgentSnapshotReq") {
                if (
                    pending.rollbackResync &&
                    connection.status === "online" &&
                    connection.gatewayOnline
                ) {
                    this.handleRollbackResyncFailure(pending, message);
                    return;
                }
                this.offline(message, !connection.gatewayOnline);
                return;
            }
            this.state.error = message;
            return;
        }
        const value = (payload.value ?? {}) as {
            kind?: unknown;
            data?: unknown;
        };
        if (
            (value.kind !== 2 && value.kind !== 4) ||
            typeof value.data !== "string"
        )
            throw Error("网关响应格式无效");
        const decoded = decodeBody(
            "agent",
            value.kind,
            value.data,
            gatewayMaxMessageBytes,
        );
        this.response(pending, decoded);
    }
    finish(): Transition<AgentState> {
        return { state: this.state, effects: this.effects };
    }
}

export function startAgent(previous: AgentState): Transition<AgentState> {
    const turn = new Turn(
        previous.version === 1 ? previous : initialAgentState(),
    );
    const connection = turn.state.connection;
    const pendingRequests = Object.values(connection.pending);
    if (
        pendingRequests.some(
            (request) => request.name === "AgentWorkspaceRollbackReq",
        )
    ) {
        turn.state.pendingRollbackFilesRefresh = true;
        turn.state.notice =
            "上次回滚结果尚未确认，恢复连接后将先同步会话再刷新文件列表，不会自动重试。";
    } else if (
        pendingRequests.some(
            (request) => request.name === "AgentSessionRewindReq",
        )
    ) {
        turn.state.notice = "上次重发的结果未确认，请先查看服务器恢复的会话。";
    } else if (
        pendingRequests.some((request) => request.name === "AgentChatReq")
    )
        turn.state.notice = "上次发送的结果未确认，请先查看服务器恢复的会话。";
    connection.pending = {};
    connection.gatewayOnline = false;
    turn.state.cancellingTasks = {};
    turn.state.buffered = [];
    turn.state.snapshotBuffer = null;
    turn.state.syncing = false;
    connection.status = "offline";
    turn.state.sessionSearch = emptySessionSearch();
    turn.state.usageStats = emptyUsageStats();
    turn.state.customSkills = emptyCustomSkills();
    turn.state.cliAuth = emptyCliAuth();
    turn.state.cloudStorage = emptyStorage();
    turn.state.modelProvider = emptyModelProvider();
    return turn.finish();
}

function assertEditableSession(
    state: AgentState,
    sessionId: string,
): ChatSession {
    if (state.connection.status !== "online" || state.syncing)
        throw Error("请等待连接和会话恢复");
    if (!sessionId || !state.sessions[sessionId]) throw Error("会话不存在");
    const session = state.sessions[sessionId];
    if (session.read_only) throw Error("此会话仅可阅读，请另开会话");
    if (session.needs_workspace)
        throw Error("原项目目录不可用，请先重建项目目录");
    if (session.session.run_id)
        throw Error("当前会话有任务正在执行，请等待完成或停止后再操作");
    if (
        isSending(state, sessionId) ||
        isForkingSession(state, sessionId) ||
        isRewindingSession(state, sessionId) ||
        isRollingBackWorkspace(state, sessionId)
    )
        throw Error("正在处理请求，请稍候");
    return session;
}

function assertRewindModel(
    state: AgentState,
    session: ChatSession,
    attachments: readonly ChatAttachment[],
    imageUnsupportedMessage: string,
) {
    const models = activeKernelModels(state, session);
    const modelId = activeModelId(state, session);
    const selectedModel = models.find((item) => item.id === modelId);
    if (!models.length) throw Error("Agent 管理员尚未配置模型服务");
    if (!selectedModel) throw Error("原模型不可用，请重新选择");
    if (
        attachments.some((item) => item.kind === "image") &&
        !selectedModel.image_input
    )
        throw Error(imageUnsupportedMessage);
}

export function reduceAgent(
    previous: AgentState,
    command: Command,
): Transition<AgentState> {
    const turn = new Turn(previous);
    const state = turn.state;
    const body = (command.payload ?? {}) as Record<string, Json>;
    try {
        switch (command.type) {
            case "$interrupted":
                return { state: previous };
            case "$effect":
                turn.effect(body);
                break;
            case "$gateway":
                if (body.kind === "status") {
                    if (body.status === "online") {
                        state.connection.gatewayOnline = true;
                        if (
                            state.configuration.enabled &&
                            state.configuration.userId
                        )
                            turn.restoreSnapshot();
                    } else if (body.status === "offline") {
                        state.connection.gatewayOnline = false;
                        turn.offline(
                            typeof body.message === "string"
                                ? body.message
                                : "",
                            true,
                        );
                    }
                } else if (body.kind === "notification") {
                    if (!state.configuration.enabled) break;
                    if (
                        typeof body.app !== "string" ||
                        typeof body.data !== "string"
                    )
                        throw Error("服务器应发送二进制 protobuf 消息");
                    const decoded = decodeBody(
                        body.app,
                        3,
                        body.data,
                        gatewayMaxMessageBytes,
                    );
                    turn.notification({ ...decoded, id: 0 });
                }
                break;
            case "$user": {
                const url = String(body.url ?? "").trim();
                const username = String(body.username ?? "").trim();
                const userId = String(body.userId ?? "");
                if (!url || !username || !userId)
                    throw Error("宿主登录信息无效");
                const changedUser =
                    userId !== state.configuration.userId ||
                    username !== state.configuration.username ||
                    url !== state.configuration.url;
                state.configuration = { url, username, userId, enabled: true };
                if (changedUser) {
                    state.sessions = {};
                    state.models = [];
                    state.kernels = [];
                    state.draftKernelType = "native";
                    state.draftKernelModels = {};
                    state.defaultModelId = "";
                    state.subagentModelId = "";
                    state.defaultReasoningEffort = "";
                    state.defaultContextWindow = DEFAULT_CONTEXT_WINDOW;
                    state.selectedId = "";
                    state.drafts = { "": "" };
                    state.cancellingTasks = {};
                    state.projects = [];
                    state.maxMessageLength = DEFAULT_MAX_MESSAGE_BYTES;
                    state.draftVersion++;
                    state.notice = "";
                    state.sessionSearch = emptySessionSearch();
                    state.usageStats = emptyUsageStats();
                    state.cliAuth = emptyCliAuth();
                }
                if (state.connection.gatewayOnline) turn.restoreSnapshot();
                break;
            }
            case "project.update":
            case "project.delete":
            case "session.delete": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const name =
                    command.type === "project.update"
                        ? "AgentProjectUpdateReq"
                        : command.type === "project.delete"
                          ? "AgentProjectDeleteReq"
                          : "AgentSessionDeleteReq";
                turn.request(name, body);
                break;
            }
            case "session.update": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const sessionId = String(body.session_id ?? "").trim();
                if (!sessionId || !state.sessions[sessionId])
                    throw Error("会话不存在");
                const payload: Record<string, unknown> = {
                    session_id: sessionId,
                };
                if (typeof body.title === "string") {
                    const trimmed = body.title.trim();
                    if (!trimmed) throw Error("会话标题不能为空");
                    payload.title = trimmed;
                } else if (typeof body.pinned === "boolean") {
                    payload.pinned = body.pinned;
                } else {
                    throw Error("缺少有效的会话变更内容");
                }
                state.error = "";
                turn.request("AgentSessionUpdateReq", payload, sessionId);
                break;
            }
            case "session.fork": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const sessionId = String(body.session_id ?? "").trim();
                const anchorMessageId = String(
                    body.anchor_message_id ?? "",
                ).trim();
                const mode =
                    body.mode === "before"
                        ? "before"
                        : body.mode === undefined || body.mode === "after"
                          ? "after"
                          : "";
                if (!sessionId || !state.sessions[sessionId])
                    throw Error("会话不存在");
                const session = state.sessions[sessionId];
                if (!activeKernelCapabilities(state, session).supports_fork)
                    throw Error("当前引擎不支持会话分叉");
                if (session.needs_workspace)
                    throw Error("原项目目录不可用，请先重建项目目录");
                if (session.session.run_id)
                    throw Error(
                        "当前会话有任务正在执行，请等待完成或停止后再分叉",
                    );
                if (isForkingSession(state, sessionId))
                    throw Error("正在创建会话分支，请稍候");
                if (isRollingBackWorkspace(state, sessionId))
                    throw Error("正在回滚项目代码，请稍候");
                if (!anchorMessageId) throw Error("缺少分叉锚点消息");
                if (!mode) throw Error("无效的分叉模式");
                state.error = "";
                turn.request(
                    "AgentSessionForkReq",
                    {
                        session_id: sessionId,
                        anchor_message_id: anchorMessageId,
                        mode,
                    },
                    sessionId,
                );
                break;
            }
            case "message.edit_resend": {
                const sessionId = String(body.session_id ?? "").trim();
                const messageId = String(body.message_id ?? "").trim();
                const text = typeof body.text === "string" ? body.text : "";
                const session = assertEditableSession(state, sessionId);
                if (!activeKernelCapabilities(state, session).supports_rewind)
                    throw Error(
                        "当前外部引擎不支持回溯重发，请使用「从此分叉」",
                    );
                const targetMsg = session.session.messages.find(
                    (item) => item.id === messageId,
                );
                if (!targetMsg || targetMsg.role !== 1)
                    throw Error("未找到要编辑的历史消息");
                const attachments = targetMsg.attachments ?? [];
                const limit = resolveMaxMessageBytes(state);
                if (utf8ByteLength(text) > limit)
                    throw Error(`输入不能超过 ${limit} 字节`);
                if (!text.trim() && attachments.length === 0)
                    throw Error("请输入消息内容");
                assertRewindModel(
                    state,
                    session,
                    attachments,
                    "当前所选模型不支持图片输入，请切换支持识图的模型后再重发",
                );
                state.error = "";
                turn.request(
                    "AgentSessionRewindReq",
                    {
                        session_id: sessionId,
                        anchor_message_id: messageId,
                        mode: "edit",
                        text,
                    },
                    sessionId,
                );
                break;
            }
            case "message.regenerate": {
                const sessionId = String(body.session_id ?? "").trim();
                const messageId = String(body.message_id ?? "").trim();
                const session = assertEditableSession(state, sessionId);
                if (!activeKernelCapabilities(state, session).supports_rewind)
                    throw Error(
                        "当前外部引擎不支持重新生成，请使用「从此分叉」",
                    );
                const messages = session.session.messages;
                const msgIndex = messages.findIndex(
                    (item) => item.id === messageId,
                );
                const assistantMsg =
                    msgIndex >= 0 ? messages[msgIndex] : undefined;
                if (
                    !assistantMsg ||
                    assistantMsg.role !== 2 ||
                    assistantMsg.status === 1
                )
                    throw Error("仅支持重新生成已结束的助手回复");
                const pairedUser =
                    msgIndex > 0 && messages[msgIndex - 1]?.role === 1
                        ? messages[msgIndex - 1]
                        : undefined;
                assertRewindModel(
                    state,
                    session,
                    pairedUser?.attachments ?? [],
                    "当前所选模型不支持图片输入，请切换支持识图的模型后再重新生成",
                );
                state.error = "";
                turn.request(
                    "AgentSessionRewindReq",
                    {
                        session_id: sessionId,
                        anchor_message_id: messageId,
                        mode: "regenerate",
                        text: "",
                    },
                    sessionId,
                );
                break;
            }
            case "workspace.rollback": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const sessionId = String(body.session_id ?? "").trim();
                const checkpointId = String(body.checkpoint_id ?? "").trim();
                const expectedTreeId = String(
                    body.expected_tree_id ?? "",
                ).trim();
                if (!sessionId || !state.sessions[sessionId])
                    throw Error("会话不存在");
                if (!checkpointId) throw Error("缺少检查点标识");
                if (!/^[0-9a-f]{40}$/.test(expectedTreeId))
                    throw Error("缺少有效的回滚预览凭据，请先刷新预览");
                const session = state.sessions[sessionId];
                if (session.read_only)
                    throw Error("此会话仅可阅读，请另开会话");
                if (session.needs_workspace)
                    throw Error("原项目目录不可用，请先重建项目目录");
                for (const peer of Object.values(state.sessions)) {
                    if (
                        peer.session.run_id &&
                        peer.cloud_project &&
                        peer.cloud_project === session.cloud_project
                    ) {
                        throw Error(
                            "当前项目有任务正在执行，请先停止或等待完成后再回滚代码",
                        );
                    }
                }
                if (
                    isSending(state, sessionId) ||
                    isForkingSession(state, sessionId) ||
                    isRewindingSession(state, sessionId) ||
                    isRollingBackWorkspace(state, sessionId)
                )
                    throw Error("正在处理请求，请稍候");
                state.error = "";
                turn.request(
                    "AgentWorkspaceRollbackReq",
                    {
                        session_id: sessionId,
                        checkpoint_id: checkpointId,
                        expected_tree_id: expectedTreeId,
                    },
                    sessionId,
                    checkpointId,
                );
                break;
            }
            case "steer.cancel": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const sessionId = String(body.session_id ?? "").trim();
                const runId = String(body.run_id ?? "").trim();
                const steerId = String(body.steer_id ?? "").trim();
                const session = state.sessions[sessionId];
                if (
                    !session ||
                    !session.session.run_id ||
                    session.session.run_id !== runId
                )
                    throw Error("该插话已注入任务，无法撤回");
                if (isCancellingRun(state, sessionId))
                    throw Error("正在停止当前任务");
                if (!steerId) throw Error("插话标识无效");
                state.error = "";
                turn.request(
                    "AgentSteerCancelReq",
                    {
                        session_id: sessionId,
                        run_id: runId,
                        steer_id: steerId,
                    },
                    sessionId,
                );
                break;
            }
            case "steer.edit": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const sessionId = String(body.session_id ?? "").trim();
                const runId = String(body.run_id ?? "").trim();
                const steerId = String(body.steer_id ?? "").trim();
                const text = typeof body.text === "string" ? body.text : "";
                const session = state.sessions[sessionId];
                if (
                    !session ||
                    !session.session.run_id ||
                    session.session.run_id !== runId
                )
                    throw Error("该插话已注入任务，无法修改");
                if (isCancellingRun(state, sessionId))
                    throw Error("正在停止当前任务");
                if (!steerId) throw Error("插话标识无效");
                const limit = resolveMaxMessageBytes(state);
                if (!text.trim() || utf8ByteLength(text) > limit)
                    throw Error(`插话内容不能为空且不能超过 ${limit} 字节`);
                state.error = "";
                turn.request(
                    "AgentSteerEditReq",
                    {
                        session_id: sessionId,
                        run_id: runId,
                        steer_id: steerId,
                        text,
                    },
                    sessionId,
                );
                break;
            }
            case "session.search": {
                const query = String(body.query ?? "").trim();
                if (!query) {
                    turn.discardSearchRequests();
                    state.sessionSearch = emptySessionSearch();
                    break;
                }
                if (state.connection.status !== "online") {
                    turn.discardSearchRequests();
                    state.sessionSearch = {
                        query,
                        status: "idle",
                        hits: [],
                        error: "",
                    };
                    break;
                }
                const limitRaw = Number(body.limit);
                const limit =
                    Number.isInteger(limitRaw) &&
                    limitRaw >= 1 &&
                    limitRaw <= 50
                        ? limitRaw
                        : 20;
                const inFlightEntry = Object.values(
                    state.connection.pending,
                ).find(
                    (request) =>
                        request.name === "AgentSessionSearchReq" &&
                        request.text === query,
                );
                state.sessionSearch = {
                    query,
                    status: "loading",
                    hits:
                        state.sessionSearch?.query === query
                            ? state.sessionSearch.hits
                            : [],
                    error: "",
                };
                if (!inFlightEntry) {
                    turn.discardSearchRequests();
                    const searchSeq = (state.searchRequestSeq ?? 0) + 1;
                    state.searchRequestSeq = searchSeq;
                    state.activeSearchSeq = searchSeq;
                    const effectId = turn.request(
                        "AgentSessionSearchReq",
                        { query, limit },
                        "",
                        query,
                    );
                    state.connection.pending[effectId].searchSeq = searchSeq;
                } else {
                    state.activeSearchSeq = inFlightEntry.searchSeq;
                }
                break;
            }
            case "models.refresh":
                turn.onlineRequest("AgentSnapshotReq");
                break;
            case "model_provider.load":
                state.modelProvider = emptyModelProvider();
                turn.onlineRequest("AgentModelProviderGetReq");
                break;
            case "model_provider.set":
                if (!state.modelProvider.settings)
                    throw Error("需要 Agent 管理员权限");
                state.modelProvider.error = "";
                state.modelProvider.notice = "";
                turn.onlineRequest("AgentModelProviderSetReq", body);
                break;
            case "model_provider.fetchModels": {
                if (!state.modelProvider.settings)
                    throw Error("需要 Agent 管理员权限");
                if (state.connection.status !== "online")
                    throw Error("请先连接 Agent 服务");
                const targetKey = String(
                    body.rowKey ?? body.provider_id ?? "",
                ).trim();
                if (!targetKey) throw Error("缺少供应商标识");
                const inFlight = Object.values(state.connection.pending).some(
                    (request) =>
                        request.name === "AgentModelProviderFetchModelsReq" &&
                        request.target === targetKey,
                );
                if (inFlight) break;
                const remoteMap = (state.modelProvider.remoteModels ??= {});
                const prev = remoteMap[targetKey];
                remoteMap[targetKey] = {
                    status: "loading",
                    models: prev?.models ?? [],
                    error: "",
                };
                turn.request(
                    "AgentModelProviderFetchModelsReq",
                    {
                        provider_id: String(body.provider_id ?? ""),
                        api_mode: String(body.api_mode ?? ""),
                        base_url: String(body.base_url ?? ""),
                        api_key: String(body.api_key ?? ""),
                    },
                    targetKey,
                );
                break;
            }
            case "storage.load":
                state.cloudStorage.usageError = "";
                state.cloudStorage.adminError = "";
                turn.onlineRequest("AgentStorageUsageReq");
                turn.onlineRequest("AgentStoragePolicyGetReq");
                break;
            case "usage.load": {
                const prev = state.usageStats ?? emptyUsageStats();
                const rawScope = String(body.scope ?? prev.scope);
                const scope: UsageScope = rawScope === "all" ? "all" : "me";
                if (scope === "all" && !state.modelProvider.settings) {
                    throw Error("需要 Agent 管理员权限");
                }
                const rawRange = String(body.range ?? prev.range);
                const range: UsageRange =
                    rawRange === "today" ||
                    rawRange === "7d" ||
                    rawRange === "30d" ||
                    rawRange === "all"
                        ? rawRange
                        : "7d";
                const target = `${scope}:${range}`;
                const keepData = `${prev.scope}:${prev.range}` === target;
                if (state.connection.status !== "online") {
                    state.usageStats = {
                        ...(keepData ? prev : emptyUsageStats()),
                        scope,
                        range,
                        status: "idle",
                        error: "",
                    };
                    break;
                }
                const inFlight = Object.values(state.connection.pending).some(
                    (request) =>
                        request.name === "AgentUsageSummaryReq" &&
                        request.target === target,
                );
                state.usageStats = {
                    ...(keepData ? prev : emptyUsageStats()),
                    scope,
                    range,
                    status: "loading",
                    error: "",
                };
                if (!inFlight) {
                    turn.request(
                        "AgentUsageSummaryReq",
                        { scope, range },
                        target,
                    );
                }
                break;
            }
            case "skills.load": {
                const prev = state.customSkills ?? emptyCustomSkills();
                if (state.connection.status !== "online") {
                    state.customSkills = {
                        ...prev,
                        status: "idle",
                        saving: false,
                        error: "",
                    };
                    break;
                }
                const inFlight = Object.values(state.connection.pending).some(
                    (request) => request.name === "AgentCustomSkillsListReq",
                );
                state.customSkills = {
                    ...prev,
                    status: "loading",
                    error: "",
                    notice: "",
                };
                if (!inFlight) {
                    turn.request("AgentCustomSkillsListReq", {});
                }
                break;
            }
            case "skills.save": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const name = String(body.name ?? "").trim();
                const description = String(body.description ?? "").trim();
                const content = String(body.content ?? "");
                const originalName = String(body.original_name ?? "").trim();
                const prev = state.customSkills ?? emptyCustomSkills();
                state.customSkills = {
                    ...prev,
                    saving: true,
                    error: "",
                    notice: "",
                };
                turn.request("AgentCustomSkillSaveReq", {
                    name,
                    description,
                    content,
                    original_name: originalName,
                });
                break;
            }
            case "skills.delete": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const name = String(body.name ?? "").trim();
                if (!name) throw Error("缺少要删除的技能名称");
                const prev = state.customSkills ?? emptyCustomSkills();
                state.customSkills = {
                    ...prev,
                    saving: true,
                    error: "",
                    notice: "",
                };
                turn.request("AgentCustomSkillDeleteReq", { name });
                break;
            }
            case "cli_auth.load": {
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                if (state.connection.status !== "online") {
                    cliAuth.status = "idle";
                    cliAuth.error = "";
                    break;
                }
                const inFlight = Object.values(state.connection.pending).some(
                    (request) => request.name === "AgentCliAuthStatusReq",
                );
                cliAuth.status = "loading";
                cliAuth.error = "";
                if (!inFlight) {
                    turn.request("AgentCliAuthStatusReq", {});
                }
                break;
            }
            case "cli_auth.start": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const kernelType = String(body.kernel_type ?? "").trim();
                const authMode = String(body.auth_mode ?? "").trim();
                if (kernelType !== "agy" && kernelType !== "codex")
                    throw Error("不支持的外部引擎类型");
                if (
                    authMode !== "oauth" &&
                    authMode !== "api_key" &&
                    authMode !== "adc"
                )
                    throw Error("不支持的授权方式");
                const apiKey =
                    typeof body.api_key === "string" ? body.api_key : "";
                const adcJson =
                    typeof body.adc_json === "string" ? body.adc_json : "";
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                delete cliAuth.kernelErrors[kernelType];
                delete cliAuth.kernelNotices[kernelType];
                // 严禁把 API Key / ADC JSON 写入 PendingRequest.text 或状态快照。
                turn.request(
                    "AgentCliAuthStartReq",
                    {
                        kernel_type: kernelType,
                        auth_mode: authMode,
                        ...(apiKey ? { api_key: apiKey } : {}),
                        ...(adcJson ? { adc_json: adcJson } : {}),
                    },
                    kernelType,
                );
                break;
            }
            case "cli_auth.submitCode": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const kernelType = String(body.kernel_type ?? "").trim();
                const flowId = String(body.flow_id ?? "").trim();
                const code =
                    typeof body.code === "string" ? body.code.trim() : "";
                if (kernelType !== "agy" && kernelType !== "codex")
                    throw Error("不支持的外部引擎类型");
                if (!flowId) throw Error("当前没有进行中的登录流程");
                if (!code) throw Error("请粘贴浏览器回调的授权码");
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                delete cliAuth.kernelErrors[kernelType];
                delete cliAuth.kernelNotices[kernelType];
                turn.request(
                    "AgentCliAuthSubmitCodeReq",
                    { kernel_type: kernelType, flow_id: flowId, code },
                    kernelType,
                );
                break;
            }
            case "cli_auth.cancel": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const kernelType = String(body.kernel_type ?? "").trim();
                const flowId = String(body.flow_id ?? "").trim();
                if (kernelType !== "agy" && kernelType !== "codex")
                    throw Error("不支持的外部引擎类型");
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                delete cliAuth.kernelErrors[kernelType];
                turn.request(
                    "AgentCliAuthCancelReq",
                    { kernel_type: kernelType, flow_id: flowId },
                    kernelType,
                );
                break;
            }
            case "cli_auth.refresh": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const kernelType = String(body.kernel_type ?? "").trim();
                if (kernelType !== "agy" && kernelType !== "codex")
                    throw Error("不支持的外部引擎类型");
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                delete cliAuth.kernelErrors[kernelType];
                delete cliAuth.kernelNotices[kernelType];
                turn.request(
                    "AgentCliAuthRefreshReq",
                    { kernel_type: kernelType },
                    kernelType,
                );
                break;
            }
            case "cli_auth.logout": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const kernelType = String(body.kernel_type ?? "").trim();
                if (kernelType !== "agy" && kernelType !== "codex")
                    throw Error("不支持的外部引擎类型");
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                delete cliAuth.kernelErrors[kernelType];
                delete cliAuth.kernelNotices[kernelType];
                turn.request(
                    "AgentCliAuthLogoutReq",
                    { kernel_type: kernelType },
                    kernelType,
                );
                break;
            }
            case "cli_auth.recoverLock": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const kernelType = String(body.kernel_type ?? "codex").trim();
                if (kernelType !== "codex")
                    throw Error("仅 Codex 支持未确认旧沙盒锁定核查");
                const cliAuth = (state.cliAuth ??= emptyCliAuth());
                delete cliAuth.kernelErrors[kernelType];
                delete cliAuth.kernelNotices[kernelType];
                turn.request(
                    "AgentCliAuthRecoverLockReq",
                    { kernel_type: kernelType },
                    kernelType,
                );
                break;
            }
            case "kernel.select": {
                if (state.selectedId || isSending(state, ""))
                    throw Error("已有会话的引擎已锁定，请新建会话切换");
                const rawKernel = String(
                    body.kernel_type ?? body.kernelType ?? "",
                ).trim();
                if (
                    rawKernel !== "native" &&
                    rawKernel !== "agy" &&
                    rawKernel !== "codex"
                )
                    throw Error("不支持的引擎类型");
                const kernelType = normalizeKernelType(rawKernel);
                state.draftKernelType = kernelType;
                if (kernelType !== "native") {
                    const prefs = (state.draftKernelModels ??= {});
                    const info = state.kernels?.find(
                        (item) => item.type === kernelType,
                    );
                    const models = info?.models ?? [];
                    const prev = prefs[kernelType];
                    if (
                        !prev ||
                        (models.length > 0 &&
                            !models.some((m) => m.id === prev.modelId))
                    ) {
                        const defaultId =
                            info?.default_model_id || models[0]?.id || "";
                        const defaultModel = models.find(
                            (m) => m.id === defaultId,
                        );
                        prefs[kernelType] = {
                            modelId: defaultId,
                            reasoningEffort: resolveReasoningEffort(
                                defaultModel,
                                prev?.reasoningEffort,
                            ),
                        };
                    }
                }
                state.error = "";
                break;
            }
            case "storage.limit.set": {
                if (!state.cloudStorage.policy)
                    throw Error("需要 Agent 管理员权限");
                const limit = Number(body.limit_mib);
                const change =
                    body.use_default === true
                        ? { use_default: true }
                        : { limit_mib: limit };
                if (
                    "limit_mib" in change &&
                    (!Number.isInteger(limit) ||
                        limit < 1 ||
                        limit > 0xffff_ffff)
                )
                    throw Error("个人云端存储上限无效");
                state.cloudStorage.adminError = "";
                state.cloudStorage.notice = "";
                turn.onlineRequest("AgentStoragePolicySetReq", change);
                break;
            }
            case "project.select":
            case "project.create": {
                if (
                    state.selectedId ||
                    isSending(state, "") ||
                    creatingProject(state)
                )
                    throw Error("当前会话的项目已固定");
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                if (
                    body.draftVersion !== undefined &&
                    body.draftVersion !== state.draftVersion
                )
                    break;
                const id = String(body.id ?? "");
                if (command.type === "project.create") {
                    const trimmed = id.trim();
                    if (!trimmed) throw Error("请输入项目名称");
                    turn.request("AgentCloudProjectCreateReq", {
                        name: trimmed,
                    });
                } else {
                    if (id && !activeCloudProjects(state).includes(id))
                        throw Error("云端项目不可用");
                    turn.rememberProject(id);
                    state.draftVersion++;
                }
                state.error = "";
                break;
            }
            case "project.restore": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                if (creatingProject(state)) throw Error("请等待项目创建完成");
                const current = state.sessions[state.selectedId];
                if (
                    !current ||
                    current.read_only ||
                    !current.needs_workspace ||
                    !current.cloud_project
                )
                    throw Error("当前会话无需恢复云端项目目录");
                turn.request("AgentCloudProjectCreateReq", {
                    name: current.cloud_project,
                });
                state.error = "";
                break;
            }
            case "connection.reconnect":
                if (!state.configuration.username) throw Error("请先配置连接");
                state.configuration.enabled = true;
                if (state.connection.gatewayOnline) turn.restoreSnapshot();
                else state.connection.status = "retrying";
                break;
            case "connection.disconnect":
                state.configuration.enabled = false;
                turn.offline("", false);
                break;
            case "session.new": {
                if (body.id !== undefined) {
                    if (
                        !state.selectedId &&
                        (isSending(state, "") || creatingProject(state))
                    )
                        throw Error("请等待当前请求完成");
                    const id = String(body.id ?? "");
                    if (id && !activeCloudProjects(state).includes(id))
                        throw Error("云端项目不可用");
                    state.draftVersion++;
                    turn.rememberProject(id);
                    state.error = "";
                } else {
                    const current = state.sessions[state.selectedId];
                    if (current) {
                        state.draftVersion++;
                        if (
                            current.cloud_project &&
                            activeCloudProjects(state).includes(
                                current.cloud_project,
                            )
                        )
                            turn.rememberProject(current.cloud_project);
                    }
                }
                turn.select("");
                break;
            }
            case "session.select":
                if (typeof body.id !== "string" || !state.sessions[body.id])
                    throw Error("会话不存在");
                turn.select(body.id);
                break;
            case "history.load": {
                if (
                    body.target !== state.selectedId ||
                    state.connection.status !== "online"
                )
                    break;
                const session = state.sessions[state.selectedId]?.session;
                if (!session) break;
                if (!session.messages.length || session.message_start) {
                    state.error = "";
                    turn.history(
                        session.messages.length ? session.message_start : 0,
                    );
                }
                break;
            }
            case "draft.set": {
                const limit = resolveMaxMessageBytes(state);
                if (
                    typeof body.text !== "string" ||
                    utf8ByteLength(body.text) > limit
                )
                    throw Error(`输入不能超过 ${limit} 字节`);
                if (body.target !== "" && !state.sessions[String(body.target)])
                    throw Error("草稿会话不存在");
                state.drafts[String(body.target)] = body.text;
                break;
            }
            case "model.select": {
                const session = state.selectedId
                    ? state.sessions[state.selectedId]
                    : undefined;
                const kernelType = activeKernelType(state, session);
                const models = activeKernelModels(state, session);
                const currentModelId = activeModelId(state, session);
                const modelId =
                    typeof body.id === "string" && body.id
                        ? body.id
                        : currentModelId;
                const model = models.find((item) => item.id === modelId);
                if (!model) throw Error("模型不存在");
                const rawEffort =
                    typeof body.reasoningEffort === "string"
                        ? body.reasoningEffort
                        : "";
                if (rawEffort && !isReasoningEffort(rawEffort))
                    throw Error("无效的思考深度");
                const requestedEffort =
                    rawEffort && isReasoningEffort(rawEffort) ? rawEffort : "";
                const currentModel = models.find(
                    (item) => item.id === currentModelId,
                );
                const currentEffort = resolveReasoningEffort(
                    currentModel,
                    activeReasoningEffort(state, session),
                );
                if (
                    modelId === currentModelId &&
                    requestedEffort &&
                    !modelReasoningEfforts(model).includes(requestedEffort)
                )
                    throw Error("当前模型不支持该思考深度");
                const targetEffort = resolveReasoningEffort(
                    model,
                    requestedEffort || currentEffort,
                );
                const currentFastMode = activeFastMode(
                    state,
                    session,
                    currentModel,
                );
                const requestedFastMode =
                    typeof body.fastMode === "boolean"
                        ? body.fastMode
                        : currentFastMode;
                if (requestedFastMode && !model.fast_mode_supported) {
                    if (typeof body.fastMode === "boolean")
                        throw Error("当前模型不支持快速模式");
                }
                const targetFastMode = Boolean(
                    model.fast_mode_supported && requestedFastMode,
                );
                state.error = "";
                if (state.connection.status !== "online")
                    throw Error("请先连接服务器");
                if (!state.selectedId) {
                    if (kernelType !== "native") {
                        const prefs = (state.draftKernelModels ??= {});
                        prefs[kernelType] = {
                            modelId,
                            reasoningEffort: targetEffort,
                            fastMode: targetFastMode,
                        };
                        break;
                    }
                    const changing = Object.values(
                        state.connection.pending,
                    ).find(
                        (request) => request.name === "AgentPreferenceSetReq",
                    );
                    if (
                        changing &&
                        changing.text === modelId &&
                        (changing.reasoningEffort ?? "") === targetEffort
                    )
                        break;
                    if (changing) throw Error("模型切换正在进行");
                    if (
                        state.defaultModelId === modelId &&
                        resolveReasoningEffort(
                            model,
                            state.defaultReasoningEffort,
                        ) === targetEffort
                    )
                        break;
                    turn.request(
                        "AgentPreferenceSetReq",
                        {
                            model_id: modelId,
                            reasoning_effort: targetEffort,
                        },
                        "",
                        modelId,
                        undefined,
                        undefined,
                        undefined,
                        undefined,
                        targetEffort,
                    );
                } else {
                    const changing = Object.values(
                        state.connection.pending,
                    ).find(
                        (request) =>
                            request.name === "AgentSessionModelSetReq" &&
                            request.target === state.selectedId,
                    );
                    if (
                        changing &&
                        changing.text === modelId &&
                        (changing.reasoningEffort ?? "") === targetEffort &&
                        Boolean(changing.fastMode) === targetFastMode
                    )
                        break;
                    if (changing) throw Error("模型切换正在进行");
                    if (
                        session?.model_id === modelId &&
                        resolveReasoningEffort(
                            model,
                            session.reasoning_effort,
                        ) === targetEffort &&
                        Boolean(session.fast_mode) === targetFastMode
                    )
                        break;
                    turn.request(
                        "AgentSessionModelSetReq",
                        {
                            session_id: state.selectedId,
                            model_id: modelId,
                            reasoning_effort: targetEffort,
                            ...(targetFastMode ? { fast_mode: true } : {}),
                        },
                        state.selectedId,
                        modelId,
                        undefined,
                        undefined,
                        undefined,
                        undefined,
                        targetEffort,
                        targetFastMode,
                    );
                }
                break;
            }
            case "chat.send":
            case "chat.retry": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                if (isSending(state, state.selectedId))
                    throw Error("消息正在发送");
                const session = state.sessions[state.selectedId];
                if (session?.read_only)
                    throw Error("此会话仅可阅读，请另开会话");
                if (command.type === "chat.retry" && session?.needs_workspace)
                    throw Error("原项目目录不可用，请先重建项目目录");
                if (
                    Object.values(state.connection.pending).some(
                        (item) => item.name === "AgentPreferenceSetReq",
                    )
                )
                    throw Error("请等待设置保存完成");
                const retry = command.type === "chat.retry";
                const running = Boolean(session?.session.run_id);
                const rawAttachments = Array.isArray(body.attachments)
                    ? (body.attachments as unknown[]).filter(
                          (item): item is ChatAttachment =>
                              Boolean(
                                  item &&
                                  typeof item === "object" &&
                                  !Array.isArray(item) &&
                                  typeof (item as { path?: unknown }).path ===
                                      "string",
                              ),
                      )
                    : [];
                const rawPaths = Array.isArray(body.attachment_paths)
                    ? (body.attachment_paths as unknown[]).filter(
                          (item): item is string =>
                              typeof item === "string" && item.length > 0,
                      )
                    : rawAttachments
                          .map((item) => item.path)
                          .filter((path) => path.length > 0);
                const sendAttachmentPaths = retry ? [] : rawPaths;
                if (running) {
                    if (retry) throw Error("请等待当前任务结束");
                    if (sendAttachmentPaths.length > 0)
                        throw Error(
                            "运行中插话暂不支持携带图片或文件，请发送纯文本或等待当前任务完成后再发",
                        );
                    if (session?.needs_workspace)
                        throw Error("原项目目录不可用，请先重建项目目录");
                    if (isCancellingRun(state, state.selectedId))
                        throw Error("正在停止当前任务，请稍候");
                    if (pendingQuestion(session))
                        throw Error("请先回答上方问题，或停止当前任务");
                    if (pendingSteers(session).length >= MAX_PENDING_STEERS)
                        throw Error("排队插话已达上限，请等待当前步骤完成");
                }
                if (sendAttachmentPaths.length > MAX_CHAT_ATTACHMENTS)
                    throw Error(
                        `单条消息最多附带 ${MAX_CHAT_ATTACHMENTS} 个附件`,
                    );
                const selectedProject = draftProject(state);
                if (
                    command.type === "chat.send" &&
                    body.target !== state.selectedId
                )
                    throw Error("会话已切换，请在当前会话中重新发送");
                const text =
                    command.type === "chat.send" &&
                    typeof body.text === "string"
                        ? body.text
                        : (state.drafts[state.selectedId] ?? "");
                const limit = resolveMaxMessageBytes(state);
                if (utf8ByteLength(text) > limit)
                    throw Error(`输入不能超过 ${limit} 字节`);
                const kernelType = activeKernelType(state, session);
                const kernelInfo = activeKernelInfo(state, session);
                const kernelModels = activeKernelModels(state, session);
                const modelId = activeModelId(state, session);
                const selectedModel = kernelModels.find(
                    (model) => model.id === modelId,
                );
                if (!running) {
                    if (kernelType === "native") {
                        if (!kernelModels.length)
                            throw Error("Agent 管理员尚未配置模型服务");
                        if (!selectedModel)
                            throw Error("原模型不可用，请重新选择");
                    } else {
                        if (kernelInfo?.status === "locked_unconfirmed") {
                            throw Error(
                                kernelInfo.message ||
                                    "Codex 存在未确认的旧沙盒，请先在「Agent 设置 → 外部引擎」核查并销毁",
                            );
                        }
                        if (!kernelInfo?.authorized) {
                            throw Error(
                                "请先在「Agent 设置 → 外部引擎」完成该引擎授权",
                            );
                        }
                        if (kernelModels.length > 0 && !selectedModel) {
                            throw Error("原模型不可用，请重新选择");
                        }
                    }
                }
                const last = session?.session.messages.at(-1);
                const previousUser = session?.session.messages.at(-2);
                if (
                    retry &&
                    (!last ||
                        last.role !== 2 ||
                        last.status !== 4 ||
                        !last.error?.retryable)
                )
                    throw Error("仅支持重试最新的可重试失败轮次");
                if (
                    retry &&
                    (body.target !== state.selectedId ||
                        body.runId !== last!.run_id)
                )
                    throw Error("失败轮次已变化，请重新选择重试");
                const retryText =
                    retry && previousUser?.role === 1
                        ? previousUser.content
                        : "";
                const retryAttachments =
                    retry && previousUser?.role === 1
                        ? (previousUser.attachments ?? [])
                        : [];
                const retryAttachmentPaths = retryAttachments
                    .map((item) => item.path)
                    .filter((path) => path.length > 0);
                if (
                    retry &&
                    !retryText.trim() &&
                    retryAttachmentPaths.length === 0
                ) {
                    const loadingEarlier =
                        session &&
                        session.session.messages.length === 1 &&
                        (session.session.message_start ?? 0) > 0 &&
                        Object.values(state.connection.pending).some(
                            (item) =>
                                item.name === "AgentSessionHistoryReq" &&
                                item.target === state.selectedId,
                        );
                    throw Error(
                        loadingEarlier
                            ? "正在加载原提问，请稍后重试"
                            : "无法找到原提问内容，请重新输入",
                    );
                }
                const effectiveAttachments = retry
                    ? retryAttachments
                    : rawAttachments;
                const effectiveAttachmentPaths = retry
                    ? retryAttachmentPaths
                    : sendAttachmentPaths;
                if (
                    !running &&
                    effectiveAttachments.some(
                        (item) => item.kind === "image",
                    ) &&
                    (kernelType === "native"
                        ? !selectedModel?.image_input
                        : !activeKernelCapabilities(state, session)
                              .supports_image_input ||
                          (selectedModel !== undefined &&
                              selectedModel.image_input === false))
                )
                    throw Error(
                        "当前所选模型不支持图片输入，请切换支持识图的模型或移除图片附件",
                    );
                if (!session && (!selectedProject || creatingProject(state)))
                    throw Error("请先选择项目");
                if (
                    !retry &&
                    !text.trim() &&
                    effectiveAttachmentPaths.length === 0
                )
                    throw Error("请输入消息");
                const preserveDraft = Boolean(body.preserve_draft);
                if (!retry && !preserveDraft)
                    state.drafts[state.selectedId] = text;
                state.error = "";
                const initialReasoningEffort = !session
                    ? resolveReasoningEffort(
                          selectedModel,
                          activeReasoningEffort(state, undefined),
                      )
                    : "";
                const initialFastMode =
                    !session && activeFastMode(state, undefined, selectedModel);
                turn.request(
                    "AgentChatReq",
                    {
                        session_id: state.selectedId,
                        text: retry ? retryText : text,
                        model_id: modelId,
                        ...(initialReasoningEffort
                            ? { reasoning_effort: initialReasoningEffort }
                            : {}),
                        ...(initialFastMode ? { fast_mode: true } : {}),
                        ...(effectiveAttachmentPaths.length > 0
                            ? { attachment_paths: effectiveAttachmentPaths }
                            : {}),
                        ...(!session
                            ? {
                                  cloud_project: selectedProject,
                                  project_id: state.projects.find(
                                      (item) =>
                                          !item.removed &&
                                          item.cloud_project ===
                                              selectedProject,
                                  )?.id,
                                  ...(kernelType !== "native"
                                      ? { kernel_type: kernelType }
                                      : {}),
                              }
                            : {}),
                    },
                    state.selectedId,
                    retry || preserveDraft ? "" : text,
                );
                break;
            }
            case "question.answer": {
                if (state.connection.status !== "online" || state.syncing)
                    throw Error("请等待连接和会话恢复");
                const target = String(body.target ?? "");
                const runId = String(body.runId ?? "");
                const callId = String(body.callId ?? "");
                if (!target || target !== state.selectedId)
                    throw Error("会话已切换，请在当前会话中回答");
                const session = state.sessions[target];
                if (!session || session.read_only)
                    throw Error("当前会话无法提交回答");
                const currentQuestion = pendingQuestion(session);
                if (
                    !currentQuestion ||
                    !session.session.run_id ||
                    session.session.run_id !== runId ||
                    currentQuestion.run_id !== runId ||
                    currentQuestion.call_id !== callId
                )
                    throw Error("当前提问状态已变化，请确认后重试");
                if (isCancellingRun(state, target))
                    throw Error("正在停止当前任务，无法提交回答");
                if (isAnsweringQuestion(state, target))
                    throw Error("回答正在提交，请稍候");
                if (!Array.isArray(body.answers) || body.answers.length === 0)
                    throw Error("请完整回答所有问题");
                const answers: QuestionAnswer[] = body.answers.map((item) => {
                    if (
                        !item ||
                        typeof item !== "object" ||
                        Array.isArray(item)
                    )
                        throw Error("回答格式无效");
                    const record = item as Record<string, unknown>;
                    const questionId = String(record.question_id ?? "").trim();
                    if (!questionId) throw Error("回答缺少问题标识");
                    const selected = Array.isArray(record.selected)
                        ? record.selected.map((value) => String(value))
                        : [];
                    const otherText =
                        typeof record.other_text === "string"
                            ? record.other_text.trim()
                            : "";
                    if (
                        utf8ByteLength(otherText) >
                        MAX_QUESTION_OTHER_TEXT_BYTES
                    )
                        throw Error("补充说明过长");
                    return {
                        question_id: questionId,
                        selected,
                        other_text: otherText,
                    };
                });
                state.error = "";
                turn.request(
                    "AgentQuestionAnswerReq",
                    {
                        session_id: target,
                        run_id: runId,
                        call_id: callId,
                        answers,
                    },
                    target,
                );
                break;
            }
            case "chat.cancel": {
                if (state.connection.status !== "online")
                    throw Error("请先连接服务器");
                const target = String(body.target ?? "");
                const session = state.sessions[target];
                // The displayed run may finish or be replaced before this click is processed.
                // A late cancellation must never target a newer run.
                if (
                    !session?.session.run_id ||
                    session.session.run_id !== body.runId
                )
                    break;
                if (
                    session.session.cancelling ||
                    Object.values(state.connection.pending).some(
                        (request) =>
                            request.name === "AgentMessageCancelReq" &&
                            request.target === target,
                    )
                )
                    break;
                state.error = "";
                turn.request(
                    "AgentMessageCancelReq",
                    {
                        session_id: target,
                        run_id: body.runId,
                    },
                    target,
                );
                break;
            }
            case "task.cancel": {
                if (state.connection.status !== "online")
                    throw Error("请先连接服务器");
                const sessionId = String(
                    body.session_id ?? body.target ?? "",
                ).trim();
                const taskId = String(body.task_id ?? body.taskId ?? "").trim();
                if (!/^[a-z0-9][a-z0-9_-]{0,63}$/.test(taskId))
                    throw Error("无效的任务标识");
                const session = state.sessions[sessionId];
                const activeRunId = session?.session.run_id ?? "";
                const runId = String(
                    body.run_id ?? body.runId ?? activeRunId,
                ).trim();
                if (!activeRunId || (runId && activeRunId !== runId)) break;
                const runningTask = activeTasks(session).find(
                    (item) => item.id === taskId,
                );
                if (!runningTask) break;
                const turnCount = runningTask.turn_count || 1;
                if (
                    session?.session.cancelling ||
                    isCancellingTask(state, sessionId, taskId)
                )
                    break;
                state.error = "";
                const effectId = turn.request(
                    "AgentTaskCancelReq",
                    {
                        session_id: sessionId,
                        run_id: activeRunId,
                        task_id: taskId,
                    },
                    sessionId,
                    taskId,
                );
                if (effectId && state.connection.pending[effectId]) {
                    state.connection.pending[effectId].runId = activeRunId;
                    state.connection.pending[effectId].turnCount = turnCount;
                }
                break;
            }
            case "error.dismiss":
                state.error = "";
                state.notice = "";
                break;
            default:
                throw Error("未知 Agent 命令");
        }
    } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        if (command.type === "$gateway" || command.type === "$effect")
            turn.offline(message, false);
        else {
            state.error = message;
            if (command.type === "workspace.rollback") {
                const nextSeq = (state.lastRollbackError?.seq ?? 0) + 1;
                state.lastRollbackError = {
                    seq: nextSeq,
                    sessionId: String(body.session_id ?? "").trim(),
                    checkpointId: String(body.checkpoint_id ?? "").trim(),
                    message,
                    backupCheckpointId: "",
                    partialOrUnconfirmed: false,
                };
            }
        }
    }
    return turn.finish();
}
