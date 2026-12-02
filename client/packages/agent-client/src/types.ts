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
    permission_mode: string;
    permission_allowed?: boolean;
    output: string;
    exit_code?: number;
    truncated: boolean;
    changed_files: string[];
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
    };
    model_id: string;
    permission_model_id: string;
    execution_target: {
        device_id: string;
        workspace_id: string;
        directory: string;
        platform: string;
    } | null;
}
export interface ModelOption {
    id: string;
    name: string;
}
export interface AgentModelProvider {
    revision: string;
    base_url: string;
    api_key_configured: boolean;
    models: ModelOption[];
    default_model_id: string;
    permission_model_id: string;
}
export interface AgentProject {
    id: string;
    display_name?: string;
    pinned?: boolean;
    removed?: boolean;
    cloud_project?: string;
    target?: ExecutionTarget | null;
}
export interface AgentSnapshot {
    projects?: AgentProject[];
    cloud_projects?: string[];
    user_id: string;
    username: string;
    chat_sessions: ChatSession[];
    models: ModelOption[];
    default_model_id: string;
    permission_model_id: string;
    desktops?: DesktopDevice[];
}
export interface ExecutionTarget {
    unavailable?: boolean;
    device_id: string;
    workspace_id: string;
    directory: string;
    platform: string;
}
export interface DesktopDevice {
    id: string;
    name: string;
    online: boolean;
    remote_enabled: boolean;
}
export interface LocalContext {
    canExecute?: boolean;
    deviceId: string;
    name: string;
    authorizationId: string;
    remoteEnabled: boolean;
    workspaces: ExecutionTarget[];
}
export interface PendingRequest {
    name: string;
    target: string;
    draftVersion: number;
    text: string;
    before?: number;
    age: number;
}
export interface ProjectPreference {
    location: "local" | "cloud";
    localId?: string;
    cloudId?: string;
}
export interface ProjectSelection {
    location: "local" | "cloud";
    id: string;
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
        id: string;
        key: string;
        attempt: number;
        nextId: number;
        maximum: number;
        opening: string;
        clock: string;
        clockMode: "watch" | "reconnect";
        pending: Record<string, PendingRequest>;
    };
    sessions: Record<string, ChatSession>;
    models: ModelOption[];
    defaultModelId: string;
    selectedId: string;
    drafts: Record<string, string>;
    draftVersion: number;
    buffered: import("./protocol").Packet[];
    syncing: boolean;
    error: string;
    notice: string;
    supportsLocal: boolean;
    local: LocalContext | null;
    localRequest: string;
    localEffects: Record<string, { epoch: number; requestId: string }>;
    cloudProjects: string[];
    projects: AgentProject[];
    revocationRequest: string;
    projectPreferences: Record<string, ProjectPreference>;
    desktops: DesktopDevice[];
    cloudStorage: CloudStorage;
    modelProvider: {
        settings: AgentModelProvider | null;
        error: string;
        notice: string;
    };
}
