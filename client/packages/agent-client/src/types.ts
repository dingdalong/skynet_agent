export type ReasoningEffort =
    "low" | "medium" | "high" | "xhigh" | "max" | "ultra" | "persistent";
export type KernelType = "native" | "agy" | "codex";
export type ExternalKernelType = "agy" | "codex";
export type AgentScope = "chat" | "workbench";
export type WorkflowRole =
    "planner" | "drafter" | "reviewer" | "final_reviewer" | "developer";
export type WorkflowProjectStatus = "proposal" | "active" | "archived";
export type WorkflowFlowMode = "standard" | "fast_track";
export type WorkflowWorkspaceAction = "keep" | "rollback";
export type WorkflowProposalKind =
    | "update_proposal"
    | "add_milestone"
    | "add_task"
    | "split_task"
    | "update_task";
export type WorkflowRecoverAction =
    | "redraft"
    | "rereview"
    | "approve_plan"
    | "continue_implement"
    | "rollback_and_redo"
    | "resume_stage";

export interface WorkflowRoleBinding {
    role: WorkflowRole | string;
    kernel_type: KernelType | string;
    model_id: string;
    reasoning_effort?: string;
    fast_mode?: boolean;
}

export interface WorkflowActiveExec {
    exec_id: string;
    state: "starting" | "running" | "unconfirmed" | string;
    template_name: string;
    lease_key: string;
    pod_name: string;
    pod_uid: string;
    started_at: number;
}

export interface WorkflowStageSession {
    stage: string;
    session_id: string;
}

export interface WorkflowChangeNote {
    note: string;
    created_at: number;
    source: string;
}

export interface WorkflowSubTaskInput {
    title: string;
    description?: string;
    acceptance_criteria?: string;
    flow_mode?: WorkflowFlowMode | string;
    milestone_id?: string;
    order?: number;
}

export interface WorkflowProject {
    id: string;
    status: WorkflowProjectStatus | string;
    name: string;
    proposal_doc: string;
    cloud_project_id: string;
    role_bindings: WorkflowRoleBinding[];
    confirm_before_implement: boolean;
    planner_session_id: string;
    revision: number;
    updated_at: number;
}

export interface WorkflowMilestone {
    id: string;
    project_id: string;
    title: string;
    goal: string;
    order: number;
    status: "draft" | "active" | "completed" | "dropped" | string;
    source_proposal_id: string;
    revision: number;
    updated_at: number;
}

export interface WorkflowTask {
    id: string;
    project_id: string;
    milestone_id: string;
    title: string;
    description: string;
    acceptance_criteria: string;
    flow_mode: WorkflowFlowMode | string;
    order: number;
    stage: string;
    round: number;
    status: string;
    blocked_reason: string;
    plan_content: string;
    plan_version: number;
    review_summary: string;
    base_checkpoint_id: string;
    current_run_id: string;
    implement_dispatched: boolean;
    active_exec?: WorkflowActiveExec | null;
    step_auto_resume_count: number;
    change_notes: WorkflowChangeNote[];
    parent_task_id: string;
    split_into_task_ids: string[];
    stage_sessions: WorkflowStageSession[];
    cooldown_until: number;
    source_proposal_id: string;
    revision: number;
    updated_at: number;
}

export interface WorkflowProposal {
    id: string;
    project_id: string;
    source_session_id: string;
    source_task_id: string;
    target_task_revision: number;
    kind: WorkflowProposalKind | string;
    rationale: string;
    payload_json: string;
    status: "pending" | "approved" | "rejected" | string;
    revision: number;
    created_at: number;
    updated_at: number;
}

export interface WorkflowRun {
    id: string;
    project_id: string;
    task_id: string;
    stage: string;
    round: number;
    plan_version: number;
    role: string;
    kernel_type: string;
    model_id: string;
    session_id: string;
    agent_run_id: string;
    status: string;
    verdict: string;
    summary: string;
    blocking_issues: string[];
    result_committed: boolean;
    checkpoint_id: string;
    revision: number;
    started_at: number;
    finished_at: number;
}

export interface WorkflowState {
    status: "idle" | "loading" | "ready" | "error";
    projects: WorkflowProject[];
    selectedProjectId: string;
    loadingProjectId: string;
    loadedProjects: Record<string, boolean>;
    milestonesByProject: Record<string, WorkflowMilestone[]>;
    tasksByProject: Record<string, WorkflowTask[]>;
    proposalsByProject: Record<string, WorkflowProposal[]>;
    runsByTask: Record<string, WorkflowRun[]>;
    needsReload?: boolean;
    error: string;
    notice: string;
    lastPlannerOpen?: {
        seq: number;
        projectId: string;
        sessionId: string;
    } | null;
    lastTaskAction?: {
        seq: number;
        action: string;
        taskId: string;
        projectId: string;
        ok: boolean;
        message: string;
    } | null;
}

