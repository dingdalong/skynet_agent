import type { Command, Effect, Json, Transition } from "@skynet/contracts";
import {
    gatewayMaxMessageBytes,
    decodePacket,
    encodePacket,
    ownerOf,
    type Packet,
} from "./protocol";
import type {
    AgentProject,
    AgentState,
    ChatSession,
    ReasoningBlock,
    ToolCall,
    AgentSnapshot,
    AgentModelProvider,
    CloudStorage,
    CloudStorageLimit,
    CloudStorageUsage,
} from "./types";
export type * from "./types";
import {
    activeCloudProjects,
    isSending,
    draftProject,
    projectPreferenceKey,
    creatingProject,
} from "./selectors";

function emptyModelProvider(): AgentState["modelProvider"] {
    return { settings: null, error: "", notice: "" };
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
            id: "",
            key: "",
            attempt: 0,
            nextId: 1,
            opening: "",
            clock: "",
            clockMode: "watch",
            pending: {},
        },
        sessions: {},
        models: [],
        defaultModelId: "",
        selectedId: "",
        drafts: { "": "" },
        draftVersion: 0,
        buffered: [],
        snapshotBuffer: null,
        syncing: false,
        error: "",
        notice: "",
        projects: [],
        projectPreferences: {},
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
    emit(kind: Effect["kind"], input: Effect["input"]): string {
        const id = `${this.state.connection.epoch}:${++this.state.sequence}:${kind}`;
        this.effects.push({ id, kind, input });
        return id;
    }
    clock(mode: "watch" | "reconnect", milliseconds = 1_000) {
        const connection = this.state.connection;
        if (connection.clock && connection.clockMode === mode) return;
        connection.clockMode = mode;
        connection.clock = this.emit("timer.wait", {
            key: "agent.clock",
            milliseconds,
        });
    }
    connect() {
        const { connection } = this.state;
        if (
            Object.values(connection.pending).some(
                (request) => request.name === "AgentChatReq",
            )
        )
            this.state.notice =
                "发送结果尚未确认，请先查看服务器恢复的会话，避免重复发送。";
        if (connection.key) this.emit("socket.close", { key: connection.key });
        connection.epoch++;
        connection.key = `agent.${connection.epoch}`;
        connection.id = "";
        connection.opening = "";
        connection.clock = "";
        connection.nextId = 1;
        connection.pending = {};
        connection.status = "connecting";
        this.state.buffered = [];
        this.state.snapshotBuffer = null;
        this.state.syncing = false;
        this.state.error = "";
        this.state.cloudStorage = emptyStorage();
        this.state.modelProvider = emptyModelProvider();
        connection.opening = this.emit("socket.open", {
            key: connection.key,
            url: this.state.configuration.url,
        });
        this.clock("watch");
    }
    lost(message: string, retry = true) {
        const { connection } = this.state;
        if (
            Object.values(connection.pending).some(
                (request) => request.name === "AgentChatReq",
            )
        )
            this.state.notice =
                "发送结果尚未确认。重连后请先查看会话；为避免重复执行，客户端不会自动重发。";
        if (connection.key) this.emit("socket.close", { key: connection.key });
        connection.key = "";
        connection.id = "";
        connection.opening = "";
        connection.pending = {};
        connection.clock = "";
        this.state.syncing = false;
        this.state.buffered = [];
        this.state.snapshotBuffer = null;
        this.state.error = message;
        this.state.cloudStorage = emptyStorage();
        this.state.modelProvider = emptyModelProvider();
        if (retry && this.state.configuration.enabled) {
            connection.status = "retrying";
            connection.attempt++;
            this.clock(
                "reconnect",
                Math.min(
                    1_000 * 2 ** Math.min(connection.attempt - 1, 4),
                    15_000,
                ),
            );
        } else
            connection.status = this.state.configuration.enabled
                ? "error"
                : "offline";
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
    ) {
        const { connection } = this.state;
        if (!connection.id) throw Error("请先连接服务器");
        if (Object.keys(connection.pending).length >= 16)
            throw Error("在途请求过多，请稍后再试");
        if (connection.nextId > 0xffff_ffff) {
            this.lost("连接请求编号已耗尽，正在重新连接");
            return;
        }
        const id = connection.nextId;
        // Encoding must succeed before registering the request or its timer.
        const data =
            name === "LoginReq"
                ? null
                : encodePacket(
                      name,
                      id,
                      body,
                      undefined,
                      gatewayMaxMessageBytes,
                  );
        connection.nextId++;
        connection.pending[String(id)] = {
            name,
            target,
            text,
            before,
            cursor,
            page,
            chain: chain ?? (name === "AgentSnapshotReq" ? id : undefined),
            draftVersion: this.state.draftVersion,
            age: 0,
        };
        this.effects.push({
            id: `wire:${connection.epoch}:${id}`,
            kind: data === null ? "agent.socket.authenticate" : "socket.send",
            input:
                data === null
                    ? { key: connection.key, connectionId: connection.id, id }
                    : {
                          key: connection.key,
                          connectionId: connection.id,
                          data,
                      },
        });
        this.clock("watch");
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
            this.lost("服务器更新积压，正在重新获取会话");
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
            !this.state.connection.id ||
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
            if (previous) previous.session.messages = [];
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
    updateSession(
        chat: ChatSession,
        keepMessages = chat.session.id === this.state.selectedId,
    ) {
        const next = chat.session;
        if (!next.id) throw Error("服务器返回了无效会话");
        const existing = this.state.sessions[next.id];
        const old = existing?.session;
        if (old && next.revision < old.revision) return;
        if (!keepMessages) {
            next.messages = [];
        } else if (old?.messages.length) {
            const start = next.message_start ?? 0;
            const previous = old.message_start ?? 0;
            if (start > previous + old.messages.length) {
                this.history();
            } else if (start > previous) {
                next.messages = [
                    ...old.messages.slice(0, start - previous),
                    ...next.messages,
                ];
                next.message_start = previous;
            }
        }
        this.state.sessions[next.id] = chat;
        if (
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
    }
    snapshot(snapshot: AgentSnapshot, login: boolean) {
        if (
            !snapshot ||
            snapshot.username !== this.state.configuration.username
        )
            throw Error("服务器快照身份不匹配");
        this.discardHistoryRequests();
        this.state.sessions = {};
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
        this.state.models = snapshot.models;
        this.state.defaultModelId = snapshot.default_model_id;
        if (
            this.state.selectedId &&
            !this.state.sessions[this.state.selectedId]
        )
            this.state.selectedId = "";
        if (login) {
            this.state.connection.status = "online";
            this.state.connection.attempt = 0;
            this.state.error = "";
        }
        this.state.syncing = false;
        if (this.state.selectedId) this.history();
        const buffered = this.state.buffered;
        this.state.buffered = [];
        for (const packet of buffered) this.notification(packet);
    }
    unavailable() {
        this.state.connection.status = "unavailable";
        this.state.connection.pending = {};
        this.state.sessions = {};
        this.state.selectedId = "";
        this.state.projects = [];
        this.state.buffered = [];
        this.state.snapshotBuffer = null;
        this.state.syncing = false;
        this.state.error = "";
        this.state.cloudStorage = emptyStorage();
        this.state.modelProvider = emptyModelProvider();
    }
    notification(packet: Packet) {
        const connection = this.state.connection;
        if (packet.name === "UserManagementChangedNtf") {
            if (connection.status === "online") {
                delete connection.pending[
                    Object.keys(connection.pending).find(
                        (id) =>
                            connection.pending[id].name ===
                            "AgentStoragePolicyGetReq",
                    ) ?? ""
                ];
                for (const [id, request] of Object.entries(
                    connection.pending,
                )) {
                    if (request.name === "AgentModelProviderGetReq")
                        delete connection.pending[id];
                }
                this.state.modelProvider = emptyModelProvider();
                if (Object.keys(connection.pending).length < 16)
                    this.onlineRequest("AgentModelProviderGetReq");
                this.state.cloudStorage.policy = null;
                this.state.cloudStorage.notice = "";
                if (Object.keys(connection.pending).length < 16)
                    this.onlineRequest("AgentStoragePolicyGetReq");
            }
            return;
        }
        if (packet.name === "AppCenterChangedNtf") {
            if (
                packet.body.app_id !== "agent" ||
                Object.values(connection.pending).some(
                    (request) => request.name === "LoginReq",
                )
            )
                return;
            if (!packet.body.enabled) this.unavailable();
            else if (connection.status === "unavailable") {
                connection.status = "restoring";
                this.request(
                    "AgentSnapshotReq",
                    {},
                    this.state.configuration.userId,
                );
            }
            return;
        }
        if (connection.status === "unavailable") return;
        if (
            this.state.connection.status === "restoring" ||
            this.state.snapshotBuffer
        ) {
            if (this.state.buffered.length >= 128)
                this.lost("登录期间更新过多，正在重连");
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
            if (this.state.buffered.length >= 128)
                this.lost("会话更新积压，正在重连");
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
                else this.lost("服务器请求积压，正在重新同步");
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
    response(packet: Packet) {
        const connection = this.state.connection;
        const pending = connection.pending[String(packet.id)];
        if (!pending) return; // Timed-out and previous-connection responses never release a new operation.
        if (
            packet.app !== ownerOf(pending.name) ||
            (packet.name !== "RoutingError" &&
                packet.name !== pending.name.replace(/Req$/, "Res"))
        )
            throw Error("服务器响应类型与请求不匹配");
        delete connection.pending[String(packet.id)];
        if (packet.body.ret !== 1) {
            const error = packet.body.error as { message?: string } | null;
            const message = error?.message || "服务器拒绝了请求";
            if (
                pending.name === "AgentModelProviderGetReq" ||
                pending.name === "AgentModelProviderSetReq"
            ) {
                this.state.modelProvider.error = message;
                this.state.modelProvider.notice = "";
                if (pending.name === "AgentModelProviderGetReq")
                    this.state.modelProvider.settings = null;
                return;
            }
            if (pending.name === "AgentStorageUsageReq") {
                this.state.cloudStorage.usageError = message;
                return;
            }
            if (
                [
                    "AgentStoragePolicyGetReq",
                    "AgentStoragePolicySetReq",
                ].includes(pending.name)
            ) {
                this.state.cloudStorage.adminError = message;
                this.state.cloudStorage.policy = null;
                return;
            }
            if (pending.name === "LoginReq") this.lost(message, false);
            else if (
                pending.name === "AgentSnapshotReq" &&
                packet.body.ret === 4
            )
                this.unavailable();
            else if (pending.name === "AgentSnapshotReq") this.lost(message);
            else if (
                pending.name !== "AgentSessionHistoryReq" ||
                pending.target === this.state.selectedId
            ) {
                this.state.error = message;
                if (
                    pending.name === "AgentSessionHistoryReq" &&
                    !pending.before
                )
                    this.state.buffered = [];
            }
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
                break;
            case "AgentModelProviderSetReq":
                this.state.modelProvider.notice = "模型服务已更新";
                this.state.modelProvider.error = "";
                this.onlineRequest("AgentModelProviderGetReq");
                this.onlineRequest("AgentSnapshotReq");
                break;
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
            case "LoginReq": {
                const identity = packet.body.identity as {
                    username: string;
                    user_id: string;
                };
                if (
                    !identity?.user_id ||
                    identity.user_id !== this.state.configuration.userId ||
                    identity.username !== this.state.configuration.username
                )
                    throw Error("服务器登录身份不匹配");
                this.request("AgentSnapshotReq", {}, identity.user_id);
                break;
            }
            case "AgentSnapshotReq": {
                const page = packet.body.snapshot as AgentSnapshot;
                if (
                    !page ||
                    page.username !== this.state.configuration.username ||
                    (pending.target && pending.target !== page.user_id)
                )
                    throw Error("服务器快照身份不匹配");
                const isLogin = Boolean(pending.target);
                const chain = pending.chain ?? packet.id;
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
                    this.request(
                        "AgentSnapshotReq",
                        { cursor: nextCursor },
                        pending.target,
                        "",
                        undefined,
                        nextCursor,
                        nextPage,
                        chain,
                    );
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
                this.state.notice = "";
                break;
            }
            case "AgentSessionModelSetReq":
                this.updateSession(packet.body.chat_session as ChatSession);
                break;
            case "AgentPreferenceSetReq": {
                this.state.defaultModelId = String(packet.body.model_id);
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
            // Cancellation is acknowledged here, but the run stays active until its terminal snapshot.
            case "AgentMessageCancelReq":
                break;
        }
    }
    effect(payload: Record<string, unknown>) {
        const connection = this.state.connection;
        const id = String(payload.id);
        if (id === connection.opening) {
            connection.opening = "";
            if (payload.error) {
                this.lost(String(payload.error));
                return;
            }
            connection.id = String(
                (payload.value as Record<string, unknown>).connectionId,
            );
            connection.status = "restoring";
            this.request("LoginReq", {});
        } else if (id === connection.clock) {
            connection.clock = "";
            if (payload.error) {
                this.lost("宿主计时失败，请重新连接", false);
                return;
            }
            if (connection.clockMode === "reconnect") {
                this.connect();
                return;
            }
            for (const request of Object.values(connection.pending))
                request.age++;
            if (
                Object.values(connection.pending).some(
                    (request) => request.age >= 15,
                ) ||
                (connection.status === "connecting" && !connection.id)
            ) {
                // URLSession may still be completing the handshake; it is bounded independently too.
                if (
                    connection.status !== "connecting" ||
                    ++connection.attempt >= 15
                )
                    this.lost("服务器请求超时，正在恢复连接");
            }
            if (connection.opening || Object.keys(connection.pending).length)
                this.clock("watch");
        } else if (
            id.startsWith(`wire:${connection.epoch}:`) &&
            payload.error
        ) {
            const requestId = id.split(":")[2];
            if (connection.pending[requestId])
                this.lost(`发送失败：${String(payload.error)}`);
        }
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
    if (
        Object.values(connection.pending).some(
            (request) => request.name === "AgentChatReq",
        )
    )
        turn.state.notice = "上次发送的结果未确认，请先查看服务器恢复的会话。";
    connection.pending = {};
    connection.key = "";
    connection.id = "";
    connection.opening = "";
    connection.clock = "";
    connection.attempt = 0;
    turn.state.buffered = [];
    turn.state.snapshotBuffer = null;
    turn.state.syncing = false;
    connection.status = "offline";
    turn.state.cloudStorage = emptyStorage();
    turn.state.modelProvider = emptyModelProvider();
    return turn.finish();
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
            case "$resource":
                if (
                    body.key !== state.connection.key ||
                    body.connectionId !== state.connection.id
                )
                    break;
                if (body.error) turn.lost(`连接中断：${String(body.error)}`);
                else if (typeof body.data === "string") {
                    const packet = decodePacket(body.data);
                    if (packet.id === 0) turn.notification(packet);
                    else turn.response(packet);
                } else throw Error("服务器应发送二进制 protobuf 消息");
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
                    state.defaultModelId = "";
                    state.selectedId = "";
                    state.drafts = { "": "" };
                    state.projects = [];
                    state.draftVersion++;
                    state.notice = "";
                }
                state.connection.attempt = 0;
                turn.connect();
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
            case "storage.load":
                state.cloudStorage.usageError = "";
                state.cloudStorage.adminError = "";
                turn.onlineRequest("AgentStorageUsageReq");
                turn.onlineRequest("AgentStoragePolicyGetReq");
                break;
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
                state.connection.attempt = 0;
                turn.connect();
                break;
            case "connection.disconnect":
                state.configuration.enabled = false;
                turn.lost("", false);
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
            case "draft.set":
                if (typeof body.text !== "string" || body.text.length > 32_000)
                    throw Error("输入不能超过 32000 字符");
                if (body.target !== "" && !state.sessions[String(body.target)])
                    throw Error("草稿会话不存在");
                state.drafts[String(body.target)] = body.text;
                break;
            case "model.select": {
                const modelId = String(body.id);
                if (!state.models.some((model) => model.id === modelId))
                    throw Error("模型不存在");
                state.error = "";
                if (!state.selectedId) {
                    if (state.connection.status !== "online")
                        throw Error("请先连接服务器");
                    turn.request("AgentPreferenceSetReq", {
                        model_id: modelId,
                    });
                } else {
                    if (state.connection.status !== "online")
                        throw Error("请先连接服务器");
                    const changing = Object.values(
                        state.connection.pending,
                    ).find(
                        (request) =>
                            request.name === "AgentSessionModelSetReq" &&
                            request.target === state.selectedId,
                    );
                    if (changing?.text === modelId) break;
                    if (changing) throw Error("模型切换正在进行");
                    if (state.sessions[state.selectedId]?.model_id === modelId)
                        break;
                    turn.request(
                        "AgentSessionModelSetReq",
                        { session_id: state.selectedId, model_id: modelId },
                        state.selectedId,
                        modelId,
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
                if (session?.session.run_id) throw Error("请等待当前任务结束");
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
                if (text.length > 32_000)
                    throw Error("输入不能超过 32000 字符");
                if (!state.models.length)
                    throw Error("Agent 管理员尚未配置模型服务");
                const modelId = session?.model_id || state.defaultModelId;
                if (!state.models.some((model) => model.id === modelId))
                    throw Error("原模型不可用，请重新选择");
                const last = session?.session.messages.at(-1);
                const previousUser = session?.session.messages.at(-2);
                const retry = command.type === "chat.retry";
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
                if (retry && !retryText.trim()) {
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
                if (!session && (!selectedProject || creatingProject(state)))
                    throw Error("请先选择项目");
                if (!retry && !text.trim()) throw Error("请输入消息");
                if (!retry) state.drafts[state.selectedId] = text;
                state.error = "";
                turn.request(
                    "AgentChatReq",
                    {
                        session_id: state.selectedId,
                        text: retry ? retryText : text,
                        model_id: modelId,
                        ...(!session
                            ? {
                                  cloud_project: selectedProject,
                                  project_id: state.projects.find(
                                      (item) =>
                                          !item.removed &&
                                          item.cloud_project ===
                                              selectedProject,
                                  )?.id,
                              }
                            : {}),
                    },
                    state.selectedId,
                    retry ? "" : text,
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
            case "error.dismiss":
                state.error = "";
                state.notice = "";
                break;
            default:
                throw Error("未知 Agent 命令");
        }
    } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        if (command.type === "$resource") turn.lost(message, false);
        else state.error = message;
    }
    return turn.finish();
}