export interface KernelCapabilities {
    supports_steer: boolean;
    supports_fork: boolean;
    supports_rewind: boolean;
    supports_ask_user: boolean;
    supports_structured_output: boolean;
    supports_image_input: boolean;
    supports_model_switch: boolean;
}

export interface KernelInfo {
    type: KernelType | string;
    display_name: string;
    authorized: boolean;
    auth_mode: string;
    account_label: string;
    status: string;
    message: string;
    capabilities?: KernelCapabilities;
    models?: ModelOption[];
    default_model_id: string;
    busy: boolean;
    quota_summary: string;
}

export interface CliAuthActiveExec {
    exec_id: string;
    state: "starting" | "running" | "unconfirmed" | string;
    template_name: string;
    lease_key: string;
    pod_name: string;
    pod_uid: string;
    started_at: number;
}

export interface CliAuthModelInfo {
    id: string;
    name: string;
    reasoning_efforts?: ReasoningEffort[];
    image_input?: boolean;
    context_window?: number;
    fast_mode_supported?: boolean;
}

export interface CliAuthKernelStatus {
    kernel_type: ExternalKernelType | string;
    authorized: boolean;
    auth_mode: string;
    account_label: string;
    status:
        | "unauthorized"
        | "authorized"
        | "expired"
        | "pending_login"
        | "locked_unconfirmed"
        | string;
    message: string;
    updated_at: number;
    models?: CliAuthModelInfo[];
    default_model_id: string;
    busy: boolean;
    active_exec?: CliAuthActiveExec | null;
    quota_summary: string;
}

export interface CliAuthFlowState {
    kernel_type: ExternalKernelType | string;
    flow_id: string;
    flow_state: "" | "pending" | "completed" | "failed" | "cancelled" | string;
    verification_url: string;
    user_code: string;
    needs_callback_code: boolean;
    message: string;
}

export interface CliAuthState {
    status: "idle" | "loading" | "ready" | "error";
    kernels: Record<string, CliAuthKernelStatus>;
    flows: Record<string, CliAuthFlowState>;
    error: string;
    notice: string;
    kernelErrors: Record<string, string>;
    kernelNotices: Record<string, string>;
}

export interface DraftKernelModelPreference {
    modelId: string;
    reasoningEffort: string;
    fastMode?: boolean;
}

export interface ErrorInfo {
    message: string;
    retryable: boolean;
}
export interface ReasoningBlock {
    position: number;
    id: string;
    run_id: string;
    model_id: string;
    text: string;
    status: string;
}
export interface PatchFileDiff {
    path: string;
    operation: "add" | "delete" | "update";
    move_to?: string;
    unified_diff: string;
}
export interface ToolCall {
    position: number;
    id: string;
    name: string;
    arguments: string;
    status: string;
    permission_reason: string;
    permission_allowed?: boolean;
    output: string;
    exit_code?: number;
    truncated: boolean;
    changed_files: string[];
    image_paths?: string[];
    patch_diffs?: PatchFileDiff[];
    patch_diff_omitted?: boolean;
    error: string;
    process_id: string;
    run_id: string;
    working_directory: string;
}
export interface ReplyBlock {
    position: number;
    text: string;
}
export interface CompactionBlock {
    position: number;
    status: string;
    before_tokens: number;
    after_tokens: number;
}
export interface QuestionOption {
    label: string;
    description: string;
}
export interface UserQuestion {
    id: string;
    question: string;
    multi_select: boolean;
    options: QuestionOption[];
}
export interface PendingQuestion {
    run_id: string;
    call_id: string;
    questions: UserQuestion[];
}
export interface QuestionAnswer {
    question_id: string;
    selected: string[];
    other_text: string;
}
export interface SteerMessage {
    id: string;
    text: string;
    created_at: number;
    position: number;
}
export interface PlanStep {
    title: string;
    status: "pending" | "in_progress" | "done" | "skipped" | string;
}
export interface CustomSkill {
    name: string;
    description: string;
    content: string;
    updated_at: number;
}
export interface BuiltinSkillSummary {
    name: string;
    description: string;
}
export interface CustomSkillsState {
    status: "idle" | "loading" | "ready" | "error";
    saving: boolean;
    skills: CustomSkill[];
    builtin_skills: BuiltinSkillSummary[];
    error: string;
    notice: string;
}
export interface ChatAttachment {
    name: string;
    mime_type: string;
    size_bytes: number;
    kind: string;
    path: string;
}
export interface TokenUsage {
    input_tokens: number;
    cached_tokens: number;
    output_tokens: number;
    requests: number;
}
export interface UsageDimensionEntry {
    key: string;
    label: string;
    usage: TokenUsage;
}
export interface UsageUserEntry {
    user_id: string;
    username: string;
    usage: TokenUsage;
}
export type UsageScope = "me" | "all";
export type UsageRange = "today" | "7d" | "30d" | "all";
export interface UsageStatsState {
    scope: UsageScope;
    range: UsageRange;
    status: "idle" | "loading" | "ready" | "error";
    total: TokenUsage | null;
    by_model: UsageDimensionEntry[];
    by_purpose: UsageDimensionEntry[];
    by_user: UsageUserEntry[];
    error: string;
}
export interface WebCitation {
    url: string;
    title: string;
}
export interface AgentTask {
    id: string;
    kind: "subagent" | "command" | string;
    title: string;
    status:
        | "running"
        | "completed"
        | "failed"
        | "cancelled"
        | "interrupted"
        | string;
    turn_count: number;
    output_path: string;
    summary: string;
    exit_code?: number;
    error?: string;
    resumable: boolean;
    created_at: number;
    finished_at?: number;
    position: number;
    run_id: string;
}
export interface ChatMessage {
    id: string;
    role: number;
    content: string;
    created_at: number;
    status: number;
    run_id: string;
    error: ErrorInfo | null;
    ret: number;
    tool_calls: ToolCall[];
    reasoning: ReasoningBlock[];
    replies: ReplyBlock[];
    compactions?: CompactionBlock[];
    steers?: SteerMessage[];
    attachments?: ChatAttachment[];
    usage?: TokenUsage | null;
    citations?: WebCitation[];
    checkpoint_id?: string;
    tasks?: AgentTask[];
}
export interface ForkSource {
    session_id: string;
    title: string;
    message_id: string;
}
export interface ChatSession {
    cloud_project?: string;
    recovery_notice?: string;
    read_only?: boolean;
    needs_workspace?: boolean;
    session: {
        id: string;
        title: string;
        updated_at: number;
        revision: number;
        message_start?: number;
        messages: ChatMessage[];
        run_id: string;
        cancelling: boolean;
        pending_question?: PendingQuestion | null;
        pending_steers?: SteerMessage[];
        plan?: PlanStep[];
        status_notice?: string;
        pinned?: boolean;
        title_locked?: boolean;
        forked_from?: ForkSource | null;
        active_tasks?: AgentTask[];
        waiting_summary?: string;
        scope?: AgentScope | string;
        workflow_role?: string;
        workflow_project_id?: string;
        workflow_task_id?: string;
    };
    model_id: string;
    permission_model_id: string;
    subagent_model_id?: string;
    reasoning_effort?: string;
    context_tokens?: number;
    context_compaction_tokens?: number;
    context_window?: number;
    project_id?: string;
    kernel_type?: KernelType | string;
    kernel_capabilities?: KernelCapabilities;
    fast_mode?: boolean;
}
export interface ModelOption {
    id: string;
    name: string;
    image_input?: boolean;
    web_search?: boolean;
    context_window?: number;
    reasoning_efforts?: ReasoningEffort[];
    provider_id?: string;
    provider_name?: string;
    model_id?: string;
    fast_mode_supported?: boolean;
}
export interface ApiModeOption {
    id: string;
    label: string;
    default_reasoning_efforts?: ReasoningEffort[];
    url_hint?: string;
}
export interface ProviderModel {
    id: string;
    name: string;
    image_input?: boolean;
    web_search?: boolean;
    context_window?: number;
}
export interface ModelProviderEntry {
    id: string;
    name: string;
    api_mode: string;
    base_url: string;
    api_key_configured: boolean;
    reasoning_efforts?: ReasoningEffort[];
    models: ProviderModel[];
}
export interface RemoteModelInfo {
    id: string;
    name: string;
    context_window?: number;
    image_input?: boolean;
    web_search?: boolean;
}
export interface RemoteModelsState {
    status: "idle" | "loading" | "ready" | "error";
    models: RemoteModelInfo[];
    error: string;
}
export interface AgentModelProvider {
    revision: string;
    providers: ModelProviderEntry[];
    default_model_id: string;
    permission_model_id: string;
    subagent_model_id?: string;
    max_concurrent_requests?: number;
    monitor_model_id?: string;
    monitor_reasoning_effort?: string;
    supported_api_modes?: ApiModeOption[];
}
export interface AgentProject {
    id: string;
    display_name?: string;
    pinned?: boolean;
    removed?: boolean;
    cloud_project?: string;
    scope?: AgentScope | string;
}
export interface AgentSnapshot {
    projects?: AgentProject[];
    user_id: string;
    username: string;
    chat_sessions: ChatSession[];
    models: ModelOption[];
    default_model_id: string;
    permission_model_id: string;
    subagent_model_id?: string;
    next_cursor?: string;
    max_message_length?: number;
    default_reasoning_effort?: string;
    default_context_window?: number;
    kernels?: KernelInfo[];
}
export interface SnapshotBuffer {
    chain: number;
    user_id: string;
    username: string;
    projects: AgentProject[];
    chat_sessions: ChatSession[];
    models: ModelOption[];
    default_model_id: string;
    permission_model_id: string;
    subagent_model_id?: string;
    max_message_length?: number;
    default_reasoning_effort?: string;
    default_context_window?: number;
    kernels?: KernelInfo[];
    login: boolean;
}
export interface PendingRequest {
    name: string;
    target: string;
    draftVersion: number;
    text: string;
    reasoningEffort?: string;
    fastMode?: boolean;
    before?: number;
    cursor?: string;
    page?: number;
    chain?: number;
    runId?: string;
    turnCount?: number;
    searchSeq?: number;
    scope?: AgentScope;
    projectId?: string;
    rollbackAction?: boolean;
    rollbackResync?: boolean;
    rollbackResyncAttempt?: number;
}
export interface CancellingTaskEntry {
    taskId: string;
    runId: string;
    turnCount: number;
}
export interface SessionTailSignature {
    end: number;
    lastId: string;
}
export interface CloudStorageUsage {
    used_bytes: number;
    limit_mib: number;
    projects: { project_id: string; name: string; used_bytes: number }[];
}
export interface CloudStorageLimit {
    limit_mib: number;
    default_limit_mib: number;
    overridden: boolean;
}
export interface SessionSearchHit {
    session_id: string;
    title: string;
    cloud_project: string;
    snippet: string;
    matched_at: number;
    project_id?: string;
}
export interface SessionSearchState {
    query: string;
    scope?: AgentScope;
    status: "idle" | "loading" | "ready" | "error";
    hits: SessionSearchHit[];
    error: string;
}
export interface CloudStorage {
    usage: CloudStorageUsage | null;
    policy: CloudStorageLimit | null;
    usageError: string;
    adminError: string;
    notice: string;
}
export interface AgentState {
    version: 1;
    sequence: number;
    configuration: {
        url: string;
        username: string;
        userId: string;
        enabled: boolean;
    };
    connection: {
        status:
            | "offline"
            | "unavailable"
            | "connecting"
            | "restoring"
            | "online"
            | "retrying"
            | "error";
        epoch: number;
        gatewayOnline: boolean;
        pending: Record<string, PendingRequest>;
    };
    sessions: Record<string, ChatSession>;
    models: ModelOption[];
    kernels?: KernelInfo[];
    draftKernelType?: KernelType;
    draftKernelModels?: Record<string, DraftKernelModelPreference>;
    defaultModelId: string;
    subagentModelId?: string;
    defaultReasoningEffort: string;
    defaultContextWindow: number;
    maxMessageLength: number;
    selectedId: string;
    drafts: Record<string, string>;
    draftVersion: number;
    chatAcceptedSeq?: number;
    cancellingTasks?: Record<string, CancellingTaskEntry[]>;
    lastRollback?: {
        seq: number;
        sessionId: string;
        checkpointId: string;
        backupCheckpointId: string;
        restoredCount: number;
        deletedCount: number;
    } | null;
    lastRollbackError?: {
        seq: number;
        sessionId: string;
        checkpointId: string;
        message: string;
        backupCheckpointId: string;
        partialOrUnconfirmed: boolean;
    };
    filesRefreshSeq?: number;
    pendingRollbackFilesRefresh?: boolean;
    searchRequestSeq?: number;
    activeSearchSeq?: number;
    searchInvalidationSeq?: number;
    sessionTailSignatures?: Record<string, SessionTailSignature>;
    buffered: import("./protocol").Packet[];
    snapshotBuffer?: SnapshotBuffer | null;
    syncing: boolean;
    error: string;
    notice: string;
    projects: AgentProject[];
    projectPreferences: Record<string, string>;
    sessionSearch?: SessionSearchState;
    usageStats?: UsageStatsState;
    customSkills?: CustomSkillsState;
    cliAuth?: CliAuthState;
    workflow?: WorkflowState;
    cloudStorage: CloudStorage;
    modelProvider: {
        settings: AgentModelProvider | null;
        error: string;
        notice: string;
        remoteModels?: Record<string, RemoteModelsState>;
    };
}
