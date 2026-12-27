import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import {
    initialAgentState,
    reduceAgent,
    startAgent,
} from "../packages/agent-client/src/index";
import {
    decodeBody,
    decodePacket,
    encodeBody,
    encodePacket,
    fromBase64,
    hash,
    ownerOf,
    toBase64,
} from "../packages/agent-client/src/protocol";
import type {
    AgentState,
    ChatSession,
} from "../packages/agent-client/src/types";
import {
    DEFAULT_MAX_MESSAGE_BYTES,
    activeChatProjects,
    activeCloudProjects,
    activeKernelCapabilities,
    activeKernelModels,
    activeKernelType,
    activeModelId,
    activeProjectId,
    activeTasks,
    activeWorkbenchProjects,
    clampUtf8Bytes,
    draftProject,
    draftProjectId,
    effectiveSubagentModelId,
    isCancellingTask,
    isWorkflowProjectOccupied,
    messageBytesWarningThreshold,
    resolveMaxMessageBytes,
    utf8ByteLength,
    waitingSummary,
    workflowProjectPendingProposals,
    workflowProjectTasks,
    workflowTaskRuns,
} from "../packages/agent-client/src/selectors";
import type { Json, Transition } from "@skynet/contracts";

const origin = "ws://127.0.0.1:18787";
const vectors = JSON.parse(
    readFileSync(
        new URL(
            "../../common/proto/testdata/protocol_vectors.json",
            import.meta.url,
        ),
        "utf8",
    ),
);
const hex = (base64: string) => Buffer.from(fromBase64(base64)).toString("hex");
const frame = (hex: string) =>
    toBase64(new Uint8Array(Buffer.from(hex, "hex")));

function session(revision = 1, status = 1): ChatSession {
    return {
        session: {
            id: "s1",
            title: "测试",
            revision,
            updated_at: 1,
            run_id: status === 1 ? "r1" : "",
            cancelling: false,
            messages: [
                {
                    id: "m1",
                    role: 2,
                    content: "",
                    created_at: 1,
                    status,
                    run_id: "r1",
                    error: null,
                    ret: 0,
                    tool_calls: [],
                    reasoning: [],
                    replies: [],
                },
            ],
        },
        model_id: "model1",
        permission_model_id: "",
        cloud_project: "演示",
    };
}

class Client {
    state = initialAgentState();
    last: Transition<AgentState> = { state: this.state };
    command(type: string, payload: Json = {}) {
        this.last = reduceAgent(this.state, { type, payload });
        this.state = this.last.state;
        return this.last;
    }
    effect(id: string, value?: Json, error?: string) {
        return this.command(
            "$effect",
            error !== undefined ? { id, error } : { id, value: value ?? {} },
        );
    }
    resource(name: string, body: object, id?: string) {
        const app = ownerOf(name)!;
        const data = encodeBody(name, body, app);
        if (id !== undefined) {
            return this.effect(id, { kind: 2, data });
        }
        return this.command("$gateway", { kind: "notification", app, data });
    }
    routingError(id: string, ret: number, message = "应用服务已下线") {
        const text = new TextEncoder().encode(message);
        const bytes = new Uint8Array(1 + text.length);
        bytes[0] = ret;
        bytes.set(text, 1);
        return this.effect(id, { kind: 4, data: toBase64(bytes) });
    }
    pending(name: string): string | undefined {
        return Object.entries(this.state.connection.pending).find(
            ([, value]) => value.name === name,
        )?.[0];
    }
    snapshot(sessions: ChatSession[] = []) {
        return {
            username: "alice",
            user_id: "u1",
            projects: [{ id: "project/demo", cloud_project: "演示" }],
            chat_sessions: sessions.map((chat) => ({
                ...chat,
                session: { ...chat.session, messages: [] },
            })),
            models: [{ id: "model1", name: "模型一" }],
            default_model_id: "model1",
        };
    }
    history(chat: ChatSession) {
        this.resource(
            "AgentSessionHistoryRes",
            { ret: 1, chat_session: chat },
            this.pending("AgentSessionHistoryReq")!,
        );
    }
    open(chat = session()) {
        this.command("session.select", { id: chat.session.id });
        this.history(chat);
    }
    connect() {
        this.command("$user", {
            url: `${origin}/agent`,
            username: "alice",
            userId: "u1",
        });
        this.command("$gateway", { kind: "status", status: "online" });
    }
    login(sessions: ChatSession[] = []) {
        this.connect();
        this.restore(sessions);
    }
    restore(sessions: ChatSession[] = []) {
        expect(this.state.connection.status).toBe("restoring");
        this.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: this.snapshot(sessions) },
            this.pending("AgentSnapshotReq")!,
        );
    }
}

describe("Agent client lifecycle and projects", () => {
    it("loads model service permissions, preserves the revision on conflicts and refreshes the catalog", () => {
        const client = new Client();
        client.login();
        const load = () => client.command("model_provider.load");
        const get = (settings?: object) =>
            client.resource(
                "AgentModelProviderGetRes",
                { ret: 1, model_provider: settings },
                client.pending("AgentModelProviderGetReq")!,
            );
        load();
        get();
        expect(client.state.modelProvider.settings).toBeNull();
        client.resource("UserManagementChangedNtf", {});
        get({
            revision: "",
            providers: [],
            default_model_id: "",
            permission_model_id: "",
            supported_api_modes: [
                {
                    id: "openai_responses",
                    label: "OpenAI Responses",
                    default_reasoning_efforts: [
                        "low",
                        "medium",
                        "high",
                        "xhigh",
                        "max",
                    ],
                    url_hint:
                        "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。",
                },
            ],
        });
        expect(client.state.modelProvider.settings?.providers).toEqual([]);
        expect(
            client.state.modelProvider.settings?.supported_api_modes?.[0]?.id,
        ).toBe("openai_responses");
        const request = {
            revision: "one",
            providers: [
                {
                    id: "deepseek",
                    name: "DeepSeek",
                    api_mode: "openai_responses",
                    base_url: "https://example.org",
                    api_key: "test-only-key",
                    reasoning_efforts: ["low", "medium", "high"],
                    models: [
                        {
                            id: "fast",
                            name: "快速",
                            image_input: false,
                            context_window: 0,
                        },
                        {
                            id: "vision",
                            name: "视觉",
                            image_input: true,
                            context_window: 200000,
                        },
                    ],
                },
            ],
            default_model_id: "deepseek/fast",
            permission_model_id: "",
        };
        const adminView = {
            revision: "one",
            providers: [
                {
                    id: "deepseek",
                    name: "DeepSeek",
                    api_mode: "openai_responses",
                    base_url: "https://example.org",
                    api_key_configured: true,
                    reasoning_efforts: ["low", "medium", "high"],
                    models: request.providers[0].models,
                },
            ],
            default_model_id: "deepseek/fast",
            permission_model_id: "",
            supported_api_modes: [
                {
                    id: "openai_responses",
                    label: "OpenAI Responses",
                    default_reasoning_efforts: [
                        "low",
                        "medium",
                        "high",
                        "xhigh",
                        "max",
                    ],
                    url_hint: "",
                },
            ],
        };
        load();
        get(adminView);
        expect(
            client.state.modelProvider.settings?.providers[0]?.models,
        ).toEqual([
            {
                id: "fast",
                name: "快速",
                image_input: false,
                web_search: false,
                context_window: 0,
            },
            {
                id: "vision",
                name: "视觉",
                image_input: true,
                web_search: false,
                context_window: 200000,
            },
        ]);

        // 一键拉取远端模型列表：密钥绝不落入 AgentState，且正常/错误态按 rowKey 独立更新。
        const fetchResult = client.command("model_provider.fetchModels", {
            rowKey: "deepseek",
            provider_id: "deepseek",
            api_mode: "openai_responses",
            base_url: "https://example.org",
            api_key: "ephemeral-fetch-secret",
        });
        expect(
            fetchResult.effects?.find(
                (effect) => effect.kind === "gateway.request",
            ),
        ).toBeTruthy();
        expect(JSON.stringify(client.state)).not.toContain(
            "ephemeral-fetch-secret",
        );
        expect(client.state.modelProvider.remoteModels?.deepseek?.status).toBe(
            "loading",
        );
        client.resource(
            "AgentModelProviderFetchModelsRes",
            {
                ret: 1,
                models: [
                    {
                        id: "fast",
                        name: "快速",
                        context_window: 128000,
                        image_input: false,
                    },
                    {
                        id: "vision",
                        name: "视觉",
                        context_window: 200000,
                        image_input: true,
                    },
                ],
            },
            client.pending("AgentModelProviderFetchModelsReq")!,
        );
        expect(client.state.modelProvider.remoteModels?.deepseek?.status).toBe(
            "ready",
        );
        expect(
            client.state.modelProvider.remoteModels?.deepseek?.models,
        ).toHaveLength(2);

        load();
        expect(client.state.modelProvider.settings).toBeNull();
        expect(client.state.modelProvider.remoteModels).toEqual({});
        get(adminView);
        const result = client.command("model_provider.set", request);
        const wire = result.effects?.find(
            (effect) => effect.kind === "gateway.request",
        );
        expect(wire).toBeTruthy();
        expect(JSON.stringify(client.state)).not.toContain("test-only-key");
        client.resource(
            "AgentModelProviderSetRes",
            { ret: 2, error: { message: "模型服务配置已被修改，请重新加载" } },
            client.pending("AgentModelProviderSetReq")!,
        );
        expect(client.state.modelProvider.error).toContain("重新加载");
        expect(client.state.modelProvider.settings?.revision).toBe("one");
        client.command("model_provider.set", request);
        client.resource(
            "AgentModelProviderSetRes",
            { ret: 1 },
            client.pending("AgentModelProviderSetReq")!,
        );
        expect(client.state.modelProvider.notice).toBe("模型服务已更新");
        expect(client.pending("AgentModelProviderGetReq")).toBeTruthy();
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    ...client.snapshot(),
                    models: [],
                    default_model_id: "",
                },
            },
            client.pending("AgentSnapshotReq")!,
        );
        client.command("chat.send", { target: "", text: "测试" });
        expect(client.state.error).toBe("Agent 管理员尚未配置模型服务");
        client.command("models.refresh");
        expect(client.pending("AgentSnapshotReq")).toBeTruthy();
    });

    it("loads personal usage, refreshes on authorization changes and changes the cloud threshold on the shared Gateway channel", () => {
        const client = new Client();
        client.login();
        client.command("storage.load");
        client.resource(
            "AgentStorageUsageRes",
            {
                ret: 1,
                used_bytes: 4096,
                limit_mib: 64,
                projects: [
                    { project_id: "p1", name: "演示", used_bytes: 4096 },
                ],
            },
            client.pending("AgentStorageUsageReq")!,
        );
        client.resource(
            "AgentStoragePolicyGetRes",
            { ret: 1 },
            client.pending("AgentStoragePolicyGetReq")!,
        );
        expect(client.state.cloudStorage.usage?.projects[0].used_bytes).toBe(
            4096,
        );
        expect(client.state.cloudStorage.policy).toBeNull();
        client.resource("UserManagementChangedNtf", {});
        client.resource(
            "AgentStoragePolicyGetRes",
            {
                ret: 1,
                storage_limit: {
                    limit_mib: 64,
                    default_limit_mib: 64,
                    overridden: false,
                },
            },
            client.pending("AgentStoragePolicyGetReq")!,
        );
        expect(client.state.cloudStorage.policy?.limit_mib).toBe(64);
        client.command("storage.limit.set", { limit_mib: 20 });
        client.resource(
            "AgentStoragePolicySetRes",
            { ret: 1 },
            client.pending("AgentStoragePolicySetReq")!,
        );
        expect(client.pending("AgentStorageUsageReq")).toBeTruthy();
        expect(client.pending("AgentStoragePolicyGetReq")).toBeTruthy();
        expect(client.state.cloudStorage.notice).toContain("上限已更新");
        client.command("connection.reconnect");
        expect(client.state.cloudStorage.policy).toBeNull();
        expect(client.state.cloudStorage.usage).toBeNull();
    });
    it("clears deleted session drafts on snapshot and keeps the host channel through service retirement", () => {
        const client = new Client();
        client.state = startAgent(client.state).state;
        client.connect();
        client.state.selectedId = "deleted";
        client.state.drafts = { deleted: "private", "": "keep" };
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot([session()]) },
            client.pending("AgentSnapshotReq")!,
        );
        expect(client.state.connection.status).toBe("online");
        expect(client.state.drafts).toEqual({ "": "keep" });
        expect(client.state.selectedId).toBe("");
        client.command("session.select", { id: "s1" });
        const change = (enabled: boolean) =>
            client.resource("AppCenterChangedNtf", {
                app_id: "agent",
                enabled,
            });
        change(false);
        expect(client.state.connection.status).toBe("unavailable");
        expect(client.state.connection.gatewayOnline).toBe(true);
        client.resource("AgentSessionUpdatedNtf", { chat_session: session() });
        expect(client.state.sessions).toEqual({});
        change(true);
        expect(client.state.selectedId).toBe("");
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot() },
            client.pending("AgentSnapshotReq")!,
        );
        expect(client.state.connection.status).toBe("online");
        expect(client.state.connection.gatewayOnline).toBe(true);
        expect(client.pending("AgentChatReq")).toBeUndefined();
    });
    it("waits on the shared host channel when Agent is offline at first open", () => {
        const client = new Client();
        client.connect();
        client.routingError(client.pending("AgentSnapshotReq")!, 4);
        expect(client.state.connection.status).toBe("unavailable");
        client.resource("AppCenterChangedNtf", {
            app_id: "agent",
            enabled: true,
        });
        expect(client.pending("AgentSnapshotReq")).toBeTruthy();
    });
    it("keeps repeated model selection idempotent without adding an error above history", () => {
        const client = new Client();
        client.login([session(1, 2)]);
        client.state.selectedId = "s1";
        client.state.models.push({
            id: "model2",
            name: "Model 2",
        });
        client.command("model.select", { id: "model2" });
        const sequence = client.state.sequence;
        client.command("model.select", { id: "model2" });
        expect(client.state.error).toBe("");
        expect(client.state.sequence).toBe(sequence);
        const updated = session(2, 2);
        updated.model_id = "model2";
        client.resource(
            "AgentSessionModelSetRes",
            { ret: 1, chat_session: updated },
            client.pending("AgentSessionModelSetReq")!,
        );
        expect(
            client.command("model.select", { id: "model2" }).effects,
        ).toEqual([]);
        expect(client.state.error).toBe("");
    });
    it("creates a named project, preserves drafts on rejection and locks selection on first send", () => {
        const client = new Client();
        client.login();
        client.command("draft.set", { target: "", text: "first" });
        client.command("chat.send", { target: "", text: "first" });
        expect(client.state.error).toContain("选择项目");
        client.command("project.create", { id: "项目 A" });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 2 },
            client.pending("AgentCloudProjectCreateReq")!,
        );
        expect(client.state.drafts[""]).toBe("first");
        client.command("project.create", { id: "项目 A" });
        const createdProject = {
            id: "project/a",
            cloud_project: "项目 A",
            display_name: "项目 A",
            removed: false,
        };
        client.resource("AgentCloudProjectCreatedNtf", {
            name: "项目 A",
            project: createdProject,
        });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 1, name: "项目 A", project: createdProject },
            client.pending("AgentCloudProjectCreateReq")!,
        );
        expect(activeCloudProjects(client.state)).toEqual(["演示", "项目 A"]);
        expect(
            client.state.projects.find(
                (item) => item.cloud_project === "项目 A",
            )?.id,
        ).toBe("project/a");
        expect(draftProject(client.state)).toBe("项目 A");
        const firstSend = client.command("chat.send", {
            target: "",
            text: "first",
        });
        const sendWire = firstSend.effects?.find(
            (effect) => effect.kind === "gateway.request",
        );
        expect((sendWire?.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "",
                    text: "first",
                    model_id: "model1",
                    cloud_project: "项目 A",
                    project_id: "project/a",
                },
                "agent",
            ),
        );
        client.command("project.select", { id: "演示" });
        expect(draftProject(client.state)).toBe("项目 A");
        const chat = { ...session(1, 2), cloud_project: "项目 A" };
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: chat },
            client.pending("AgentChatReq")!,
        );
        client.command("project.select", { id: "演示" });
        expect(client.state.error).toContain("固定");
        client.command("session.new");
        expect(draftProject(client.state)).toBe("项目 A");
        client.command("session.new", { id: "演示" });
        expect(client.state.selectedId).toBe("");
        expect(draftProject(client.state)).toBe("演示");
        client.command("session.new", { id: "不存在" });
        expect(client.state.error).toContain("不可用");
    });
    it("trims project creation names and restores missing cloud workspaces", () => {
        const client = new Client();
        client.login();
        client.command("project.create", { id: "  项目 B  " });
        const createId = client.pending("AgentCloudProjectCreateReq")!;
        client.resource("AgentCloudProjectCreatedNtf", {
            name: "项目 B",
            project: {
                id: "project/b",
                cloud_project: "项目 B",
                removed: false,
            },
        });
        client.resource(
            "AgentCloudProjectCreateRes",
            {
                ret: 1,
                name: "项目 B",
                project: {
                    id: "project/b",
                    cloud_project: "项目 B",
                    removed: false,
                },
            },
            createId,
        );
        expect(activeCloudProjects(client.state)).toContain("项目 B");
        expect(draftProject(client.state)).toBe("项目 B");

        client.state.projects.push({
            id: "project/lost",
            cloud_project: "丢失项目",
            removed: true,
        });
        const missingCloud = {
            ...session(2, 2),
            cloud_project: "丢失项目",
            needs_workspace: true,
            recovery_notice: "原项目目录不可用，请恢复原目录或新建会话",
        };
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: missingCloud,
        });
        client.command("session.select", { id: "s1" });
        client.command("project.restore");
        const restoreId = client.pending("AgentCloudProjectCreateReq")!;
        const restoredProject = {
            id: "project/lost",
            cloud_project: "丢失项目",
            removed: false,
        };
        client.resource("AgentCloudProjectCreatedNtf", {
            name: "丢失项目",
            project: restoredProject,
        });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 1, name: "丢失项目", project: restoredProject },
            restoreId,
        );
        expect(
            client.state.projects.find((item) => item.id === "project/lost")
                ?.removed,
        ).toBe(false);
        expect(client.state.sessions.s1.needs_workspace).toBe(false);
        expect(client.state.sessions.s1.recovery_notice).toBeUndefined();
        client.command("project.restore");
        expect(client.state.error).toContain("无需恢复");
    });
    it("deduplicates burst AgentProjectsChangedNtf without overflowing pending requests", () => {
        const client = new Client();
        client.login();
        for (let i = 0; i < 20; i++)
            client.resource("AgentProjectsChangedNtf", {});
        const pendingSnapshots = Object.values(
            client.state.connection.pending,
        ).filter((item) => item.name === "AgentSnapshotReq");
        expect(pendingSnapshots).toHaveLength(1);
        expect(client.state.connection.status).toBe("online");
    });
    it("rejects mismatched snapshot identity against the host user", () => {
        const client = new Client();
        client.connect();
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: { ...client.snapshot(), user_id: "other" },
            },
            client.pending("AgentSnapshotReq")!,
        );
        expect(client.state.error).toContain("身份不匹配");
    });
});

describe("public protobuf protocol", () => {
    it("matches shared Lua/C envelope vectors and UTF-8 payloads", () => {
        expect(hash("skynet.agent.v1.AgentChatReq")).toBe(
            vectors.hashes.chat_req,
        );
        expect(
            hex(
                encodePacket("AgentChatReq", 2, {
                    session_id: "session-1",
                    text: "你好",
                }),
            ),
        ).toBe(vectors.frames.chat_request);
        for (const key of [
            "message_streaming",
            "message_completed",
            "message_cancelled",
            "message_failed",
        ])
            expect(decodePacket(frame(vectors.frames[key])).id).toBe(0);
    });
    it("rejects invalid direction, compression, sizes and request numbers", () => {
        expect(() =>
            decodePacket(encodePacket("UserManagementSelfReq", 1, {})),
        ).toThrow("方向");
        expect(() =>
            decodePacket(encodePacket("UserManagementSelfRes", 0, {})),
        ).toThrow("方向");
        const bytes = fromBase64(encodePacket("UserManagementSelfRes", 1, {}));
        bytes[0] = 1;
        expect(() => decodePacket(toBase64(bytes))).toThrow("帧");
        expect(() => decodePacket("bad")).toThrow();
        expect(() =>
            encodePacket("UserManagementSelfReq", 0x1_0000_0000, {}),
        ).toThrow();
        expect(() =>
            encodePacket(
                "AgentChatReq",
                1,
                { text: "x".repeat(300_000) },
                undefined,
                300_000,
            ),
        ).toThrow("300000");
    });
});

describe("Agent actor", () => {
    it("buffers notifications arriving before snapshot and preserves newer full snapshots", () => {
        const client = new Client();
        client.connect();
        const newer = session(3, 2);
        newer.session.messages[0].content = "已完成";
        client.resource("AgentSessionUpdatedNtf", { chat_session: newer });
        client.restore([session(1)]);
        expect(client.state.sessions.s1.session.messages).toEqual([]);
        client.open(newer);
        expect(client.state.sessions.s1.session.messages[0].content).toBe(
            "已完成",
        );
        client.resource("AgentSessionUpdatedNtf", { chat_session: session(2) });
        expect(client.state.sessions.s1.session.revision).toBe(3);
    });
    it("loads only the selected session, prepends once, and drops a page after switching", () => {
        const client = new Client();
        const page = session();
        page.session.message_start = 2;
        const other = session();
        other.session.id = "s2";
        client.login([page, other]);
        expect(client.pending("AgentSessionHistoryReq")).toBeUndefined();
        client.open(page);
        client.command("history.load", { target: "s1" });
        const pending = client.pending("AgentSessionHistoryReq")!;
        expect(client.state.connection.pending[pending].before).toBe(2);
        expect(
            client.command("history.load", { target: "s1" }).effects,
        ).toEqual([]);
        const older = session();
        older.session.message_start = 1;
        older.session.messages[0].id = "older";
        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            run_id: "r1",
            revision: 2,
            delta: "live",
        });
        older.session.revision = 10;
        client.history(older);
        expect(client.state.sessions.s1.session.revision).toBe(2);
        expect(
            client.state.sessions.s1.session.messages.map((m) => [
                m.id,
                m.content,
            ]),
        ).toEqual([
            ["older", ""],
            ["m1", "live"],
        ]);
        client.command("history.load", { target: "s1" });
        const late = client.pending("AgentSessionHistoryReq")!;
        client.command("session.select", { id: "s2" });
        client.resource(
            "AgentSessionHistoryRes",
            { ret: 1, chat_session: older },
            late,
        );
        expect(client.state.sessions.s1.session.messages).toEqual([]);
        expect(client.state.selectedId).toBe("s2");
    });
    it("repairs revision gaps and ignores duplicates, including pushes racing a snapshot", () => {
        const client = new Client();
        client.login([session()]);
        client.open();
        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            run_id: "r1",
            message_id: "m1",
            delta: "丢失前缀",
            revision: 3,
        });
        expect(client.state.syncing).toBe(true);
        const id = client.pending("AgentSnapshotReq")!;
        const newer = session(4, 2);
        newer.session.messages[0].content = "完整文本";
        client.resource("AgentSessionUpdatedNtf", { chat_session: newer });
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot([session(3)]) },
            id,
        );
        client.history(newer);
        expect(client.state.syncing).toBe(false);
        expect(client.state.sessions.s1.session.revision).toBe(4);
        expect(client.state.sessions.s1.session.messages[0].content).toBe(
            "完整文本",
        );
        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            run_id: "r1",
            message_id: "m1",
            delta: "重复",
            revision: 4,
        });
        expect(client.state.sessions.s1.session.messages[0].content).toBe(
            "完整文本",
        );
    });
    it("merges reasoning, tools and empty terminal reasoning blocks without changing answer text", () => {
        const client = new Client();
        client.login([session()]);
        client.open();
        client.resource("AgentReasoningDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            block: {
                id: "b1",
                run_id: "r1",
                position: 1,
                text: "分析",
                status: "streaming",
            },
            revision: 2,
        });
        client.resource("AgentReasoningDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            block: {
                id: "b1",
                run_id: "r1",
                position: 1,
                text: "",
                status: "completed",
            },
            revision: 3,
        });
        client.resource("AgentToolUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            tool: {
                id: "t1",
                run_id: "r1",
                position: 2,
                name: "read",
                output: "file",
                status: "completed",
                exit_code: 0,
            },
            revision: 4,
        });
        for (const [position, delta, revision] of [
            [3, "进度", 5],
            [4, "最终", 6],
            [4, "回答", 7],
        ] as const) {
            client.resource("AgentMessageDeltaNtf", {
                session_id: "s1",
                message_id: "m1",
                run_id: "r1",
                position,
                delta,
                revision,
            });
        }
        const message = client.state.sessions.s1.session.messages[0];
        expect(message.content).toBe("进度最终回答");
        expect(message.replies).toEqual([
            { position: 3, text: "进度" },
            { position: 4, text: "最终回答" },
        ]);
        expect(message.reasoning[0]).toMatchObject({
            text: "分析",
            status: "completed",
        });
        expect(message.tool_calls[0]).toMatchObject({
            output: "file",
            exit_code: 0,
            position: 2,
        });
    });
    it("keeps draft and selection ownership when a new-session response arrives late", () => {
        const client = new Client();
        client.login([session(1, 2)]);
        client.command("project.select", { id: "演示" });
        client.command("draft.set", { target: "", text: "新任务" });
        client.command("chat.send", { target: "", text: "新任务" });
        const id = client.pending("AgentChatReq")!;
        client.command("session.select", { id: "s1" });
        client.command("draft.set", { target: "s1", text: "另一份草稿" });
        const created = session();
        created.session.id = "s2";
        client.resource("AgentChatRes", { ret: 1, chat_session: created }, id);
        expect(client.state.selectedId).toBe("s1");
        expect(client.state.drafts.s1).toBe("另一份草稿");
        expect(client.state.drafts[""]).toBe("");
    });
    it("moves a next-message draft into the server session after first-send acknowledgment", () => {
        const client = new Client();
        client.login();
        client.command("project.select", { id: "演示" });
        client.command("chat.send", { target: "", text: "第一条" });
        const id = client.pending("AgentChatReq")!;
        client.command("draft.set", { target: "", text: "准备的下一条" });
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: session() },
            id,
        );
        expect(client.state.selectedId).toBe("s1");
        expect(client.state.drafts.s1).toBe("准备的下一条");
        expect(client.state.drafts[""]).toBe("");
    });
    it("accepts background process tool updates after the model turn has completed", () => {
        const client = new Client();
        client.login([session(1, 2)]);
        client.open(session(1, 2));
        client.resource("AgentToolUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 2,
            tool: {
                id: "background",
                run_id: "r1",
                name: "exec_command",
                status: "completed",
                output: "后台结果",
            },
        });
        expect(client.state.syncing).toBe(false);
        expect(
            client.state.sessions.s1.session.messages[0].tool_calls[0].output,
        ).toBe("后台结果");
        expect(client.state.sessions.s1.session.revision).toBe(2);
    });
    it("does not mistake cancel acknowledgment for run completion or replay sends after restart", () => {
        const client = new Client();
        client.login([session()]);
        client.open();
        client.command("chat.cancel", { target: "s1", runId: "r1" });
        const cancelled = client.pending("AgentMessageCancelReq")!;
        client.resource("AgentMessageCancelRes", { ret: 1 }, cancelled);
        expect(client.state.sessions.s1.session.run_id).toBe("r1");
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: session(2, 3),
        });
        expect(client.state.sessions.s1.session.run_id).toBe("");
        client.command("session.new");
        client.command("chat.send", { target: "", text: "不能重放" });
        const resumed = startAgent(client.state);
        expect(resumed.state.notice).toContain("未确认");
        expect(resumed.state.drafts[""]).toBe("不能重放");
        expect(resumed.effects).toEqual([]);
        expect(resumed.state.connection.pending).toEqual({});
    });
    it("binds cancel and retry to the displayed run, starts a new turn and preserves prepared input", () => {
        const client = new Client();
        const initial = session();
        initial.session.messages = [
            {
                id: "u1",
                role: 1,
                content: "原提问",
                created_at: 1,
                status: 2,
                run_id: "",
                error: null,
                ret: 0,
                tool_calls: [],
                reasoning: [],
                replies: [],
            },
            initial.session.messages[0],
        ];
        client.login([initial]);
        client.open(initial);
        client.command("chat.cancel", { target: "s1", runId: "expired" });
        expect(client.pending("AgentMessageCancelReq")).toBeUndefined();
        const failed = session(2, 4);
        failed.session.messages = [
            initial.session.messages[0],
            {
                ...failed.session.messages[0],
                error: { message: "temporary", retryable: true },
            },
        ];
        client.resource("AgentSessionUpdatedNtf", { chat_session: failed });
        client.command("draft.set", { target: "s1", text: "下一条草稿" });
        client.command("chat.retry", { target: "s1", runId: "expired" });
        expect(client.pending("AgentChatReq")).toBeUndefined();
        const sent = client.command("chat.retry", {
            target: "s1",
            runId: "r1",
        });
        const wire = sent.effects?.find(
            (effect) => effect.kind === "gateway.request",
        );
        expect((wire?.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "s1",
                    text: "原提问",
                    model_id: "model1",
                },
                "agent",
            ),
        );
        const retried = session(3);
        retried.session.run_id = "r2";
        retried.session.message_start = 2;
        retried.session.messages = [
            {
                id: "u2",
                role: 1,
                content: "原提问",
                created_at: 2,
                status: 2,
                run_id: "",
                error: null,
                ret: 0,
                tool_calls: [],
                reasoning: [],
                replies: [],
            },
            { ...retried.session.messages[0], id: "m2", run_id: "r2" },
        ];
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: retried },
            client.pending("AgentChatReq")!,
        );
        expect(
            client.state.sessions.s1.session.messages.map((item) => item.id),
        ).toEqual(["u1", "m1", "u2", "m2"]);
        expect(client.state.sessions.s1.session.messages[1].status).toBe(4);
        expect(client.state.sessions.s1.session.run_id).toBe("r2");
        expect(client.state.drafts.s1).toBe("下一条草稿");
    });
    it("protects unconfirmed chat on host offline, ignores stale effect replies, and never replays chat on reconnect", () => {
        const client = new Client();
        client.login();
        client.command("project.select", { id: "演示" });
        client.command("chat.send", { target: "", text: "hello" });
        const chatEffectId = client.pending("AgentChatReq")!;
        client.command("$gateway", {
            kind: "status",
            status: "offline",
            message: "网关连接已断开",
        });
        expect(client.state.connection.status).toBe("retrying");
        expect(client.state.notice).toContain("未确认");
        expect(client.state.drafts[""]).toBe("hello");
        // 断线前在途请求的迟到回执被忽略。
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: session() },
            chatEffectId,
        );
        expect(client.state.sessions).toEqual({});
        // 宿主重连恢复 online 时仅拉取快照，不重放聊天发送。
        const reconnected = client.command("$gateway", {
            kind: "status",
            status: "online",
        });
        expect(reconnected.state.connection.status).toBe("restoring");
        expect(client.pending("AgentSnapshotReq")).toBeTruthy();
        expect(client.pending("AgentChatReq")).toBeUndefined();
    });
    it("rejects incomplete identities, stale send targets and invalid retry requests", () => {
        const client = new Client();
        const denied = client.command("$user", {
            url: `${origin}/agent`,
            username: "alice",
        });
        expect(denied.effects).toEqual([]);
        expect(client.state.error).toContain("登录信息");
        client.login([session(1, 2)]);
        client.command("chat.send", { target: "s1", text: "stale" });
        expect(client.state.error).toContain("切换");
        client.command("session.select", { id: "s1" });
        client.command("chat.retry");
        expect(client.state.error).toContain("重试");
    });
    it("auto-fetches preceding history page when a retryable failure sits alone after a page boundary", () => {
        const client = new Client();
        const failedOnly = session(2, 4);
        failedOnly.session.message_start = 1;
        failedOnly.session.messages = [
            {
                ...failedOnly.session.messages[0],
                error: { message: "temporary", retryable: true },
            },
        ];
        client.login([failedOnly]);
        client.open(failedOnly);
        const autoHistoryId = client.pending("AgentSessionHistoryReq")!;
        expect(autoHistoryId).toBeTruthy();
        expect(client.state.connection.pending[autoHistoryId].before).toBe(1);
        // 在上一页尚未返回时触发重试应提示正在加载原提问，而非误报找不到。
        client.command("chat.retry", { target: "s1", runId: "r1" });
        expect(client.state.error).toContain("正在加载原提问");
        const earlier = session(2, 2);
        earlier.session.message_start = 0;
        earlier.session.messages = [
            {
                id: "u0",
                role: 1,
                content: "跨页原提问",
                created_at: 1,
                status: 2,
                run_id: "",
                error: null,
                ret: 0,
                tool_calls: [],
                reasoning: [],
                replies: [],
            },
        ];
        client.history(earlier);
        expect(
            client.state.sessions.s1.session.messages.map((m) => m.id),
        ).toEqual(["u0", "m1"]);
        client.command("chat.retry", { target: "s1", runId: "r1" });
        expect(client.pending("AgentChatReq")).toBeTruthy();
    });
    it("reassembles paginated AgentSnapshotRes pages transparently and replays buffered notifications", () => {
        const client = new Client();
        client.connect();
        const s1 = session(1, 2);
        const s2 = session(1, 2);
        s2.session.id = "s2";
        const s2Updated = session(2, 2);
        s2Updated.session.id = "s2";
        s2Updated.session.title = "页间更新";

        // 第 1 页：仅返回项目与模型清单，携带下一页游标。
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    username: "alice",
                    user_id: "u1",
                    projects: [{ id: "project/p1", cloud_project: "演示" }],
                    chat_sessions: [],
                    models: [{ id: "model1", name: "模型一" }],
                    default_model_id: "model1",
                    next_cursor: "s:",
                },
            },
            client.pending("AgentSnapshotReq")!,
        );
        expect(client.state.connection.status).toBe("restoring");
        const page2Id = client.pending("AgentSnapshotReq")!;
        expect(page2Id).toBeTruthy();
        expect(client.state.connection.pending[page2Id].cursor).toBe("s:");

        // 翻页中途到达的通知先缓存，最后一页合齐后再重放。
        client.resource("AgentSessionUpdatedNtf", { chat_session: s2Updated });

        // 第 2 页：返回第一批会话。
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    username: "alice",
                    user_id: "u1",
                    projects: [{ id: "project/p2", cloud_project: "扩展项目" }],
                    chat_sessions: [
                        { ...s1, session: { ...s1.session, messages: [] } },
                    ],
                    models: [],
                    default_model_id: "",
                    next_cursor: "s:s1",
                },
            },
            page2Id,
        );
        const page3Id = client.pending("AgentSnapshotReq")!;
        expect(client.state.connection.pending[page3Id].cursor).toBe("s:s1");

        // 第 3 页（末页）：提交全量快照并回放页间通知。
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    username: "alice",
                    user_id: "u1",
                    projects: [],
                    chat_sessions: [
                        { ...s2, session: { ...s2.session, messages: [] } },
                    ],
                    models: [],
                    default_model_id: "",
                    next_cursor: "",
                },
            },
            page3Id,
        );
        expect(client.state.connection.status).toBe("online");
        expect(client.state.snapshotBuffer).toBeNull();
        expect(activeCloudProjects(client.state)).toEqual(["演示", "扩展项目"]);
        expect(Object.keys(client.state.sessions).sort()).toEqual(["s1", "s2"]);
        expect(client.state.sessions.s2.session.title).toBe("页间更新");
        expect(client.state.models).toEqual([
            {
                id: "model1",
                name: "模型一",
                image_input: false,
                web_search: false,
                context_window: 0,
                reasoning_efforts: [],
                provider_id: "",
                provider_name: "",
                model_id: "",
                fast_mode_supported: false,
            },
        ]);
    });

    it("prevents concurrent snapshot pagination chains when resync fires during model refresh", () => {
        const s1 = session(2, 2);
        const s2 = session(1, 2);
        s2.session.id = "s2";
        const client = new Client();
        client.login([s1, s2]);
        client.open(s1);
        client.command("draft.set", { target: "s1", text: "未发送草稿" });
        expect(client.state.selectedId).toBe("s1");
        expect(client.state.drafts.s1).toBe("未发送草稿");

        // 点击「刷新模型」发出快照第 1 页，尚未收到回复。
        client.command("models.refresh");
        const snapshotIds = () =>
            Object.entries(client.state.connection.pending)
                .filter(([, req]) => req.name === "AgentSnapshotReq")
                .map(([id]) => id);
        expect(snapshotIds()).toHaveLength(1);
        const page1Id = snapshotIds()[0];
        const chainId = client.state.connection.pending[page1Id].chain!;
        expect(chainId).toBeGreaterThan(0);

        // 第 1 页在途期间收到版本号断层通知触发 resync：应仅缓冲推送，不再起第二条快照链。
        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            run_id: "r1",
            message_id: "m_delta",
            revision: 5,
            delta: "增量",
        });
        expect(snapshotIds()).toEqual([page1Id]);
        expect(client.state.syncing).toBe(true);
        expect(client.state.buffered).toHaveLength(1);

        // 模拟极端交错：即便手动存在一条旧链的迟到分页，也会因 chain 不匹配被丢弃而不破坏新链。
        client.state.connection.pending["stale-chain"] = {
            name: "AgentSnapshotReq",
            target: "",
            text: "",
            draftVersion: client.state.draftVersion,
            cursor: "s:stale",
            page: 2,
            chain: chainId - 1,
        };

        // 第 1 页返回：携带模型、项目与 s1，并指向下一页。
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    username: "alice",
                    user_id: "u1",
                    projects: [{ id: "project/p1", cloud_project: "演示" }],
                    chat_sessions: [
                        { ...s1, session: { ...s1.session, messages: [] } },
                    ],
                    models: [{ id: "model1", name: "模型一" }],
                    default_model_id: "model1",
                    next_cursor: "s:s1",
                },
            },
            page1Id,
        );
        const page2Id = snapshotIds().find((id) => id !== "stale-chain")!;
        expect(client.state.connection.pending[page2Id].chain).toBe(chainId);

        // 旧链迟到末页到达：编号不匹配，直接丢弃，不清空当前篮子。
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    username: "alice",
                    user_id: "u1",
                    projects: [],
                    chat_sessions: [
                        { ...s2, session: { ...s2.session, messages: [] } },
                    ],
                    models: [],
                    default_model_id: "",
                    next_cursor: "",
                },
            },
            "stale-chain",
        );
        expect(client.state.snapshotBuffer?.chain).toBe(chainId);

        // 正常第 2 页（末页）到达：完整拼合模型、项目、全部会话，并保留选中会话与草稿。
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    username: "alice",
                    user_id: "u1",
                    projects: [],
                    chat_sessions: [
                        { ...s2, session: { ...s2.session, messages: [] } },
                    ],
                    models: [],
                    default_model_id: "",
                    next_cursor: "",
                },
            },
            page2Id,
        );
        expect(client.state.snapshotBuffer).toBeNull();
        expect(client.state.syncing).toBe(false);
        expect(Object.keys(client.state.sessions).sort()).toEqual(["s1", "s2"]);
        expect(activeCloudProjects(client.state)).toEqual(["演示"]);
        expect(client.state.models).toEqual([
            {
                id: "model1",
                name: "模型一",
                image_input: false,
                web_search: false,
                context_window: 0,
                reasoning_efforts: [],
                provider_id: "",
                provider_name: "",
                model_id: "",
                fast_mode_supported: false,
            },
        ]);
        expect(client.state.selectedId).toBe("s1");
        expect(client.state.drafts.s1).toBe("未发送草稿");
    });

    it("separates rate-limit routing error (ret=5) from unavailable and allows manual reconnect without notification", () => {
        const client = new Client();
        client.connect();
        // 1. 在途请求超限 (ret=5) 不得误判为应用已下线。
        const firstId = client.pending("AgentSnapshotReq")!;
        client.routingError(firstId, 5, "在途请求过多");
        expect(client.state.connection.status).toBe("error");
        expect(client.state.error).toContain("在途请求过多");

        // 2. 应用真正下线进入 unavailable 后，无需等待 AppCenterChangedNtf，手动 connection.reconnect 可直接恢复。
        client.command("connection.reconnect");
        const secondId = client.pending("AgentSnapshotReq")!;
        client.routingError(secondId, 4, "应用服务已下线");
        expect(client.state.connection.status).toBe("unavailable");

        client.command("connection.reconnect");
        expect(client.state.connection.status).toBe("restoring");
        const thirdId = client.pending("AgentSnapshotReq")!;
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot() },
            thirdId,
        );
        expect(client.state.connection.status).toBe("online");
    });

    it("enforces the 20,000 UTF-8 byte message limit without splitting grapheme clusters", () => {
        const client = new Client();
        client.login([]);
        client.command("project.select", { id: "演示", draftVersion: 0 });

        // 7,000 个汉字在 UTF-16 里只有 7,000 长度，但 UTF-8 占 21,000 字节，必须被拦截。
        const encoder = new TextEncoder();
        for (const sample of ["", "abc", "éα", "汉字", "🚀", "👨‍👩‍👧‍👦", "\ud800"]) {
            expect(utf8ByteLength(sample)).toBe(encoder.encode(sample).length);
        }
        const overLimitChinese = "汉".repeat(7_000);
        expect(overLimitChinese.length).toBe(7_000);
        expect(utf8ByteLength(overLimitChinese)).toBe(21_000);
        client.command("draft.set", { target: "", text: overLimitChinese });
        expect(client.state.error).toContain("20000 字节");
        expect(client.state.drafts[""]).toBe("");
        client.command("error.dismiss");
        client.command("chat.send", { target: "", text: overLimitChinese });
        expect(client.state.error).toContain("20000 字节");
        expect(client.pending("AgentChatReq")).toBeUndefined();

        // 截断工具应严格落在 20,000 字节以内，且不把多码点 emoji 切成半截。
        const family = "👨‍👩‍👧‍👦";
        const clampedChinese = clampUtf8Bytes(
            overLimitChinese,
            DEFAULT_MAX_MESSAGE_BYTES,
        );
        expect(utf8ByteLength(clampedChinese)).toBeLessThanOrEqual(
            DEFAULT_MAX_MESSAGE_BYTES,
        );
        expect(clampedChinese.length).toBe(6_666);

        const clampedEmoji = clampUtf8Bytes(
            `${"a".repeat(19_990)}${family}`,
            DEFAULT_MAX_MESSAGE_BYTES,
        );
        expect(utf8ByteLength(clampedEmoji)).toBe(19_990);
        expect(clampedEmoji.endsWith("a")).toBe(true);

        client.command("draft.set", { target: "", text: clampedChinese });
        expect(client.state.drafts[""]).toBe(clampedChinese);
    });

    it("adopts server-provided max_message_length from single and paginated snapshots", () => {
        const client = new Client();
        client.connect();
        const page1Id = client.pending("AgentSnapshotReq")!;
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    ...client.snapshot(),
                    max_message_length: 120,
                    next_cursor: "s:p2",
                },
            },
            page1Id,
        );
        const page2Id = client.pending("AgentSnapshotReq")!;
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    user_id: "u1",
                    username: "alice",
                    projects: [],
                    chat_sessions: [],
                    models: [],
                    default_model_id: "",
                    permission_model_id: "",
                    max_message_length: 0,
                    next_cursor: "",
                },
            },
            page2Id,
        );
        expect(resolveMaxMessageBytes(client.state)).toBe(120);
        expect(messageBytesWarningThreshold(120)).toBe(111);

        client.command("project.select", { id: "演示", draftVersion: 0 });
        client.command("draft.set", { target: "", text: "汉".repeat(41) });
        expect(client.state.error).toContain("120 字节");
        client.command("error.dismiss");

        const valid = "汉".repeat(40);
        client.command("draft.set", { target: "", text: valid });
        expect(client.state.drafts[""]).toBe(valid);
        client.command("chat.send", { target: "", text: "汉".repeat(41) });
        expect(client.state.error).toContain("120 字节");
        expect(client.pending("AgentChatReq")).toBeUndefined();

        // Switching accounts/gateways resets maxMessageLength back to default before next snapshot.
        client.command("$user", {
            url: "http://127.0.0.1:28787",
            username: "bob",
            userId: "u2",
        });
        expect(resolveMaxMessageBytes(client.state)).toBe(20_000);
    });

    it("preserves ChatMessage.compactions across AgentSessionUpdatedNtf updates", () => {
        const s1 = session(1, 2);
        const client = new Client();
        client.login([s1]);
        client.open(s1);

        const running = session(2, 1);
        running.session.messages[0].compactions = [
            {
                position: 1,
                status: "running",
                before_tokens: 105000,
                after_tokens: 0,
            },
        ];
        client.resource("AgentSessionUpdatedNtf", { chat_session: running });
        expect(
            client.state.sessions.s1.session.messages[0].compactions,
        ).toEqual([
            {
                position: 1,
                status: "running",
                before_tokens: 105000,
                after_tokens: 0,
            },
        ]);

        const completed = session(3, 1);
        completed.session.messages[0].compactions = [
            {
                position: 1,
                status: "completed",
                before_tokens: 105000,
                after_tokens: 28000,
            },
        ];
        client.resource("AgentSessionUpdatedNtf", { chat_session: completed });
        expect(
            client.state.sessions.s1.session.messages[0].compactions,
        ).toEqual([
            {
                position: 1,
                status: "completed",
                before_tokens: 105000,
                after_tokens: 28000,
            },
        ]);

        // 轮中压缩后继续收到增量文本、思考块与工具更新，compactions 须保持完好。
        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            run_id: "r1",
            position: 2,
            delta: "继续回复",
            revision: 4,
        });
        client.resource("AgentReasoningDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 5,
            block: {
                id: "think-1",
                run_id: "r1",
                model_id: "model1",
                text: "分析中",
                status: "completed",
                position: 3,
            },
        });
        client.resource("AgentToolUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 6,
            tool: {
                id: "call-1",
                name: "read_file",
                arguments: "{}",
                status: "completed",
                permission_reason: "",
                output: "ok",
                truncated: false,
                changed_files: [],
                error: "",
                process_id: "",
                run_id: "r1",
                working_directory: "/workspace",
                position: 4,
            },
        });
        const liveMsg = client.state.sessions.s1.session.messages[0];
        expect(liveMsg.content).toBe("继续回复");
        expect(liveMsg.compactions).toEqual([
            {
                position: 1,
                status: "completed",
                before_tokens: 105000,
                after_tokens: 28000,
            },
        ]);

        // 历史翻页响应同样保留 compactions。
        const page = session(6, 2);
        page.session.message_start = 0;
        page.session.messages[0].compactions = [
            {
                position: 1,
                status: "completed",
                before_tokens: 105000,
                after_tokens: 28000,
            },
        ];
        client.command("session.history", { id: "s1", before: 0 });
        const histId = client.pending("AgentSessionHistoryReq")!;
        client.resource(
            "AgentSessionHistoryRes",
            { ret: 1, chat_session: page },
            histId,
        );
        expect(
            client.state.sessions.s1.session.messages[0].compactions,
        ).toEqual([
            {
                position: 1,
                status: "completed",
                before_tokens: 105000,
                after_tokens: 28000,
            },
        ]);
    });

    it("submits ask_user answers, rejects stale or duplicate submissions, and recovers pending_question on reconnect", () => {
        const client = new Client();
        const waiting = session(2, 1);
        waiting.session.pending_question = {
            run_id: "r1",
            call_id: "call-q1",
            questions: [
                {
                    id: "q1",
                    question: "请选择方案",
                    multi_select: false,
                    options: [
                        { label: "方案 A", description: "推荐" },
                        { label: "方案 B", description: "" },
                    ],
                },
            ],
        };
        client.login([waiting]);
        client.open(waiting);
        expect(client.state.sessions.s1.session.pending_question?.call_id).toBe(
            "call-q1",
        );

        // 等答期间禁止发送 steer。
        client.command("chat.send", { target: "s1", text: "插话" });
        expect(client.state.error).toContain("先回答");

        // 错配的 callId 被拒绝。
        client.command("question.answer", {
            target: "s1",
            runId: "r1",
            callId: "stale-call",
            answers: [
                { question_id: "q1", selected: ["方案 A"], other_text: "" },
            ],
        });
        expect(client.state.error).toContain("提问状态已变化");

        // 正常提交回答并防止重复提交。
        const submitted = client.command("question.answer", {
            target: "s1",
            runId: "r1",
            callId: "call-q1",
            answers: [
                {
                    question_id: "q1",
                    selected: ["方案 A"],
                    other_text: "补充要求",
                },
            ],
        });
        const wire = submitted.effects?.find(
            (effect) => effect.kind === "gateway.request",
        );
        expect((wire?.input as { data: string }).data).toBe(
            encodeBody(
                "AgentQuestionAnswerReq",
                {
                    session_id: "s1",
                    run_id: "r1",
                    call_id: "call-q1",
                    answers: [
                        {
                            question_id: "q1",
                            selected: ["方案 A"],
                            other_text: "补充要求",
                        },
                    ],
                },
                "agent",
            ),
        );
        const reqId = client.pending("AgentQuestionAnswerReq")!;
        client.command("question.answer", {
            target: "s1",
            runId: "r1",
            callId: "call-q1",
            answers: [
                { question_id: "q1", selected: ["方案 A"], other_text: "" },
            ],
        });
        expect(client.state.error).toContain("正在提交");

        // 收到成功响应后清空 pending_question。
        const answered = session(3, 1);
        answered.session.pending_question = null;
        client.resource(
            "AgentQuestionAnswerRes",
            { ret: 1, chat_session: answered },
            reqId,
        );
        expect(client.state.sessions.s1.session.pending_question).toBeNull();

        // 断线重连后从快照自动恢复未答问题与待注入插话。
        const recovered = session(4, 1);
        recovered.session.pending_question = waiting.session.pending_question;
        recovered.session.pending_steers = [
            { id: "st-1", text: "补充约束", created_at: 1000, position: 0 },
        ];
        client.command("$gateway", { kind: "status", status: "offline" });
        client.command("$gateway", { kind: "status", status: "online" });
        client.restore([recovered]);
        client.history(recovered);
        expect(client.state.sessions.s1.session.pending_question?.call_id).toBe(
            "call-q1",
        );
        expect(client.state.sessions.s1.session.pending_steers).toHaveLength(1);
    });

    it("queues mid-run steers, protects concurrent drafts, and enforces queue limit and cancel guards", () => {
        const client = new Client();
        const running = session(1, 1);
        client.login([running]);
        client.open(running);

        // 运行中不允许 retry，但允许发送 steer。
        client.command("chat.retry", { target: "s1", runId: "r1" });
        expect(client.state.error).toContain("当前任务结束");

        client.command("draft.set", { target: "s1", text: "第一条插话" });
        client.command("chat.send", { target: "s1", text: "第一条插话" });
        const reqId = client.pending("AgentChatReq")!;
        // 发送在途期间修改草稿，响应返回时不得覆盖新草稿。
        client.command("draft.set", { target: "s1", text: "第二条草稿" });
        const withSteer = session(2, 1);
        withSteer.session.pending_steers = [
            {
                id: "st-1",
                text: "第一条插话",
                created_at: 1000,
                position: 0,
            },
        ];
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: withSteer },
            reqId,
        );
        expect(client.state.drafts.s1).toBe("第二条草稿");
        expect(client.state.sessions.s1.session.pending_steers).toEqual([
            {
                id: "st-1",
                text: "第一条插话",
                created_at: 1000,
                position: 0,
            },
        ]);

        // 达到 5 条上限后禁止继续排队。
        const full = session(3, 1);
        full.session.pending_steers = Array.from({ length: 5 }, (_, index) => ({
            id: `st-${index + 1}`,
            text: `插话 ${index + 1}`,
            created_at: 1000 + index,
            position: 0,
        }));
        client.resource("AgentSessionUpdatedNtf", { chat_session: full });
        client.command("chat.send", { target: "s1", text: "第六条" });
        expect(client.state.error).toContain("上限");

        // 取消中同样禁止发送 steer。
        const cancelling = session(4, 1);
        cancelling.session.cancelling = true;
        cancelling.session.pending_steers = [];
        client.resource("AgentSessionUpdatedNtf", { chat_session: cancelling });
        client.command("chat.send", { target: "s1", text: "取消中插话" });
        expect(client.state.error).toContain("正在停止");
    });

    it("sends attachments, rejects attachments on mid-run steer or text-only models, and preserves image-only attachments on retry", () => {
        const client = new Client();
        client.connect();
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    ...client.snapshot(),
                    models: [
                        { id: "vision", name: "视觉", image_input: true },
                        { id: "text", name: "纯文本", image_input: false },
                    ],
                    default_model_id: "vision",
                },
            },
            client.pending("AgentSnapshotReq")!,
        );
        client.command("project.select", { id: "演示" });

        const imgAttachment = {
            name: "shot.jpg",
            mime_type: "image/jpeg",
            size_bytes: 2048,
            kind: "image",
            path: ".skynet-attachments/0123456789abcdef0123456789abcdef-shot.jpg",
        };
        const fileAttachment = {
            name: "notes.txt",
            mime_type: "application/octet-stream",
            size_bytes: 512,
            kind: "file",
            path: ".skynet-attachments/fedcba9876543210fedcba9876543210-notes.txt",
        };

        // 1. 纯图片无文字新会话发送：成功编码 attachment_paths
        const sent = client.command("chat.send", {
            target: "",
            text: "",
            attachments: [imgAttachment, fileAttachment],
        });
        expect(client.state.error).toBe("");
        const wireEffect = sent.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect(wireEffect).toBeTruthy();
        expect((wireEffect!.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "",
                    text: "",
                    model_id: "vision",
                    attachment_paths: [imgAttachment.path, fileAttachment.path],
                    cloud_project: "演示",
                    project_id: "project/demo",
                },
                "agent",
            ),
        );

        // 2. 服务端接受后 chatAcceptedSeq 递增；假设该轮随后失败且可重试
        const failedChat: ChatSession = {
            model_id: "vision",
            permission_model_id: "",
            cloud_project: "演示",
            session: {
                id: "s-att",
                title: "图片：shot.jpg",
                revision: 2,
                updated_at: 100,
                run_id: "",
                cancelling: false,
                messages: [
                    {
                        id: "u-img",
                        role: 1,
                        content: "",
                        created_at: 100,
                        status: 2,
                        run_id: "",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                        attachments: [imgAttachment],
                    },
                    {
                        id: "a-fail",
                        role: 2,
                        content: "",
                        created_at: 101,
                        status: 4,
                        run_id: "run-fail",
                        error: { message: "上游超时", retryable: true },
                        ret: 2,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                ],
            },
        };
        const seqBefore = client.state.chatAcceptedSeq ?? 0;
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: failedChat },
            client.pending("AgentChatReq")!,
        );
        expect(client.state.chatAcceptedSeq).toBe(seqBefore + 1);
        client.history(failedChat);

        // 3. 纯图无文字失败轮次支持 chat.retry，且完整保留原 attachment_paths
        const retried = client.command("chat.retry", {
            target: "s-att",
            runId: "run-fail",
        });
        expect(client.state.error).toBe("");
        const retryEffect = retried.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect((retryEffect!.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "s-att",
                    text: "",
                    model_id: "vision",
                    attachment_paths: [imgAttachment.path],
                },
                "agent",
            ),
        );

        // 4. 运行中插话携带附件必须明确报错拒绝
        const runningChat: ChatSession = {
            ...failedChat,
            session: {
                ...failedChat.session,
                revision: 3,
                run_id: "run-live",
            },
        };
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: runningChat },
            client.pending("AgentChatReq")!,
        );
        client.command("chat.send", {
            target: "s-att",
            text: "插话带图",
            attachments: [imgAttachment],
        });
        expect(client.state.error).toContain("插话暂不支持");

        // 5. 切到纯文本模型后禁止发送图片附件
        const textOnlySession: ChatSession = {
            ...failedChat,
            model_id: "text",
            session: {
                ...failedChat.session,
                revision: 4,
                run_id: "",
            },
        };
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: textOnlySession,
        });
        client.command("chat.send", {
            target: "s-att",
            text: "发图",
            attachments: [imgAttachment],
        });
        expect(client.state.error).toContain("不支持图片输入");
    });

    it("manages reasoning effort preferences, cross-model alignment, and live context usage updates", () => {
        const client = new Client();
        client.connect();
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    ...client.snapshot([]),
                    models: [
                        {
                            id: "full",
                            name: "全档",
                            context_window: 100000,
                            reasoning_efforts: [
                                "low",
                                "medium",
                                "high",
                                "xhigh",
                                "max",
                            ],
                        },
                        {
                            id: "pair",
                            name: "两档",
                            context_window: 200000,
                            reasoning_efforts: ["low", "high"],
                        },
                        {
                            id: "plain",
                            name: "普通",
                            context_window: 64000,
                            reasoning_efforts: [],
                        },
                    ],
                    default_model_id: "full",
                    default_reasoning_effort: "medium",
                    default_context_window: 128000,
                },
            },
            client.pending("AgentSnapshotReq")!,
        );
        expect(client.state.defaultReasoningEffort).toBe("medium");
        expect(client.state.defaultContextWindow).toBe(128000);

        // 1. 新会话调节思考深度为 max，幂等重发不新建请求
        const toMax = client.command("model.select", {
            id: "full",
            reasoningEffort: "max",
        });
        expect(toMax.effects?.length).toBe(1);
        expect(
            client.command("model.select", {
                id: "full",
                reasoningEffort: "max",
            }).effects,
        ).toEqual([]);
        client.resource(
            "AgentPreferenceSetRes",
            { ret: 1, model_id: "full", reasoning_effort: "max" },
            client.pending("AgentPreferenceSetReq")!,
        );
        expect(client.state.defaultReasoningEffort).toBe("max");

        // 2. 切到仅支持 low/high 的模型自动对齐到 high；无变化重选幂等跳过
        client.command("model.select", { id: "pair" });
        const prefReq = client.pending("AgentPreferenceSetReq")!;
        expect(prefReq).toBeTruthy();
        client.resource(
            "AgentPreferenceSetRes",
            { ret: 1, model_id: "pair", reasoning_effort: "high" },
            prefReq,
        );
        expect(client.state.defaultModelId).toBe("pair");
        expect(client.state.defaultReasoningEffort).toBe("high");
        expect(
            client.command("model.select", {
                id: "pair",
                reasoningEffort: "high",
            }).effects,
        ).toEqual([]);

        // 3. 在仅支持 low/high 的模型上请求不支持的 max 被拒绝
        client.command("model.select", {
            id: "pair",
            reasoningEffort: "max",
        });
        expect(client.state.error).toContain("不支持该思考深度");

        // 4. 首发新会话自动携带当前默认思考深度
        client.command("project.select", { id: "演示" });
        const sent = client.command("chat.send", { target: "", text: "开始" });
        const sendEffect = sent.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect((sendEffect!.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "",
                    text: "开始",
                    model_id: "pair",
                    reasoning_effort: "high",
                    cloud_project: "演示",
                    project_id: "project/demo",
                },
                "agent",
            ),
        );
        const liveSession: ChatSession = {
            ...session(1, 1),
            model_id: "pair",
            reasoning_effort: "high",
            context_tokens: 40000,
            context_compaction_tokens: 170000,
            context_window: 200000,
        };
        liveSession.session.id = "s-live";
        liveSession.session.run_id = "run-1";
        liveSession.session.messages = [
            {
                id: "m-assistant",
                role: 2,
                content: "",
                created_at: 1,
                status: 1,
                run_id: "run-1",
                error: null,
                ret: 1,
                tool_calls: [],
                reasoning: [],
                replies: [],
            },
        ];
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: liveSession },
            client.pending("AgentChatReq")!,
        );
        // 清理首发后的历史请求再推送工具更新
        client.resource(
            "AgentSessionHistoryRes",
            { ret: 1, chat_session: liveSession },
            client.pending("AgentSessionHistoryReq")!,
        );

        // 5. AgentToolUpdatedNtf 顺路实时更新会话 context_tokens
        client.resource("AgentToolUpdatedNtf", {
            session_id: "s-live",
            message_id: "m-assistant",
            revision: 2,
            context_tokens: 140000,
            tool: {
                id: "call-1",
                name: "read_file",
                arguments: "{}",
                status: "running",
                permission_reason: "",
                output: "",
                truncated: false,
                changed_files: [],
                error: "",
                process_id: "",
                run_id: "run-1",
                working_directory: "",
                position: 1,
            },
        });
        expect(client.state.sessions["s-live"].context_tokens).toBe(140000);

        // 6. 已有会话切换为不支持思考的模型，请求自动携带空思考深度
        client.command("model.select", { id: "plain" });
        const sessReq = client.pending("AgentSessionModelSetReq")!;
        client.resource(
            "AgentSessionModelSetRes",
            {
                ret: 1,
                chat_session: {
                    ...liveSession,
                    model_id: "plain",
                    reasoning_effort: "",
                    context_window: 64000,
                    context_compaction_tokens: 44800,
                    session: { ...liveSession.session, revision: 3 },
                },
            },
            sessReq,
        );
        expect(client.state.sessions["s-live"].model_id).toBe("plain");
        expect(client.state.sessions["s-live"].reasoning_effort).toBe("");
        expect(client.state.sessions["s-live"].context_compaction_tokens).toBe(
            44800,
        );
    });

    it("propagates transient status_notice and replaces rolled-back partial streaming output cleanly", () => {
        const client = new Client();
        const chat = session(1, 1);
        client.login([chat]);
        client.open(chat);

        // 1. 收到半截流式正文与思考块
        client.resource("AgentReasoningDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 2,
            block: {
                id: "r1:main:1:rs_1",
                run_id: "r1",
                model_id: "model1",
                text: "半截思考",
                status: "streaming",
                position: 1,
            },
        });
        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            run_id: "r1",
            delta: "半截回答",
            position: 2,
            revision: 3,
        });
        expect(client.state.sessions.s1.session.messages[0].content).toBe(
            "半截回答",
        );
        expect(
            client.state.sessions.s1.session.messages[0].reasoning,
        ).toHaveLength(1);

        // 2. 服务端触发第 2 类断线撤回并推送带 status_notice 的更高版本快照
        const rolledBack = session(4, 1);
        rolledBack.session.status_notice =
            "连接中断，第 1 次重试中（2 秒后重试，可随时停止）";
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: rolledBack,
        });
        expect(client.state.sessions.s1.session.revision).toBe(4);
        expect(client.state.sessions.s1.session.status_notice).toBe(
            "连接中断，第 1 次重试中（2 秒后重试，可随时停止）",
        );
        expect(client.state.sessions.s1.session.messages[0].content).toBe("");
        expect(client.state.sessions.s1.session.messages[0].replies).toEqual(
            [],
        );
        expect(client.state.sessions.s1.session.messages[0].reasoning).toEqual(
            [],
        );

        // 3. 重试成功恢复首字后清空 status_notice 并正常接收新正文，不拼接旧半截内容
        const cleared = session(5, 1);
        cleared.session.status_notice = "";
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: cleared,
        });
        expect(client.state.sessions.s1.session.status_notice).toBe("");

        client.resource("AgentMessageDeltaNtf", {
            session_id: "s1",
            message_id: "m1",
            run_id: "r1",
            delta: "完整新回答",
            position: 3,
            revision: 6,
        });
        expect(client.state.sessions.s1.session.messages[0].content).toBe(
            "完整新回答",
        );
    });

    it("supports session rename, pinning, and out-of-order safe session content search", () => {
        const client = new Client();
        const chat = session(1, 2);
        client.login([chat]);
        client.open(chat);

        // 1. 重命名会话 -> 发送 AgentSessionUpdateReq 并回写 title 与 title_locked
        client.command("session.update", {
            session_id: "s1",
            title: "手工锁定标题",
        });
        const renameReq = client.pending("AgentSessionUpdateReq")!;
        expect(renameReq).toBeTruthy();
        const renamed = session(2, 2);
        renamed.session.title = "手工锁定标题";
        renamed.session.title_locked = true;
        client.resource(
            "AgentSessionUpdateRes",
            { ret: 1, chat_session: renamed },
            renameReq,
        );
        expect(client.state.sessions.s1.session.title).toBe("手工锁定标题");
        expect(client.state.sessions.s1.session.title_locked).toBe(true);

        // 2. 置顶会话 -> 更新 pinned 状态
        client.command("session.update", {
            session_id: "s1",
            pinned: true,
        });
        const pinReq = client.pending("AgentSessionUpdateReq")!;
        const pinned = {
            ...renamed,
            session: { ...renamed.session, revision: 3, pinned: true },
        };
        client.resource(
            "AgentSessionUpdateRes",
            { ret: 1, chat_session: pinned },
            pinReq,
        );
        expect(client.state.sessions.s1.session.pinned).toBe(true);

        // 3. 正文搜索支持乱序响应丢弃：先发旧查询再发新查询，旧响应迟到不覆盖新查询结果
        client.command("session.search", { query: "旧关键词", limit: 10 });
        const firstSearch = client.pending("AgentSessionSearchReq")!;
        client.command("session.search", { query: "新关键词", limit: 10 });
        const secondSearch = Object.entries(
            client.state.connection.pending,
        ).find(
            ([id, req]) =>
                req.name === "AgentSessionSearchReq" && id !== firstSearch,
        )?.[0]!;
        expect(secondSearch).toBeTruthy();

        client.resource(
            "AgentSessionSearchRes",
            {
                ret: 1,
                hits: [
                    {
                        session_id: "s1",
                        title: "手工锁定标题",
                        cloud_project: "演示",
                        snippet: "命中新关键词",
                        matched_at: 2000,
                    },
                ],
            },
            secondSearch,
        );
        expect(client.state.sessionSearch?.status).toBe("ready");
        expect(client.state.sessionSearch?.hits).toHaveLength(1);
        expect(client.state.sessionSearch?.hits[0].snippet).toBe(
            "命中新关键词",
        );

        // 迟到的旧搜索响应被丢弃
        client.resource(
            "AgentSessionSearchRes",
            {
                ret: 1,
                hits: [
                    {
                        session_id: "s1",
                        title: "旧结果",
                        cloud_project: "演示",
                        snippet: "不应覆盖",
                        matched_at: 1000,
                    },
                ],
            },
            firstSearch,
        );
        expect(client.state.sessionSearch?.hits[0].snippet).toBe(
            "命中新关键词",
        );

        // 清空查询直接重置为空闲态
        client.command("session.search", { query: "" });
        expect(client.state.sessionSearch?.status).toBe("idle");
        expect(client.state.sessionSearch?.hits).toEqual([]);
    });

    it("syncs SessionState.plan updates and clears finished plan on next turn", () => {
        const client = new Client();
        const chat = session(1, 1);
        client.login([chat]);
        client.open(chat);

        const withPlan = session(2, 1);
        withPlan.session.plan = [
            { title: "阅读源码", status: "done" },
            { title: "实现功能", status: "in_progress" },
            { title: "补充测试", status: "pending" },
        ];
        client.resource("AgentSessionUpdatedNtf", { chat_session: withPlan });
        expect(client.state.sessions.s1.session.plan).toHaveLength(3);
        expect(client.state.sessions.s1.session.plan?.[1]).toEqual({
            title: "实现功能",
            status: "in_progress",
        });

        const cleared = session(3, 1);
        cleared.session.plan = [];
        client.resource("AgentSessionUpdatedNtf", { chat_session: cleared });
        expect(client.state.sessions.s1.session.plan ?? []).toEqual([]);
    });

    it("loads Token usage summary with scope/range staleness protection and preserves per-message usage", () => {
        const client = new Client();
        const chat = session(1, 2);
        chat.session.messages[0].usage = {
            input_tokens: 2400,
            cached_tokens: 1800,
            output_tokens: 320,
            requests: 2,
        };
        client.login([chat]);
        client.open(chat);
        expect(client.state.sessions.s1.session.messages[0].usage).toEqual({
            input_tokens: 2400,
            cached_tokens: 1800,
            output_tokens: 320,
            requests: 2,
        });

        // 先以管理员身份加载模型配置，再查 me/7d 与 all/30d，迟到的 me/7d 响应不得覆盖 all/30d
        client.command("model_provider.load");
        client.resource(
            "AgentModelProviderGetRes",
            {
                ret: 1,
                model_provider: {
                    revision: "rev-admin",
                    default_model_id: "p1/m1",
                    providers: [],
                },
            },
            client.pending("AgentModelProviderGetReq")!,
        );
        client.command("usage.load", { scope: "me", range: "7d" });
        const firstReq = client.pending("AgentUsageSummaryReq")!;
        client.command("usage.load", { scope: "all", range: "30d" });
        const secondReq = Object.entries(client.state.connection.pending).find(
            ([id, req]) =>
                req.name === "AgentUsageSummaryReq" && id !== firstReq,
        )?.[0]!;
        expect(secondReq).toBeTruthy();

        client.resource(
            "AgentUsageSummaryRes",
            {
                ret: 1,
                total: {
                    input_tokens: 9000,
                    cached_tokens: 4500,
                    output_tokens: 1000,
                    requests: 5,
                },
                by_model: [
                    {
                        key: "p1/m1",
                        label: "p1/m1",
                        usage: {
                            input_tokens: 9000,
                            cached_tokens: 4500,
                            output_tokens: 1000,
                            requests: 5,
                        },
                    },
                ],
                by_purpose: [
                    {
                        key: "ai_review",
                        label: "AI 审查",
                        usage: {
                            input_tokens: 3000,
                            cached_tokens: 1000,
                            output_tokens: 300,
                            requests: 1,
                        },
                    },
                ],
                by_user: [
                    {
                        user_id: "u1",
                        username: "alice",
                        usage: {
                            input_tokens: 9000,
                            cached_tokens: 4500,
                            output_tokens: 1000,
                            requests: 5,
                        },
                    },
                ],
            },
            secondReq,
        );
        expect(client.state.usageStats?.status).toBe("ready");
        expect(client.state.usageStats?.total?.input_tokens).toBe(9000);
        expect(client.state.usageStats?.by_user[0]?.username).toBe("alice");

        // 迟到的旧视角响应被忽略
        client.resource(
            "AgentUsageSummaryRes",
            {
                ret: 1,
                total: {
                    input_tokens: 100,
                    cached_tokens: 0,
                    output_tokens: 10,
                    requests: 1,
                },
                by_model: [],
                by_purpose: [],
                by_user: [],
            },
            firstReq,
        );
        expect(client.state.usageStats?.total?.input_tokens).toBe(9000);

        // 失权/权限变化：立即清除全站用量、管理员报错以及所有管理员在途请求，迟到响应不得回填
        client.state.cloudStorage.policy = {
            limit_mib: 5120,
            default_limit_mib: 5120,
            overridden: false,
        };
        client.command("usage.load", { scope: "all", range: "7d" });
        const inFlightAllUsage = client.pending("AgentUsageSummaryReq")!;
        client.command("model_provider.fetchModels", {
            provider_id: "p1",
            api_mode: "openai_responses",
            base_url: "https://api.example.com/v1",
        });
        const inFlightFetchModels = client.pending(
            "AgentModelProviderFetchModelsReq",
        )!;
        client.command("storage.limit.set", { limit_mib: 2048 });
        const inFlightPolicySet = client.pending("AgentStoragePolicySetReq")!;
        client.state.cloudStorage.adminError = "保存配额失败";
        expect(inFlightAllUsage).toBeTruthy();
        expect(inFlightFetchModels).toBeTruthy();
        expect(inFlightPolicySet).toBeTruthy();

        client.resource("UserManagementChangedNtf", {});
        expect(client.state.usageStats?.scope).toBe("me");
        expect(client.state.usageStats?.total).toBeNull();
        expect(client.state.usageStats?.by_user).toEqual([]);
        expect(client.state.usageStats?.by_model).toEqual([]);
        expect(client.state.usageStats?.by_purpose).toEqual([]);
        expect(client.state.cloudStorage.adminError).toBe("");
        expect(
            client.state.connection.pending[inFlightAllUsage],
        ).toBeUndefined();
        expect(
            client.state.connection.pending[inFlightFetchModels],
        ).toBeUndefined();
        expect(
            client.state.connection.pending[inFlightPolicySet],
        ).toBeUndefined();

        // 迟到的旧全站成功与管理员失败响应均被彻底忽略
        client.resource(
            "AgentUsageSummaryRes",
            {
                ret: 1,
                total: {
                    input_tokens: 99999,
                    cached_tokens: 0,
                    output_tokens: 1,
                    requests: 1,
                },
                by_user: [
                    {
                        user_id: "u2",
                        username: "bob",
                        usage: {
                            input_tokens: 99999,
                            cached_tokens: 0,
                            output_tokens: 1,
                            requests: 1,
                        },
                    },
                ],
            },
            inFlightAllUsage,
        );
        expect(client.state.usageStats?.total).toBeNull();
        expect(client.state.usageStats?.by_user).toEqual([]);
        client.resource(
            "AgentStoragePolicySetRes",
            { ret: 2, error: { message: "迟到管理员错误" } },
            inFlightPolicySet,
        );
        expect(client.state.cloudStorage.adminError).toBe("");

        // 失权后非管理员尝试直接请求 scope=all 被客户端拒绝
        client.resource(
            "AgentModelProviderGetRes",
            { ret: 1 },
            client.pending("AgentModelProviderGetReq")!,
        );
        client.command("usage.load", { scope: "all", range: "7d" });
        expect(client.state.error).toContain("管理员权限");
        expect(client.pending("AgentUsageSummaryReq")).toBeUndefined();

        // 重新授权后可重新查询全站用量，若后续刷新返回空配置或失败也会再次清除全站状态
        client.command("model_provider.load");
        client.resource(
            "AgentModelProviderGetRes",
            {
                ret: 1,
                model_provider: {
                    revision: "rev-admin-2",
                    default_model_id: "p1/m1",
                    providers: [],
                },
            },
            client.pending("AgentModelProviderGetReq")!,
        );
        client.command("usage.load", { scope: "all", range: "7d" });
        expect(client.pending("AgentUsageSummaryReq")).toBeTruthy();
        client.command("model_provider.load");
        client.resource(
            "AgentModelProviderGetRes",
            { ret: 1 },
            client.pending("AgentModelProviderGetReq")!,
        );
        expect(client.state.usageStats?.scope).toBe("me");
        expect(client.pending("AgentUsageSummaryReq")).toBeUndefined();
    });

    it("supports session fork, edit-resend (branch & first-turn new session), regenerate, and pending steer edit/cancel", () => {
        const client = new Client();
        const chat: ChatSession = {
            ...session(1, 2),
            session: {
                ...session(1, 2).session,
                message_start: 0,
                messages: [
                    {
                        id: "u1",
                        role: 1,
                        content: "第一轮提问",
                        created_at: 1000,
                        status: 2,
                        run_id: "",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                        attachments: [
                            {
                                name: "spec.txt",
                                mime_type: "text/plain",
                                size_bytes: 12,
                                kind: "file",
                                path: ".skynet-attachments/att-1-spec.txt",
                            },
                        ],
                    },
                    {
                        id: "a1",
                        role: 2,
                        content: "第一轮答复",
                        created_at: 1100,
                        status: 2,
                        run_id: "r1",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                    {
                        id: "u2",
                        role: 1,
                        content: "第二轮提问",
                        created_at: 2000,
                        status: 2,
                        run_id: "",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                    {
                        id: "a2",
                        role: 2,
                        content: "第二轮答复",
                        created_at: 2100,
                        status: 2,
                        run_id: "r2",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                ],
            },
        };
        client.login([chat]);
        client.open(chat);

        // 1. 普通从此分叉 (mode = after) -> 自动选中新分支并拉历史
        client.command("session.fork", {
            session_id: "s1",
            anchor_message_id: "a1",
            mode: "after",
        });
        const forkReqId = client.pending("AgentSessionForkReq")!;
        expect(forkReqId).toBeTruthy();
        const forkedSnap: ChatSession = {
            ...session(2, 2),
            session: {
                ...session(2, 2).session,
                id: "s-fork-1",
                title: "会话（分支）",
                forked_from: {
                    session_id: "s1",
                    title: "会话",
                    message_id: "a1",
                },
            },
        };
        client.resource(
            "AgentSessionForkRes",
            { ret: 1, chat_session: forkedSnap },
            forkReqId,
        );
        expect(client.state.selectedId).toBe("s-fork-1");
        expect(client.state.sessions["s-fork-1"].session.forked_from).toEqual({
            session_id: "s1",
            title: "会话",
            message_id: "a1",
        });
        expect(client.pending("AgentSessionHistoryReq")).toBeTruthy();
        client.resource(
            "AgentSessionHistoryRes",
            { ret: 1, chat_session: forkedSnap },
            client.pending("AgentSessionHistoryReq")!,
        );

        // 切回 s1
        client.open(chat);

        // 2. 编辑并重发第 2 轮 -> 原地发送 AgentSessionRewindReq (mode="edit")，不创建新分支
        client.command("message.edit_resend", {
            session_id: "s1",
            message_id: "u2",
            text: "修改后的第二轮提问",
        });
        expect(client.pending("AgentSessionForkReq")).toBeUndefined();
        const editRewindId = client.pending("AgentSessionRewindReq")!;
        expect(editRewindId).toBeTruthy();
        const rewoundEdit: ChatSession = {
            ...chat,
            session: {
                ...chat.session,
                revision: 3,
                message_start: 2,
                messages: [
                    {
                        id: "u2-new",
                        role: 1,
                        content: "修改后的第二轮提问",
                        created_at: 3000,
                        status: 2,
                        run_id: "",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                    {
                        id: "a2-new",
                        role: 2,
                        content: "",
                        created_at: 3001,
                        status: 1,
                        run_id: "r3",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                ],
                run_id: "r3",
            },
        };
        // 先收到截断后通知，再收到 RewindRes
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...chat,
                session: {
                    ...chat.session,
                    revision: 2,
                    message_start: 0,
                    messages: chat.session.messages.slice(0, 2),
                    run_id: "",
                },
            },
        });
        client.resource(
            "AgentSessionRewindRes",
            { ret: 1, chat_session: rewoundEdit },
            editRewindId,
        );
        expect(client.state.selectedId).toBe("s1");
        expect(client.state.sessions.s1.session.messages).toHaveLength(4);
        expect(client.state.sessions.s1.session.messages[2].content).toBe(
            "修改后的第二轮提问",
        );

        // 结束 r3 后测试第 1 轮重新生成 -> 原地发送 AgentSessionRewindReq (mode="regenerate")，丢弃全部后续
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...rewoundEdit,
                session: {
                    ...rewoundEdit.session,
                    revision: 4,
                    run_id: "",
                    messages: [
                        rewoundEdit.session.messages[0],
                        {
                            ...rewoundEdit.session.messages[1],
                            status: 2,
                            content: "新答复",
                        },
                    ],
                },
            },
        });
        client.command("message.regenerate", {
            session_id: "s1",
            message_id: "a1",
        });
        expect(client.pending("AgentSessionForkReq")).toBeUndefined();
        const regenRewindId = client.pending("AgentSessionRewindReq")!;
        expect(regenRewindId).toBeTruthy();
        const regenRunning: ChatSession = {
            ...chat,
            session: {
                ...chat.session,
                revision: 6,
                message_start: 0,
                run_id: "run-live",
                messages: [
                    chat.session.messages[0],
                    {
                        id: "a1-regen",
                        role: 2,
                        content: "",
                        created_at: 4000,
                        status: 1,
                        run_id: "run-live",
                        error: null,
                        ret: 0,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                ],
                pending_steers: [],
            },
        };
        client.resource(
            "AgentSessionRewindRes",
            { ret: 1, chat_session: regenRunning },
            regenRewindId,
        );
        expect(client.state.selectedId).toBe("s1");
        expect(client.state.sessions.s1.session.messages).toHaveLength(2);
        expect(client.state.sessions.s1.session.run_id).toBe("run-live");

        // 3. 运行中排队插话编辑与撤回
        const running: ChatSession = {
            ...regenRunning,
            session: {
                ...regenRunning.session,
                revision: 7,
                pending_steers: [
                    {
                        id: "st-1",
                        text: "旧插话",
                        created_at: 3000,
                        position: 0,
                    },
                ],
            },
        };
        client.resource("AgentSessionUpdatedNtf", { chat_session: running });
        client.command("steer.edit", {
            session_id: "s1",
            run_id: "run-live",
            steer_id: "st-1",
            text: "新插话",
        });
        const steerEditReq = client.pending("AgentSteerEditReq")!;
        expect(steerEditReq).toBeTruthy();
        const editedSession: ChatSession = {
            ...running,
            session: {
                ...running.session,
                revision: 8,
                pending_steers: [
                    {
                        id: "st-1",
                        text: "新插话",
                        created_at: 3000,
                        position: 0,
                    },
                ],
            },
        };
        client.resource(
            "AgentSteerEditRes",
            { ret: 1, chat_session: editedSession },
            steerEditReq,
        );
        expect(client.state.sessions.s1.session.pending_steers?.[0].text).toBe(
            "新插话",
        );

        client.command("steer.cancel", {
            session_id: "s1",
            run_id: "run-live",
            steer_id: "st-1",
        });
        const steerCancelReq = client.pending("AgentSteerCancelReq")!;
        expect(steerCancelReq).toBeTruthy();
        const cancelledSession: ChatSession = {
            ...editedSession,
            session: {
                ...editedSession.session,
                revision: 9,
                pending_steers: [],
            },
        };
        client.resource(
            "AgentSteerCancelRes",
            { ret: 1, chat_session: cancelledSession },
            steerCancelReq,
        );
        expect(client.state.sessions.s1.session.pending_steers ?? []).toEqual(
            [],
        );
    });

    it("dispatches AgentWorkspaceRollbackReq with expected_tree_id, blocks invalid/running peer, and tracks filesRefreshSeq & unconfirmed outcomes", () => {
        const s1 = session(1, 2);
        s1.cloud_project = "项目A";
        const s2 = session(2, 1);
        s2.session.id = "s2";
        s2.cloud_project = "项目A";
        s2.session.run_id = "run-peer";
        const treeId = "a".repeat(40);
        const client = new Client();
        client.login([s1, s2]);
        client.open(s1);

        // 1. 同项目有会话运行中时拦截
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1",
            expected_tree_id: treeId,
        });
        expect(client.state.error).toContain("当前项目有任务正在执行");
        expect(client.pending("AgentWorkspaceRollbackReq")).toBeUndefined();

        const idleS2: ChatSession = {
            ...s2,
            session: { ...s2.session, revision: 3, run_id: "" },
        };
        client.resource("AgentSessionUpdatedNtf", { chat_session: idleS2 });

        // 2. 缺少或非法 expected_tree_id 被客户端直接拦截
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1",
            expected_tree_id: "HEAD",
        });
        expect(client.state.error).toContain("预览凭据");
        expect(client.pending("AgentWorkspaceRollbackReq")).toBeUndefined();

        // 3. 合法请求携带 expected_tree_id，成功后递增 filesRefreshSeq 并记录 lastRollback
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1",
            expected_tree_id: treeId,
        });
        const reqId = client.pending("AgentWorkspaceRollbackReq");
        expect(reqId).toBeTruthy();
        const sentEffect = client.last.effects?.find((e) => e.id === reqId);
        const expectedEncoded = encodeBody(
            "AgentWorkspaceRollbackReq",
            {
                session_id: "s1",
                checkpoint_id: "cp-1",
                expected_tree_id: treeId,
            },
            "agent",
        );
        expect((sentEffect?.input as { data?: string })?.data).toBe(
            expectedEncoded,
        );

        const nextS1: ChatSession = {
            ...s1,
            session: { ...s1.session, revision: 2 },
        };
        client.resource(
            "AgentWorkspaceRollbackRes",
            {
                ret: 1,
                chat_session: nextS1,
                backup_checkpoint_id: "bak-1",
                restored_count: 2,
                deleted_count: 1,
            },
            reqId,
        );
        expect(client.state.lastRollback).toMatchObject({
            sessionId: "s1",
            checkpointId: "cp-1",
            backupCheckpointId: "bak-1",
            restoredCount: 2,
            deletedCount: 1,
        });
        expect(client.state.filesRefreshSeq).toBe(1);
        expect(client.state.lastRollbackError).toBeUndefined();

        // 4. 磁盘已回滚但落库未确认：返回 chat_session(只读) 与 backup_checkpoint_id，同步递增 filesRefreshSeq
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1",
            expected_tree_id: treeId,
        });
        const unconfirmedReqId = client.pending("AgentWorkspaceRollbackReq");
        expect(unconfirmedReqId).toBeTruthy();
        const readOnlyS1: ChatSession = {
            ...nextS1,
            read_only: true,
            recovery_notice: "数据库写入未确认",
            session: { ...nextS1.session, revision: 3 },
        };
        client.resource(
            "AgentWorkspaceRollbackRes",
            {
                ret: 2,
                error: { message: "回滚已应用但落库未确认" },
                chat_session: readOnlyS1,
                backup_checkpoint_id: "bak-unconfirmed-1",
                restored_count: 2,
                deleted_count: 1,
            },
            unconfirmedReqId,
        );
        expect(client.state.sessions.s1.read_only).toBe(true);
        expect(client.state.filesRefreshSeq).toBe(2);
        expect(client.state.lastRollbackError).toMatchObject({
            sessionId: "s1",
            checkpointId: "cp-1",
            backupCheckpointId: "bak-unconfirmed-1",
            partialOrUnconfirmed: true,
        });
        // 落库未确认返回只读会话后，自动发一次轻量 AgentSessionHistoryReq(before=0) 触发服务端 Store.reload 恢复权威态
        const reloadHistoryReqId = client.pending("AgentSessionHistoryReq")!;
        expect(reloadHistoryReqId).toBeTruthy();
        expect(client.pending("AgentSnapshotReq")).toBeUndefined();
        const healedS1: ChatSession = {
            ...nextS1,
            read_only: false,
            recovery_notice: "",
            session: { ...nextS1.session, revision: 4 },
        };
        client.resource(
            "AgentSessionHistoryRes",
            { ret: 1, chat_session: healedS1 },
            reloadHistoryReqId,
        );
        expect(client.state.sessions.s1.read_only).toBe(false);
        expect(client.state.filesRefreshSeq).toBe(2);
        expect(client.state.lastRollbackError?.backupCheckpointId).toBe(
            "bak-unconfirmed-1",
        );

        // 4b. 回滚部分完成（即使响应仅携带 backup_checkpoint_id 未携带 chat_session）也必须刷新文件与改动页
        const partialS1: ChatSession = {
            ...nextS1,
            read_only: false,
            session: { ...nextS1.session, revision: 5 },
        };
        client.resource("AgentSessionUpdatedNtf", { chat_session: partialS1 });
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1",
            expected_tree_id: treeId,
        });
        const partialReqId = client.pending("AgentWorkspaceRollbackReq")!;
        expect(partialReqId).toBeTruthy();
        client.resource(
            "AgentWorkspaceRollbackRes",
            {
                ret: 2,
                error: { message: "回滚被未备份文件冲突阻止或执行中断" },
                backup_checkpoint_id: "bak-partial-only-1",
            },
            partialReqId,
        );
        expect(client.state.filesRefreshSeq).toBe(3);
        expect(client.state.lastRollbackError).toMatchObject({
            sessionId: "s1",
            checkpointId: "cp-1",
            backupCheckpointId: "bak-partial-only-1",
            partialOrUnconfirmed: true,
        });

        // 4c. 网关报错（RoutingError，如回滚途中 Agent 重启）：按“结果未确认”处理并同步快照后再刷新文件
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-2",
            expected_tree_id: treeId,
        });
        const routingErrReqId = client.pending("AgentWorkspaceRollbackReq")!;
        expect(routingErrReqId).toBeTruthy();
        client.routingError(routingErrReqId, 4, "应用服务已下线");
        expect(client.pending("AgentWorkspaceRollbackReq")).toBeUndefined();
        expect(client.state.pendingRollbackFilesRefresh).toBe(true);
        expect(client.state.filesRefreshSeq).toBe(3);
        expect(client.state.notice).toContain("回滚结果尚未确认");
        expect(client.state.lastRollbackError?.partialOrUnconfirmed).toBe(true);
        const routingSnapId = client.pending("AgentSnapshotReq")!;
        expect(routingSnapId).toBeTruthy();
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot([partialS1, idleS2]) },
            routingSnapId,
        );
        expect(client.state.pendingRollbackFilesRefresh).toBe(false);
        expect(client.state.filesRefreshSeq).toBe(4);

        // 5. 网关超时/传输失败：先发 AgentSnapshotReq，不提前递增 filesRefreshSeq；等快照返回后再递增，且绝不自动重发回滚
        const writableS1: ChatSession = {
            ...nextS1,
            read_only: false,
            session: { ...nextS1.session, revision: 6 },
        };
        client.resource("AgentSessionUpdatedNtf", { chat_session: writableS1 });
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-2",
            expected_tree_id: treeId,
        });
        const timeoutReqId = client.pending("AgentWorkspaceRollbackReq")!;
        expect(timeoutReqId).toBeTruthy();
        client.effect(timeoutReqId, undefined, "gateway request timeout");
        expect(client.pending("AgentWorkspaceRollbackReq")).toBeUndefined();
        expect(client.state.pendingRollbackFilesRefresh).toBe(true);
        expect(client.state.filesRefreshSeq).toBe(4);
        expect(client.state.notice).toContain("回滚结果尚未确认");
        expect(client.state.lastRollbackError?.partialOrUnconfirmed).toBe(true);

        const snapReqId = client.pending("AgentSnapshotReq");
        expect(snapReqId).toBeTruthy();
        // 5b. 若回滚总耗时超 30 秒，补发的快照也超时：页面保持 online 不进入 error，发 timer.wait 延迟重试，成功后刷新文件
        client.effect(snapReqId!, undefined, "gateway request timeout");
        expect(client.state.connection.status).toBe("online");
        expect(client.state.syncing).toBe(true);
        expect(client.state.pendingRollbackFilesRefresh).toBe(true);
        expect(client.state.filesRefreshSeq).toBe(4);
        const timerId = client.pending("RollbackResyncTimer")!;
        expect(timerId).toBeTruthy();
        expect(
            (client.last.effects ?? []).some(
                (eff) =>
                    eff.id === timerId &&
                    eff.kind === "timer.wait" &&
                    eff.input.key === "rollback-resync",
            ),
        ).toBe(true);
        // 定时器触发：重发 AgentSnapshotReq；再次返回 RoutingError(非 ret=4) 也保持 online 并继续重试
        client.effect(timerId, {});
        const retrySnapId1 = client.pending("AgentSnapshotReq")!;
        expect(retrySnapId1).toBeTruthy();
        client.routingError(retrySnapId1, 2, "网关等待后端超时");
        expect(client.state.connection.status).toBe("online");
        expect(client.state.syncing).toBe(true);
        const timerId2 = client.pending("RollbackResyncTimer")!;
        expect(timerId2).toBeTruthy();
        client.effect(timerId2, {});
        const retrySnapId2 = client.pending("AgentSnapshotReq")!;
        expect(retrySnapId2).toBeTruthy();
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot([writableS1, idleS2]) },
            retrySnapId2,
        );
        expect(client.state.connection.status).toBe("online");
        expect(client.state.syncing).toBe(false);
        expect(client.state.pendingRollbackFilesRefresh).toBe(false);
        expect(client.state.filesRefreshSeq).toBe(5);

        // 5c. 回滚超时瞬间若已有另一个 AgentSnapshotReq 在途，也必须将其标记为 rollbackResync，防止其超时把页面打进 error
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-2",
            expected_tree_id: treeId,
        });
        const rbWithPreSnapId = client.pending("AgentWorkspaceRollbackReq")!;
        expect(rbWithPreSnapId).toBeTruthy();
        // 触发一个普通在途快照请求（如目录变更通知引发刷新）
        client.resource("AgentProjectsChangedNtf", {});
        const existingSnapId = client.pending("AgentSnapshotReq")!;
        expect(existingSnapId).toBeTruthy();
        // 此时回滚超时：复用在途快照并为其补标 rollbackResync
        client.effect(rbWithPreSnapId, undefined, "gateway request timeout");
        expect(
            client.state.connection.pending[existingSnapId]?.rollbackResync,
        ).toBe(true);
        // 该在途快照随后超时：页面仍保持 online 并排程延迟重试，不会掉进 error
        client.effect(existingSnapId, undefined, "gateway request timeout");
        expect(client.state.connection.status).toBe("online");
        expect(client.state.syncing).toBe(true);
        const timerAfterExisting = client.pending("RollbackResyncTimer")!;
        expect(timerAfterExisting).toBeTruthy();
        client.effect(timerAfterExisting, {});
        const recoveredSnapId = client.pending("AgentSnapshotReq")!;
        expect(recoveredSnapId).toBeTruthy();
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot([writableS1, idleS2]) },
            recoveredSnapId,
        );
        expect(client.state.connection.status).toBe("online");
        expect(client.state.syncing).toBe(false);
        expect(client.state.filesRefreshSeq).toBe(6);

        // 6. 断连/重启时仍在途的回滚：标未确认并记住 pendingRollbackFilesRefresh，不自动重发
        client.open(writableS1);
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-3",
            expected_tree_id: treeId,
        });
        expect(client.pending("AgentWorkspaceRollbackReq")).toBeTruthy();
        const restarted = startAgent(client.state);
        expect(restarted.state.pendingRollbackFilesRefresh).toBe(true);
        expect(restarted.state.notice).toContain("上次回滚结果尚未确认");
        expect(Object.keys(restarted.state.connection.pending)).toEqual([]);
    });

    it("handles AgentSessionRewindReq same-revision out-of-order updates, stale history pagination drop, streaming pagination, timeout notice, and cross-device search hit invalidation", () => {
        const makeMsg = (id: string, role: 1 | 2, content: string) => ({
            id,
            role,
            content,
            created_at: 1,
            status: 2,
            run_id: "",
            error: null,
            ret: 0,
            tool_calls: [],
            reasoning: [],
            replies: [],
        });
        const s1: ChatSession = {
            ...session(5, 2),
            session: {
                ...session(5, 2).session,
                id: "s1",
                revision: 5,
                message_start: 2,
                messages: [
                    makeMsg("u2", 1, "旧问题2"),
                    makeMsg("a2", 2, "旧回答2"),
                    makeMsg("u3", 1, "旧问题3"),
                    makeMsg("a3", 2, "旧回答3"),
                ],
            },
        };
        const s2: ChatSession = {
            ...session(3, 2),
            session: { ...session(3, 2).session, id: "s2", revision: 3 },
        };
        const client = new Client();
        client.login([s1, s2]);
        client.open(s1);

        // 1. 先加载搜索结果，命中 s1 和 s2
        client.command("session.search", { query: "旧问题" });
        const searchReqId = client.pending("AgentSessionSearchReq")!;
        client.resource(
            "AgentSessionSearchRes",
            {
                ret: 1,
                hits: [
                    {
                        session_id: "s1",
                        title: "测试",
                        cloud_project: "演示",
                        snippet: "旧问题2",
                        matched_at: 100,
                    },
                    {
                        session_id: "s2",
                        title: "测试2",
                        cloud_project: "演示",
                        snippet: "旧问题",
                        matched_at: 90,
                    },
                ],
            },
            searchReqId,
        );
        expect(client.state.sessionSearch?.hits).toHaveLength(2);

        // 2. 登录后尚未收到过消息的后台会话 s2 若被跨端重发，首次更新保守失效一次搜索（每会话最多 1 次）；建立签名后正常推进与空摘要均不再误伤
        const prevInvalidSeq = client.state.searchInvalidationSeq ?? 0;
        // 首次收到 s2 带消息更新（无旧尾部签名）：保守作废 s2 的旧搜索命中并记录尾部签名
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: {
                    ...s2.session,
                    revision: 4,
                    message_start: 0,
                    messages: [
                        makeMsg("s2-u1", 1, "后台问题1"),
                        makeMsg("s2-a1", 2, "后台回答1"),
                    ],
                },
            },
        });
        expect(client.state.searchInvalidationSeq).toBe(prevInvalidSeq + 1);
        expect(
            client.state.sessionSearch?.hits.map((h) => h.session_id),
        ).toEqual(["s1"]);

        // 重新搜索得到 s1 与 s2 命中，随后连续流式更新、追加新轮次与空摘要更新均不再失效搜索
        client.command("session.search", { query: "旧问题" });
        const searchReqId2 = client.pending("AgentSessionSearchReq")!;
        client.resource(
            "AgentSessionSearchRes",
            {
                ret: 1,
                hits: [
                    {
                        session_id: "s1",
                        title: "测试",
                        cloud_project: "演示",
                        snippet: "旧问题2",
                        matched_at: 100,
                    },
                    {
                        session_id: "s2",
                        title: "测试2",
                        cloud_project: "演示",
                        snippet: "后台问题1",
                        matched_at: 95,
                    },
                ],
            },
            searchReqId2,
        );
        const seqAfterBaseline = client.state.searchInvalidationSeq ?? 0;
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: {
                    ...s2.session,
                    revision: 5,
                    message_start: 0,
                    messages: [
                        makeMsg("s2-u1", 1, "后台问题1"),
                        makeMsg("s2-a1", 2, "后台回答1-流式追加"),
                    ],
                },
            },
        });
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: {
                    ...s2.session,
                    revision: 6,
                    message_start: 1,
                    messages: [
                        makeMsg("s2-a1", 2, "后台回答1-完成"),
                        makeMsg("s2-u2", 1, "后台问题2"),
                    ],
                },
            },
        });
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: { ...s2.session, revision: 7, messages: [] },
            },
        });
        expect(client.state.searchInvalidationSeq ?? 0).toBe(seqAfterBaseline);
        expect(
            client.state.sessionSearch?.hits.map((h) => h.session_id),
        ).toEqual(["s1", "s2"]);

        // 模拟跨端重发 s2（消息总数从 3 缩减为 2）：失效 s2 的搜索命中，保留 s1
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: {
                    ...s2.session,
                    revision: 8,
                    message_start: 0,
                    messages: [
                        makeMsg("s2-u1", 1, "后台问题1"),
                        makeMsg("s2-u2-new", 1, "重发问题2"),
                    ],
                },
            },
        });
        expect(
            client.state.sessionSearch?.hits.map((h) => h.session_id),
        ).toEqual(["s1"]);
        expect(client.state.searchInvalidationSeq).toBe(seqAfterBaseline + 1);

        // 3. 在途向上翻页期间，发起编辑重发；UpdatedNtf(rev 10) 先于 RewindRes(rev 10) 到达
        client.command("history.load", { target: "s1" });
        const oldPageReq = client.pending("AgentSessionHistoryReq")!;
        expect(oldPageReq).toBeTruthy();

        client.command("message.edit_resend", {
            session_id: "s1",
            message_id: "u2",
            text: "新问题2",
        });
        const rewindReqId = client.pending("AgentSessionRewindReq")!;
        expect(rewindReqId).toBeTruthy();

        const rewoundSnap: ChatSession = {
            ...s1,
            session: {
                ...s1.session,
                revision: 10,
                run_id: "r-new",
                message_start: 2,
                messages: [
                    makeMsg("u2-new", 1, "新问题2"),
                    { ...makeMsg("a2-new", 2, ""), status: 1, run_id: "r-new" },
                ],
            },
        };
        // UpdatedNtf 先到：丢弃旧分页请求 oldPageReq，失效 s1 搜索命中，并自动发新 history(before=2)
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: rewoundSnap,
        });
        expect(client.state.connection.pending[oldPageReq]).toBeUndefined();
        expect(client.state.sessionSearch?.hits).toEqual([]);
        const freshPageReq = client.pending("AgentSessionHistoryReq")!;
        expect(freshPageReq).toBeTruthy();
        expect(freshPageReq).not.toBe(oldPageReq);

        // 新分页先返回，补全 [u1, a1]
        client.resource(
            "AgentSessionHistoryRes",
            {
                ret: 1,
                chat_session: {
                    ...rewoundSnap,
                    session: {
                        ...rewoundSnap.session,
                        message_start: 0,
                        messages: [
                            makeMsg("u1", 1, "问题1"),
                            makeMsg("a1", 2, "回答1"),
                        ],
                    },
                },
            },
            freshPageReq,
        );
        expect(client.state.sessions.s1.session.message_start).toBe(0);
        expect(
            client.state.sessions.s1.session.messages.map((m) => m.id),
        ).toEqual(["u1", "a1", "u2-new", "a2-new"]);

        // 随后同 revision=10 的 RewindRes 到达：幂等保留已补全的 [u1, a1, u2-new, a2-new] 且不重拉分页
        client.resource(
            "AgentSessionRewindRes",
            { ret: 1, chat_session: rewoundSnap },
            rewindReqId,
        );
        expect(client.state.sessions.s1.session.message_start).toBe(0);
        expect(
            client.state.sessions.s1.session.messages.map((m) => m.id),
        ).toEqual(["u1", "a1", "u2-new", "a2-new"]);
        expect(client.pending("AgentSessionHistoryReq")).toBeUndefined();

        // 迟到的旧分页 oldPageReq 已被清除，到达时静默忽略
        client.resource(
            "AgentSessionHistoryRes",
            {
                ret: 1,
                chat_session: {
                    ...s1,
                    session: {
                        ...s1.session,
                        message_start: 0,
                        messages: [
                            makeMsg("stale-u1", 1, "过期"),
                            makeMsg("stale-a1", 2, "过期"),
                        ],
                    },
                },
            },
            oldPageReq,
        );
        expect(client.state.sessions.s1.session.messages[0].id).toBe("u1");

        // 4. 流式递增 revision 时不误伤正常向上翻页
        const streamTail: ChatSession = {
            ...rewoundSnap,
            session: {
                ...rewoundSnap.session,
                revision: 11,
                message_start: 2,
                messages: [
                    makeMsg("u2-new", 1, "新问题2"),
                    {
                        ...makeMsg("a2-new", 2, "流式内容"),
                        status: 1,
                        run_id: "r-new",
                    },
                ],
            },
        };
        // 模拟会话当前只有 message_start=2，发起向上翻页，流式推进 revision=12 后分页仍正常合并
        client.state.sessions.s1 = {
            ...streamTail,
            session: { ...streamTail.session },
        };
        client.command("history.load", { target: "s1" });
        const streamPageReq = client.pending("AgentSessionHistoryReq")!;
        expect(streamPageReq).toBeTruthy();
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...streamTail,
                session: {
                    ...streamTail.session,
                    revision: 12,
                    messages: [
                        makeMsg("u2-new", 1, "新问题2"),
                        {
                            ...makeMsg("a2-new", 2, "流式内容更多"),
                            status: 1,
                            run_id: "r-new",
                        },
                    ],
                },
            },
        });
        expect(client.state.connection.pending[streamPageReq]).toBeTruthy();
        client.resource(
            "AgentSessionHistoryRes",
            {
                ret: 1,
                chat_session: {
                    ...streamTail,
                    session: {
                        ...streamTail.session,
                        revision: 12,
                        message_start: 0,
                        messages: [
                            makeMsg("u1", 1, "问题1"),
                            makeMsg("a1", 2, "回答1"),
                        ],
                    },
                },
            },
            streamPageReq,
        );
        expect(client.state.sessions.s1.session.message_start).toBe(0);
        expect(
            client.state.sessions.s1.session.messages.map((m) => m.id),
        ).toEqual(["u1", "a1", "u2-new", "a2-new"]);

        // 5. AgentSessionRewindReq 超时与重启均提示未确认且绝不自动重发
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...streamTail,
                session: {
                    ...streamTail.session,
                    revision: 13,
                    run_id: "",
                    messages: [
                        makeMsg("u2-new", 1, "新问题2"),
                        makeMsg("a2-new", 2, "完成"),
                    ],
                },
            },
        });
        client.command("message.edit_resend", {
            session_id: "s1",
            message_id: "u2-new",
            text: "超时测试",
        });
        const timeoutRewindReq = client.pending("AgentSessionRewindReq")!;
        client.effect(timeoutRewindReq, undefined, "timeout");
        expect(client.state.notice).toContain("重发结果尚未确认");
        expect(client.pending("AgentSessionRewindReq")).toBeUndefined();

        // 网关报错（RoutingError，如重发途中 Agent 重启）：同样按“结果未确认”处理且不自动重发
        client.command("message.edit_resend", {
            session_id: "s1",
            message_id: "u2-new",
            text: "网关报错测试",
        });
        const routingRewindReq = client.pending("AgentSessionRewindReq")!;
        expect(routingRewindReq).toBeTruthy();
        client.routingError(routingRewindReq, 4, "应用服务已下线");
        expect(client.state.notice).toContain("重发结果尚未确认");
        expect(client.state.error).toContain("应用服务已下线");
        expect(client.pending("AgentSessionRewindReq")).toBeUndefined();

        client.command("message.edit_resend", {
            session_id: "s1",
            message_id: "u2-new",
            text: "重启测试",
        });
        expect(client.pending("AgentSessionRewindReq")).toBeTruthy();
        const afterRestart = startAgent(client.state);
        expect(afterRestart.state.notice).toContain("上次重发的结果未确认");
        expect(Object.keys(afterRestart.state.connection.pending)).toEqual([]);
    });

    it("reduces AgentTaskUpdatedNtf, tracks active_tasks & waiting_summary, dispatches AgentTaskCancelReq, and round-trips subagent_model_id / max_concurrent_requests", () => {
        const s1 = session(1, 1);
        const client = new Client();
        client.login([s1]);
        client.open(s1);

        // 1. 增量推送运行中任务 + waiting_summary
        client.resource("AgentTaskUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 2,
            waiting_summary: "等待 1 个任务 · 可随时插话",
            task: {
                id: "sub-1-aaaa1111",
                kind: "subagent",
                title: "分析调度器",
                status: "running",
                turn_count: 1,
                output_path: ".skynet-tasks/s1/sub-1-aaaa1111-t1.md",
                summary: "",
                resumable: false,
                created_at: 1700000001000,
                finished_at: 0,
                position: 2,
                run_id: "r1",
            },
        });
        expect(client.state.sessions.s1.session.revision).toBe(2);
        expect(client.state.sessions.s1.session.messages[0].tasks).toHaveLength(
            1,
        );
        expect(activeTasks(client.state.sessions.s1)).toHaveLength(1);
        expect(waitingSummary(client.state.sessions.s1)).toBe(
            "等待 1 个任务 · 可随时插话",
        );

        // 2. 非法 task_id 被拒绝，合法单任务取消发 AgentTaskCancelReq 且防重复
        client.command("task.cancel", {
            session_id: "s1",
            run_id: "r1",
            task_id: "../bad",
        });
        expect(client.state.error).toContain("无效的任务标识");
        expect(client.pending("AgentTaskCancelReq")).toBeUndefined();

        client.command("task.cancel", {
            session_id: "s1",
            run_id: "r1",
            task_id: "sub-1-aaaa1111",
        });
        const cancelReq = client.pending("AgentTaskCancelReq");
        expect(cancelReq).toBeTruthy();
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            true,
        );
        // 服务端受理取消返回后仍维持取消中状态，防止重复点击，直至收到终态推送
        client.resource("AgentTaskCancelRes", { ret: 1 }, cancelReq);
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            true,
        );
        client.command("task.cancel", {
            session_id: "s1",
            run_id: "r1",
            task_id: "sub-1-aaaa1111",
        });
        expect(client.pending("AgentTaskCancelReq")).toBeUndefined();

        // 3. 任务终态推送：卡片更新且移出 active_tasks，清除取消中状态，清空 waiting_summary
        client.resource("AgentTaskUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 3,
            waiting_summary: "",
            task: {
                id: "sub-1-aaaa1111",
                kind: "subagent",
                title: "分析调度器",
                status: "completed",
                turn_count: 1,
                output_path: ".skynet-tasks/s1/sub-1-aaaa1111-t1.md",
                summary: "分析完成",
                resumable: true,
                created_at: 1700000001000,
                finished_at: 1700000004500,
                position: 2,
                run_id: "r1",
            },
        });
        expect(
            client.state.sessions.s1.session.messages[0].tasks?.[0].status,
        ).toBe("completed");
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            false,
        );
        expect(activeTasks(client.state.sessions.s1)).toHaveLength(0);
        expect(waitingSummary(client.state.sessions.s1)).toBe("");

        // 3b. 同轮追问（turn_count=2）保留两张独立卡片，不覆盖第 1 轮报告入口
        client.resource("AgentTaskUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 4,
            waiting_summary: "等待 1 个任务 · 可随时插话",
            task: {
                id: "sub-1-aaaa1111",
                kind: "subagent",
                title: "分析调度器（追问）",
                status: "running",
                turn_count: 2,
                output_path: "",
                summary: "",
                resumable: false,
                created_at: 1700000005000,
                finished_at: 0,
                position: 4,
                run_id: "r1",
            },
        });
        expect(client.state.sessions.s1.session.messages[0].tasks).toHaveLength(
            2,
        );
        expect(
            client.state.sessions.s1.session.messages[0].tasks?.[0].turn_count,
        ).toBe(1);
        expect(
            client.state.sessions.s1.session.messages[0].tasks?.[1].turn_count,
        ).toBe(2);

        // 3b-2. 客户端取消态绑定 (runId, turnCount)：第 2 轮取消请求发出后，第 2 轮终态先到、追问第 3 轮开启，
        //       随后迟到的第 2 轮 AgentTaskCancelRes 绝不得让第 3 轮误亮“正在取消”
        client.command("task.cancel", {
            session_id: "s1",
            run_id: "r1",
            task_id: "sub-1-aaaa1111",
        });
        const lateTurn2CancelReq = client.pending("AgentTaskCancelReq")!;
        expect(lateTurn2CancelReq).toBeTruthy();
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            true,
        );
        // 第 2 轮终态先到 -> 立即灭掉“正在取消”
        client.resource("AgentTaskUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 5,
            waiting_summary: "",
            task: {
                id: "sub-1-aaaa1111",
                kind: "subagent",
                title: "分析调度器（追问）",
                status: "completed",
                turn_count: 2,
                output_path: ".skynet-tasks/s1/sub-1-aaaa1111-t2.md",
                summary: "第2轮完成",
                resumable: true,
                created_at: 1700000005000,
                finished_at: 1700000005500,
                position: 4,
                run_id: "r1",
            },
        });
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            false,
        );
        // 同主 Run 内立刻追问进入第 3 轮 -> 在途的第 2 轮取消请求不得污染第 3 轮
        client.resource("AgentTaskUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 6,
            waiting_summary: "等待 1 个任务 · 可随时插话",
            task: {
                id: "sub-1-aaaa1111",
                kind: "subagent",
                title: "分析调度器（再追问）",
                status: "running",
                turn_count: 3,
                output_path: "",
                summary: "",
                resumable: false,
                created_at: 1700000005600,
                finished_at: 0,
                position: 5,
                run_id: "r1",
            },
        });
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            false,
        );
        // 第 2 轮的 AgentTaskCancelRes 迟到 -> 仍不误亮第 3 轮的“正在取消”
        client.resource("AgentTaskCancelRes", { ret: 1 }, lateTurn2CancelReq);
        expect(isCancellingTask(client.state, "s1", "sub-1-aaaa1111")).toBe(
            false,
        );

        // 3c. run_id 错配的任务推送触发 resync，不静默污染卡片
        client.resource("AgentTaskUpdatedNtf", {
            session_id: "s1",
            message_id: "m1",
            revision: 7,
            waiting_summary: "",
            task: {
                id: "sub-1-aaaa1111",
                kind: "subagent",
                title: "过期轮次任务",
                status: "failed",
                turn_count: 3,
                output_path: "",
                summary: "",
                resumable: false,
                created_at: 1700000006000,
                finished_at: 1700000007000,
                position: 5,
                run_id: "r-stale",
            },
        });
        expect(client.state.syncing).toBe(true);
        expect(client.pending("AgentSnapshotReq")).toBeTruthy();

        // 4. 管理员模型配置透传 subagent_model_id、monitor_model_id、monitor_reasoning_effort 与 max_concurrent_requests
        client.command("model_provider.load");
        const getReq = client.pending("AgentModelProviderGetReq")!;
        client.resource(
            "AgentModelProviderGetRes",
            {
                ret: 1,
                model_provider: {
                    revision: "rev-sub",
                    providers: [
                        {
                            id: "p1",
                            name: "P1",
                            api_mode: "openai_responses",
                            base_url: "https://api.example.com/v1",
                            api_key_configured: true,
                            reasoning_efforts: ["low", "high"],
                            models: [
                                { id: "m1", name: "主模型" },
                                { id: "m2", name: "小模型" },
                            ],
                        },
                    ],
                    default_model_id: "p1/m1",
                    permission_model_id: "",
                    subagent_model_id: "p1/m2",
                    monitor_model_id: "p1/m2",
                    monitor_reasoning_effort: "low",
                    max_concurrent_requests: 6,
                },
            },
            getReq,
        );
        expect(client.state.modelProvider.settings?.subagent_model_id).toBe(
            "p1/m2",
        );
        expect(client.state.modelProvider.settings?.monitor_model_id).toBe(
            "p1/m2",
        );
        expect(
            client.state.modelProvider.settings?.monitor_reasoning_effort,
        ).toBe("low");
        expect(
            client.state.modelProvider.settings?.max_concurrent_requests,
        ).toBe(6);

        const setPayload = {
            revision: "rev-sub",
            providers: [
                {
                    id: "p1",
                    name: "P1",
                    api_mode: "openai_responses",
                    base_url: "https://api.example.com/v1",
                    api_key: "",
                    reasoning_efforts: ["low", "high"],
                    models: [
                        { id: "m1", name: "主模型" },
                        { id: "m2", name: "小模型" },
                    ],
                },
            ],
            default_model_id: "p1/m1",
            permission_model_id: "",
            subagent_model_id: "p1/m2",
            monitor_model_id: "p1/m2",
            monitor_reasoning_effort: "low",
            max_concurrent_requests: 6,
        };
        const setTransition = client.command("model_provider.set", setPayload);
        const setEffect = setTransition.effects?.find(
            (item) => item.kind === "gateway.request",
        );
        expect(setEffect).toBeTruthy();
        const encodedSet = String(
            (setEffect as { input?: { data?: string } })?.input?.data ?? "",
        );
        expect(encodedSet).toBe(
            encodeBody("AgentModelProviderSetReq", setPayload, "agent"),
        );
        expect(encodedSet).not.toBe(
            encodeBody(
                "AgentModelProviderSetReq",
                { ...setPayload, monitor_model_id: "" },
                "agent",
            ),
        );
        expect(encodedSet).not.toBe(
            encodeBody(
                "AgentModelProviderSetReq",
                { ...setPayload, monitor_reasoning_effort: "" },
                "agent",
            ),
        );

        // 5. 只读损坏会话允许从有效前缀发起 session.fork
        const roSession = session(1, 2);
        roSession.read_only = true;
        roSession.session.id = "s-ro";
        client.login([roSession]);
        client.open(roSession);
        client.command("session.fork", {
            session_id: "s-ro",
            anchor_message_id: "m1",
            mode: "after",
        });
        expect(client.pending("AgentSessionForkReq")).toBeTruthy();

        // 6. preserve_draft=true（用于「继续执行」）不覆写输入框已有草稿
        const writable = session(1, 3);
        writable.session.id = "s-cont";
        client.login([writable]);
        client.open(writable);
        client.command("draft.set", {
            target: "s-cont",
            text: "未发出的草稿",
        });
        client.command("chat.send", {
            target: "s-cont",
            text: "请继续执行",
            preserve_draft: true,
        });
        expect(client.state.drafts["s-cont"]).toBe("未发出的草稿");
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: writable },
            client.pending("AgentChatReq")!,
        );
        expect(client.state.drafts["s-cont"]).toBe("未发出的草稿");

        expect(
            effectiveSubagentModelId(
                { model_id: "p1/m1", subagent_model_id: "" },
                "p1/m2",
            ),
        ).toBe("p1/m2");
        expect(
            effectiveSubagentModelId({
                model_id: "p1/m1",
                subagent_model_id: "",
            }),
        ).toBe("p1/m1");
    });

    it("consumes shared server-generated agent_task_events.json binary fixture end-to-end and rejects child run_id mutation", () => {
        const taskFixture = JSON.parse(
            readFileSync(
                new URL(
                    "../../common/proto/testdata/agent_task_events.json",
                    import.meta.url,
                ),
                "utf8",
            ),
        ) as {
            session_id: string;
            message_id: string;
            run_id: string;
            steps: {
                step: string;
                name: string;
                kind: number;
                body_hex: string;
            }[];
        };

        const byStep = new Map(taskFixture.steps.map((s) => [s.step, s]));
        const pushNtf = (client: Client, stepName: string) => {
            const item = byStep.get(stepName);
            expect(item).toBeTruthy();
            const data = frame(item!.body_hex);
            client.command("$gateway", {
                kind: "notification",
                app: "agent",
                data,
            });
        };

        const sid = taskFixture.session_id;
        const client = new Client();
        const stubSession: ChatSession = {
            ...session(0, 1),
            cloud_project: "契约项目",
            model_id: "p1/m1",
            session: {
                ...session(0, 1).session,
                id: sid,
                title: "契约验证会话",
                revision: 0,
                run_id: "",
                messages: [],
            },
        };
        client.login([stubSession]);
        client.state.selectedId = sid;

        // 1. 初始运行态快照 -> 2. 启动子智能体 -> 3. 启动后台命令 -> 4. 休眠等待
        pushNtf(client, "session_start");
        pushNtf(client, "launch_subagent");
        pushNtf(client, "launch_command");
        pushNtf(client, "enter_wait");
        expect(client.state.syncing).toBe(false);
        expect(client.pending("AgentSnapshotReq")).toBeUndefined();
        expect(activeTasks(client.state.sessions[sid])).toHaveLength(2);
        expect(
            activeTasks(client.state.sessions[sid]).every(
                (t) => t.run_id === taskFixture.run_id,
            ),
        ).toBe(true);
        expect(waitingSummary(client.state.sessions[sid])).toContain(
            "等待 2 个任务",
        );

        // 5. 首次断点落盘 -> resumable 变为 true
        pushNtf(client, "checkpoint_resumable");
        expect(
            activeTasks(client.state.sessions[sid]).find(
                (t) => t.id === "sub-1-aaaa1111",
            )?.resumable,
        ).toBe(true);

        // 6. 插话排队 -> 唤醒等待并清空 waiting_summary
        pushNtf(client, "steer_enqueued");
        expect(client.state.sessions[sid].session.pending_steers).toHaveLength(
            1,
        );
        pushNtf(client, "exit_wait_after_steer");
        expect(waitingSummary(client.state.sessions[sid])).toBe("");

        // 7. 客户端发起单任务取消 cmd-2 -> 收到 cmd-2 取消终态，sub-1 不受影响
        client.command("task.cancel", {
            session_id: sid,
            run_id: taskFixture.run_id,
            task_id: "cmd-2-bbbb2222",
        });
        const cancelReq = client.pending("AgentTaskCancelReq")!;
        expect(cancelReq).toBeTruthy();
        client.resource("AgentTaskCancelRes", { ret: 1 }, cancelReq);
        expect(isCancellingTask(client.state, sid, "cmd-2-bbbb2222")).toBe(
            true,
        );
        pushNtf(client, "cancel_command");
        expect(isCancellingTask(client.state, sid, "cmd-2-bbbb2222")).toBe(
            false,
        );
        expect(
            activeTasks(client.state.sessions[sid]).map((t) => t.id),
        ).toEqual(["sub-1-aaaa1111"]);

        // 8. sub-1 第 1 轮完成 -> 9. sub-1 第 2 轮追问开始
        pushNtf(client, "subagent_turn1_done");
        expect(activeTasks(client.state.sessions[sid])).toHaveLength(0);
        pushNtf(client, "subagent_turn2_running");
        expect(activeTasks(client.state.sessions[sid])).toHaveLength(1);
        expect(activeTasks(client.state.sessions[sid])[0].turn_count).toBe(2);
        expect(client.state.syncing).toBe(false);

        // 10. 模拟断线重连，通过服务端同一夹具中的 reconnect_history 二进制帧恢复完整状态
        client.command("$gateway", { kind: "status", status: "offline" });
        client.command("$gateway", { kind: "status", status: "online" });
        const snapReq = client.pending("AgentSnapshotReq")!;
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: client.snapshot([
                    {
                        ...stubSession,
                        session: { ...stubSession.session, revision: 10 },
                    },
                ]),
            },
            snapReq,
        );
        const histReq = client.pending("AgentSessionHistoryReq")!;
        expect(histReq).toBeTruthy();
        const reconnectItem = byStep.get("reconnect_history")!;
        client.effect(histReq, {
            kind: 2,
            data: frame(reconnectItem.body_hex),
        });
        expect(client.state.sessions[sid].session.revision).toBe(10);
        expect(
            client.state.sessions[sid].session.messages[1].tasks,
        ).toHaveLength(3);
        expect(activeTasks(client.state.sessions[sid])).toHaveLength(1);

        // 11. 追问完成 -> 12. 主轮次完成收尾（全程无多余 AgentSnapshotReq）
        pushNtf(client, "subagent_turn2_done");
        pushNtf(client, "turn_finished");
        expect(client.state.syncing).toBe(false);
        expect(client.pending("AgentSnapshotReq")).toBeUndefined();
        expect(client.state.sessions[sid].session.run_id).toBe("");
        expect(waitingSummary(client.state.sessions[sid])).toBe("");
        const finalCards =
            client.state.sessions[sid].session.messages[1].tasks ?? [];
        expect(finalCards).toHaveLength(3);
        expect(finalCards.every((c) => c.run_id === taskFixture.run_id)).toBe(
            true,
        );

        // 13. 负面变异校验：若服务端泄漏子 Run ID（run:task:...），客户端必须立即拒绝并触发 resync
        const mutatedClient = new Client();
        mutatedClient.login([stubSession]);
        mutatedClient.state.selectedId = sid;
        pushNtf(mutatedClient, "session_start");
        const decodedLaunch = decodeBody(
            "agent",
            3,
            frame(byStep.get("launch_subagent")!.body_hex),
        );
        const mutatedTask = {
            ...(decodedLaunch.body.task as Record<string, unknown>),
            run_id: `${taskFixture.run_id}:task:sub-1-aaaa1111`,
        };
        mutatedClient.resource("AgentTaskUpdatedNtf", {
            ...decodedLaunch.body,
            task: mutatedTask,
        });
        expect(mutatedClient.state.syncing).toBe(true);
        expect(mutatedClient.pending("AgentSnapshotReq")).toBeTruthy();

        // 14. 跨会话隔离：其他会话的任务通知不得污染当前选中会话
        const isoClient = new Client();
        const otherStub: ChatSession = {
            ...stubSession,
            session: { ...stubSession.session, id: "sess-other" },
        };
        isoClient.login([stubSession, otherStub]);
        isoClient.state.selectedId = "sess-other";
        pushNtf(isoClient, "launch_subagent");
        expect(isoClient.state.sessions["sess-other"].session.messages).toEqual(
            [],
        );
    });

    it("Task 3.2: resets customSkills on startAgent, blocks fork/edit/regenerate during rollback, merges failures, and guards same-query search across rewind", () => {
        const client = new Client();
        const s1: ChatSession = {
            ...session(5, 2),
            session: {
                ...session(5, 2).session,
                id: "s1",
                revision: 5,
                message_start: 0,
                messages: [
                    {
                        id: "u1",
                        role: 1,
                        content: "旧提问",
                        created_at: 1000,
                        status: 2,
                        run_id: "r1",
                        error: null,
                        ret: 1,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                        checkpoint_id: "cp-1700000000000-abcd1234",
                    },
                    {
                        id: "a1",
                        role: 2,
                        content: "旧回答",
                        created_at: 1001,
                        status: 2,
                        run_id: "r1",
                        error: null,
                        ret: 1,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                ],
            },
        };
        const s2: ChatSession = {
            ...session(3, 0),
            session: { ...session(3, 0).session, id: "s2", revision: 3 },
        };
        client.login([s1, s2]);
        client.open(s1);

        // 1. 回滚在途时，fork / edit_resend / regenerate 均被拦截
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1700000000000-abcd1234",
            expected_tree_id: "a".repeat(40),
        });
        const rbReq = client.pending("AgentWorkspaceRollbackReq")!;
        expect(rbReq).toBeTruthy();
        expect(
            client.command("session.fork", {
                session_id: "s1",
                anchor_message_id: "a1",
                mode: "after",
            }).state.error,
        ).toBe("正在回滚项目代码，请稍候");
        expect(
            client.command("message.edit_resend", {
                session_id: "s1",
                message_id: "u1",
                text: "改写",
            }).state.error,
        ).toBe("正在处理请求，请稍候");
        expect(
            client.command("message.regenerate", {
                session_id: "s1",
                message_id: "a1",
            }).state.error,
        ).toBe("正在处理请求，请稍候");
        client.resource(
            "AgentWorkspaceRollbackRes",
            {
                ret: 1,
                chat_session: {
                    ...s1,
                    session: { ...s1.session, revision: 6 },
                },
                backup_checkpoint_id: "bak-1700000000002-11112222",
                restored_count: 1,
                deleted_count: 0,
            },
            rbReq,
        );

        // 2. 后台会话正常流式推进 20 次不得打断在途搜索；仅跨端重发（长度缩减或原末尾 ID 替换）才撤旧搜索并递增失效号
        const mkBgMsg = (id: string, role: 1 | 2, content: string) => ({
            id,
            role,
            content,
            created_at: 1,
            status: 2,
            run_id: "",
            error: null,
            tool_calls: [],
            attachments: [],
        });
        // 先建立 s2 初始尾部签名（total = 2, lastId = "bg-a1"）
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: {
                    ...s2.session,
                    revision: 4,
                    message_start: 0,
                    messages: [
                        mkBgMsg("bg-u1", 1, "后台提问1"),
                        mkBgMsg("bg-a1", 2, "后台回复1"),
                    ],
                },
            },
        });
        const prevInvalidSeq = client.state.searchInvalidationSeq ?? 0;
        client.command("session.search", { query: "相同词", limit: 20 });
        const staleSearchId = client.pending("AgentSessionSearchReq")!;
        expect(staleSearchId).toBeTruthy();

        // 后台会话连续 20 次正常流式/追加更新：在途搜索保持存活且失效号不变
        for (let step = 1; step <= 20; step++) {
            client.resource("AgentSessionUpdatedNtf", {
                chat_session: {
                    ...s2,
                    session: {
                        ...s2.session,
                        revision: 4 + step,
                        message_start: step >= 10 ? 1 : 0,
                        messages:
                            step >= 10
                                ? [
                                      mkBgMsg("bg-a1", 2, "后台回复1"),
                                      mkBgMsg("bg-u2", 1, `流式阶段${step}`),
                                  ]
                                : [
                                      mkBgMsg("bg-u1", 1, "后台提问1"),
                                      mkBgMsg("bg-a1", 2, `后台回复1-${step}`),
                                  ],
                    },
                },
            });
        }
        expect(client.state.connection.pending[staleSearchId]).toBeTruthy();
        expect(client.state.searchInvalidationSeq ?? 0).toBe(prevInvalidSeq);

        // 模拟跨端重发 s2（原位置 index=2 的 bg-u2 被替换为 bg-u2-rewound）：撤掉旧在途搜索并递增失效版本号
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: {
                ...s2,
                session: {
                    ...s2.session,
                    revision: 25,
                    message_start: 1,
                    messages: [
                        mkBgMsg("bg-a1", 2, "后台回复1"),
                        mkBgMsg("bg-u2-rewound", 1, "跨端重发新提问"),
                    ],
                },
            },
        });
        expect(client.state.connection.pending[staleSearchId]).toBeUndefined();
        expect(client.state.searchInvalidationSeq).toBe(prevInvalidSeq + 1);

        // 侧栏响应失效版本号对相同词刷新一次：不得被去重吞掉
        client.command("session.search", { query: "相同词", limit: 20 });
        const freshSearchId = client.pending("AgentSessionSearchReq")!;
        expect(freshSearchId).toBeTruthy();
        expect(freshSearchId).not.toBe(staleSearchId);

        // 即使迟到的旧响应晚于新响应到达，也不得覆盖新结果
        client.resource(
            "AgentSessionSearchRes",
            {
                ret: 1,
                hits: [
                    {
                        session_id: "s1",
                        title: "测试",
                        cloud_project: "演示",
                        snippet: "最新有效结果",
                        matched_at: 3000,
                    },
                ],
            },
            freshSearchId,
        );
        client.resource(
            "AgentSessionSearchRes",
            {
                ret: 1,
                hits: [
                    {
                        session_id: "s2",
                        title: "作废",
                        cloud_project: "演示",
                        snippet: "已作废的旧结果",
                        matched_at: 1000,
                    },
                ],
            },
            staleSearchId,
        );
        expect(client.state.sessionSearch?.hits).toHaveLength(1);
        expect(client.state.sessionSearch?.hits[0].snippet).toBe(
            "最新有效结果",
        );

        // 3. 统一业务错误与传输错误结束加载态（以技能与搜索为例），同时保留 AgentSnapshotReq(ret=4) unavailable 语义
        client.command("skills.load");
        const skillsReq1 = client.pending("AgentCustomSkillsListReq")!;
        client.effect(skillsReq1, undefined, "网络超时");
        expect(client.state.customSkills?.status).toBe("error");
        expect(client.state.customSkills?.error).toBe("网络超时");

        client.command("skills.load");
        const skillsReq2 = client.pending("AgentCustomSkillsListReq")!;
        client.resource(
            "AgentCustomSkillsListRes",
            { ret: 2, error: { message: "技能服务拒绝", retryable: false } },
            skillsReq2,
        );
        expect(client.state.customSkills?.status).toBe("error");
        expect(client.state.customSkills?.error).toBe("技能服务拒绝");

        client.command("session.search", { query: "报错词", limit: 20 });
        const searchErrReq = client.pending("AgentSessionSearchReq")!;
        client.effect(searchErrReq, undefined, "连接断开");
        expect(client.state.sessionSearch?.status).toBe("error");
        expect(client.state.sessionSearch?.error).toBe("连接断开");

        // 4. startAgent 必须重置 customSkills（避免重启后残留旧错误/加载态）
        const restarted = startAgent(client.state);
        expect(restarted.state.customSkills?.status).toBe("idle");
        expect(restarted.state.customSkills?.error).toBe("");
        expect(restarted.state.customSkills?.saving).toBe(false);

        // 5. workspace.rollback 客户端前置同步拒绝时必须推进 lastRollbackError，避免弹窗卡死在提交中
        const prevRbErrSeq = client.state.lastRollbackError?.seq ?? 0;
        const peerRunning: ChatSession = {
            ...s2,
            session: { ...s2.session, revision: 26, run_id: "r-peer" },
        };
        client.resource("AgentSessionUpdatedNtf", {
            chat_session: peerRunning,
        });
        client.command("workspace.rollback", {
            session_id: "s1",
            checkpoint_id: "cp-1700000000000-abcd1234",
            expected_tree_id: "a".repeat(40),
        });
        expect(client.state.lastRollbackError?.seq).toBe(prevRbErrSeq + 1);
        expect(client.state.lastRollbackError?.sessionId).toBe("s1");
        expect(client.state.lastRollbackError?.checkpointId).toBe(
            "cp-1700000000000-abcd1234",
        );
        expect(client.state.lastRollbackError?.message).toContain(
            "当前项目有任务正在执行",
        );
    });
});

describe("Multi-kernel sessions and CLI auth state machine", () => {
    function externalKernelsSnapshot(
        overrides: Partial<{
            models: Array<{ id: string; name: string }>;
            codexAuthorized: boolean;
            codexStatus: string;
            agyAuthorized: boolean;
        }> = {},
    ) {
        return {
            username: "alice",
            user_id: "u1",
            projects: [{ id: "project/demo", cloud_project: "演示" }],
            chat_sessions: [],
            models: overrides.models ?? [],
            default_model_id: overrides.models?.[0]?.id ?? "",
            kernels: [
                {
                    type: "native",
                    display_name: "内置引擎",
                    authorized: (overrides.models?.length ?? 0) > 0,
                    auth_mode:
                        (overrides.models?.length ?? 0) > 0 ? "provider" : "",
                    account_label: "",
                    status:
                        (overrides.models?.length ?? 0) > 0
                            ? "authorized"
                            : "unauthorized",
                    message: "",
                    capabilities: {
                        supports_steer: true,
                        supports_fork: true,
                        supports_rewind: true,
                        supports_ask_user: true,
                        supports_structured_output: true,
                        supports_image_input: true,
                        supports_model_switch: true,
                    },
                    models: overrides.models ?? [],
                    default_model_id: overrides.models?.[0]?.id ?? "",
                    busy: false,
                    quota_summary: "",
                },
                {
                    type: "agy",
                    display_name: "Antigravity",
                    authorized: overrides.agyAuthorized ?? false,
                    auth_mode: overrides.agyAuthorized ? "oauth" : "",
                    account_label: overrides.agyAuthorized
                        ? "alice@google.com"
                        : "",
                    status: overrides.agyAuthorized
                        ? "authorized"
                        : "unauthorized",
                    message: "",
                    capabilities: {
                        supports_steer: false,
                        supports_fork: false,
                        supports_rewind: false,
                        supports_ask_user: false,
                        supports_structured_output: true,
                        supports_image_input: true,
                        supports_model_switch: true,
                    },
                    models: overrides.agyAuthorized
                        ? [
                              {
                                  id: "gemini-2.5-pro",
                                  name: "Gemini 2.5 Pro",
                                  image_input: true,
                                  reasoning_efforts: ["low", "medium", "high"],
                                  provider_id: "agy",
                                  provider_name: "Antigravity",
                                  model_id: "gemini-2.5-pro",
                              },
                          ]
                        : [],
                    default_model_id: overrides.agyAuthorized
                        ? "gemini-2.5-pro"
                        : "",
                    busy: false,
                    quota_summary: "",
                },
                {
                    type: "codex",
                    display_name: "Codex",
                    authorized: overrides.codexAuthorized ?? true,
                    auth_mode: "oauth",
                    account_label: "alice@openai.com",
                    status: overrides.codexStatus ?? "authorized",
                    message:
                        overrides.codexStatus === "locked_unconfirmed"
                            ? "旧沙盒状态未确认"
                            : "",
                    capabilities: {
                        supports_steer: true,
                        supports_fork: false,
                        supports_rewind: false,
                        supports_ask_user: false,
                        supports_structured_output: true,
                        supports_image_input: true,
                        supports_model_switch: true,
                    },
                    models: [
                        {
                            id: "gpt-5.4",
                            name: "GPT-5.4",
                            image_input: true,
                            reasoning_efforts: [
                                "low",
                                "medium",
                                "high",
                                "xhigh",
                            ],
                            provider_id: "codex",
                            provider_name: "Codex",
                            model_id: "gpt-5.4",
                        },
                        {
                            id: "gpt-5.3-codex",
                            name: "GPT-5.3 Codex",
                            image_input: true,
                            reasoning_efforts: ["low", "medium", "high"],
                            provider_id: "codex",
                            provider_name: "Codex",
                            model_id: "gpt-5.3-codex",
                        },
                    ],
                    default_model_id: "gpt-5.4",
                    busy: false,
                    quota_summary: "5h 90%",
                },
            ],
        };
    }

    it("selects external kernels and sends chat without admin native models, and enforces rewind vs fork capabilities", () => {
        const client = new Client();
        client.connect();
        // 管理员未配置 native 模型，但用户已授权 codex
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: externalKernelsSnapshot({ models: [] }) },
            client.pending("AgentSnapshotReq")!,
        );
        expect(client.state.kernels).toHaveLength(3);
        expect(activeKernelType(client.state)).toBe("native");

        client.command("project.select", { id: "演示" });
        // 切换到 codex 外部内核并选择模型 + 思考深度
        client.command("kernel.select", { kernel_type: "codex" });
        expect(activeKernelType(client.state)).toBe("codex");
        expect(activeKernelModels(client.state).map((m) => m.id)).toEqual([
            "gpt-5.4",
            "gpt-5.3-codex",
        ]);
        expect(activeModelId(client.state)).toBe("gpt-5.4");

        client.command("model.select", {
            id: "gpt-5.3-codex",
            reasoningEffort: "high",
        });
        // 外部草稿选模型在本地生效，不发 AgentPreferenceSetReq
        expect(client.pending("AgentPreferenceSetReq")).toBeUndefined();
        expect(activeModelId(client.state)).toBe("gpt-5.3-codex");

        // 无 native 模型时依然可以正常发送外部内核对话，且携带 kernel_type
        const sent = client.command("chat.send", {
            target: "",
            text: "帮我检查代码",
        });
        expect(client.state.error).toBe("");
        const chatEffect = sent.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect(chatEffect).toBeTruthy();
        expect((chatEffect!.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "",
                    text: "帮我检查代码",
                    model_id: "gpt-5.3-codex",
                    reasoning_effort: "high",
                    cloud_project: "演示",
                    project_id: "project/demo",
                    kernel_type: "codex",
                },
                "agent",
            ),
        );

        // 服务端返回新建的 codex 会话（带不可变 project_id 与 kernel_capabilities）
        const codexSession: ChatSession = {
            cloud_project: "演示",
            project_id: "project/demo",
            kernel_type: "codex",
            kernel_capabilities: {
                supports_steer: true,
                supports_fork: false,
                supports_rewind: false,
                supports_ask_user: false,
                supports_structured_output: true,
                supports_image_input: true,
                supports_model_switch: true,
            },
            model_id: "gpt-5.3-codex",
            permission_model_id: "",
            session: {
                id: "s-codex",
                title: "Codex 会话",
                revision: 2,
                updated_at: 2000,
                run_id: "",
                cancelling: false,
                messages: [
                    {
                        id: "u1",
                        role: 1,
                        content: "帮我检查代码",
                        created_at: 1000,
                        status: 2,
                        run_id: "r1",
                        error: null,
                        ret: 1,
                        tool_calls: [],
                        reasoning: [],
                        replies: [],
                    },
                    {
                        id: "a1",
                        role: 2,
                        content: "检查完成",
                        created_at: 2000,
                        status: 2,
                        run_id: "r1",
                        error: null,
                        ret: 1,
                        tool_calls: [],
                        reasoning: [],
                        replies: [{ position: 1, text: "检查完成" }],
                    },
                ],
            },
        };
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: codexSession },
            client.pending("AgentChatReq")!,
        );
        client.history(codexSession);
        expect(
            activeProjectId(client.state, client.state.sessions["s-codex"]),
        ).toBe("project/demo");
        expect(
            activeKernelCapabilities(
                client.state,
                client.state.sessions["s-codex"],
            ).supports_rewind,
        ).toBe(false);

        // 外部内核会话禁止编辑重发、重新生成与分叉
        client.command("message.edit_resend", {
            session_id: "s-codex",
            message_id: "u1",
            text: "修改后重试",
        });
        expect(client.state.error).toContain("不支持回溯重发");
        expect(client.pending("AgentSessionRewindReq")).toBeUndefined();

        client.command("message.regenerate", {
            session_id: "s-codex",
            message_id: "a1",
        });
        expect(client.state.error).toContain("不支持重新生成");
        expect(client.pending("AgentSessionRewindReq")).toBeUndefined();

        client.command("session.fork", {
            session_id: "s-codex",
            anchor_message_id: "a1",
            mode: "after",
        });
        expect(client.state.error).toContain("不支持会话分叉");
        expect(client.pending("AgentSessionForkReq")).toBeUndefined();
    });

    it("manages CLI auth OAuth flow, API key non-persistence, busy rejection, and deterministic lock recovery", () => {
        const client = new Client();
        client.connect();
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: externalKernelsSnapshot({
                    codexAuthorized: false,
                    codexStatus: "locked_unconfirmed",
                    agyAuthorized: false,
                }),
            },
            client.pending("AgentSnapshotReq")!,
        );

        // 1. 被锁定的 Codex 禁止发起新会话
        client.command("project.select", { id: "演示" });
        client.command("kernel.select", { kernel_type: "codex" });
        client.command("chat.send", { target: "", text: "hello" });
        expect(client.state.error).toContain("旧沙盒状态未确认");
        expect(client.pending("AgentChatReq")).toBeUndefined();

        // 2. 加载授权状态
        client.command("cli_auth.load");
        const statusReqId = client.pending("AgentCliAuthStatusReq")!;
        expect(statusReqId).toBeTruthy();
        client.resource(
            "AgentCliAuthStatusRes",
            {
                ret: 1,
                kernels: [
                    {
                        kernel_type: "agy",
                        authorized: false,
                        auth_mode: "",
                        account_label: "",
                        status: "unauthorized",
                        message: "",
                        updated_at: 0,
                        models: [],
                        default_model_id: "",
                        busy: false,
                        quota_summary: "",
                    },
                    {
                        kernel_type: "codex",
                        authorized: true,
                        auth_mode: "oauth",
                        account_label: "alice@openai.com",
                        status: "locked_unconfirmed",
                        message: "旧沙盒未确认销毁",
                        updated_at: 1700000000000,
                        models: [
                            {
                                id: "gpt-5.4",
                                name: "GPT-5.4",
                                reasoning_efforts: ["low", "medium", "high"],
                                image_input: true,
                                context_window: 200000,
                            },
                        ],
                        default_model_id: "gpt-5.4",
                        busy: false,
                        active_exec: {
                            exec_id: "exec-1",
                            state: "unconfirmed",
                            template_name: "codex-rw",
                            lease_key: "wf-task-1",
                            pod_name: "sbx-codex-01",
                            pod_uid: "uid-1",
                            started_at: 1700000000000,
                        },
                        quota_summary: "",
                    },
                ],
            },
            statusReqId,
        );
        expect(client.state.cliAuth?.status).toBe("ready");
        expect(client.state.cliAuth?.kernels.codex.active_exec?.pod_name).toBe(
            "sbx-codex-01",
        );

        // 3. Agy OAuth 向导：start -> submitCode -> AgentCliAuthUpdatedNtf(completed)
        client.command("cli_auth.start", {
            kernel_type: "agy",
            auth_mode: "oauth",
        });
        const agyStartId = client.pending("AgentCliAuthStartReq")!;
        client.resource(
            "AgentCliAuthStartRes",
            {
                ret: 1,
                flow_id: "flow-agy-1",
                verification_url: "https://accounts.google.com/o/oauth2/auth",
                user_code: "",
                needs_callback_code: true,
                status: {
                    kernel_type: "agy",
                    authorized: false,
                    auth_mode: "oauth",
                    account_label: "",
                    status: "pending_login",
                    message: "",
                    updated_at: 0,
                    models: [],
                    default_model_id: "",
                    busy: false,
                    quota_summary: "",
                },
            },
            agyStartId,
        );
        expect(client.state.cliAuth?.flows.agy?.flow_id).toBe("flow-agy-1");
        expect(client.state.cliAuth?.flows.agy?.needs_callback_code).toBe(true);

        client.command("cli_auth.submitCode", {
            kernel_type: "agy",
            flow_id: "flow-agy-1",
            code: "4/FAKE_CALLBACK_CODE",
        });
        const submitId = client.pending("AgentCliAuthSubmitCodeReq")!;
        // 严禁把回调码存入 pending.text 或状态快照
        expect(client.state.connection.pending[submitId].text).toBe("");
        expect(JSON.stringify(client.state)).not.toContain(
            "FAKE_CALLBACK_CODE",
        );
        client.resource(
            "AgentCliAuthSubmitCodeRes",
            {
                ret: 1,
                status: {
                    kernel_type: "agy",
                    authorized: false,
                    auth_mode: "oauth",
                    account_label: "",
                    status: "pending_login",
                    message: "",
                    updated_at: 0,
                    models: [],
                    default_model_id: "",
                    busy: false,
                    quota_summary: "",
                },
            },
            submitId,
        );

        // 推送授权完成，同步刷新 state.kernels.agy
        client.resource("AgentCliAuthUpdatedNtf", {
            flow_id: "flow-agy-1",
            flow_state: "completed",
            message: "Google 授权成功",
            status: {
                kernel_type: "agy",
                authorized: true,
                auth_mode: "oauth",
                account_label: "alice@google.com",
                status: "authorized",
                message: "",
                updated_at: 1700000100000,
                models: [
                    {
                        id: "gemini-2.5-pro",
                        name: "Gemini 2.5 Pro",
                        reasoning_efforts: ["low", "medium", "high"],
                        image_input: true,
                        context_window: 1000000,
                    },
                ],
                default_model_id: "gemini-2.5-pro",
                busy: false,
                quota_summary: "Pro",
            },
        });
        expect(client.state.cliAuth?.flows.agy).toBeUndefined();
        expect(
            client.state.kernels?.find((k) => k.type === "agy")?.authorized,
        ).toBe(true);

        // 4. Codex 确定性恢复锁：先 unconfirmed（保持锁定），再 confirmed_destroyed（解锁）
        client.command("cli_auth.recoverLock", { kernel_type: "codex" });
        const recover1 = client.pending("AgentCliAuthRecoverLockReq")!;
        client.resource(
            "AgentCliAuthRecoverLockRes",
            {
                ret: 2,
                error: {
                    message: "旧沙盒仍未确认销毁，已保持锁定",
                    retryable: true,
                },
                state: "unconfirmed",
                status: {
                    kernel_type: "codex",
                    authorized: true,
                    auth_mode: "oauth",
                    account_label: "alice@openai.com",
                    status: "locked_unconfirmed",
                    message: "旧沙盒仍未确认销毁",
                    updated_at: 1700000000000,
                    models: [],
                    default_model_id: "gpt-5.4",
                    busy: false,
                    active_exec: {
                        exec_id: "exec-1",
                        state: "unconfirmed",
                        template_name: "codex-rw",
                        lease_key: "wf-task-1",
                        pod_name: "sbx-codex-01",
                        pod_uid: "uid-1",
                        started_at: 1700000000000,
                    },
                    quota_summary: "",
                },
            },
            recover1,
        );
        expect(client.state.cliAuth?.kernelErrors.codex).toContain(
            "未确认销毁",
        );
        expect(client.state.cliAuth?.kernels.codex.status).toBe(
            "locked_unconfirmed",
        );

        client.command("cli_auth.recoverLock", { kernel_type: "codex" });
        const recover2 = client.pending("AgentCliAuthRecoverLockReq")!;
        client.resource(
            "AgentCliAuthRecoverLockRes",
            {
                ret: 1,
                state: "confirmed_destroyed",
                status: {
                    kernel_type: "codex",
                    authorized: true,
                    auth_mode: "oauth",
                    account_label: "alice@openai.com",
                    status: "authorized",
                    message: "",
                    updated_at: 1700000200000,
                    models: [
                        {
                            id: "gpt-5.4",
                            name: "GPT-5.4",
                            reasoning_efforts: ["low", "medium", "high"],
                            image_input: true,
                            context_window: 200000,
                        },
                    ],
                    default_model_id: "gpt-5.4",
                    busy: false,
                    quota_summary: "",
                },
            },
            recover2,
        );
        expect(client.state.cliAuth?.kernelErrors.codex).toBeUndefined();
        expect(client.state.cliAuth?.kernels.codex.status).toBe("authorized");
        expect(
            client.state.kernels?.find((k) => k.type === "codex")?.status,
        ).toBe("authorized");

        // 5. 提交 API Key 严禁将密钥留在状态快照中
        client.command("cli_auth.start", {
            kernel_type: "codex",
            auth_mode: "api_key",
            api_key: "sk-FAKE_SECRET_KEY_12345",
        });
        expect(JSON.stringify(client.state)).not.toContain(
            "FAKE_SECRET_KEY_12345",
        );
        const keyStartId = client.pending("AgentCliAuthStartReq")!;
        client.resource(
            "AgentCliAuthStartRes",
            {
                ret: 1,
                flow_id: "",
                status: {
                    kernel_type: "codex",
                    authorized: true,
                    auth_mode: "api_key",
                    account_label: "OpenAI API Key",
                    status: "authorized",
                    message: "",
                    updated_at: 1700000300000,
                    models: [],
                    default_model_id: "gpt-5.4",
                    busy: false,
                    quota_summary: "",
                },
            },
            keyStartId,
        );
        expect(client.state.cliAuth?.kernels.codex.auth_mode).toBe("api_key");

        // 6. 占用期间刷新立即报错且不锁死
        client.command("cli_auth.refresh", { kernel_type: "codex" });
        const refreshId = client.pending("AgentCliAuthRefreshReq")!;
        client.resource(
            "AgentCliAuthRefreshRes",
            {
                ret: 2,
                error: {
                    message: "Codex 当前正在执行中，请稍后再试",
                    retryable: false,
                },
                status: {
                    kernel_type: "codex",
                    authorized: true,
                    auth_mode: "api_key",
                    account_label: "OpenAI API Key",
                    status: "authorized",
                    message: "",
                    updated_at: 1700000300000,
                    models: [],
                    default_model_id: "gpt-5.4",
                    busy: true,
                    quota_summary: "",
                },
            },
            refreshId,
        );
        expect(client.state.cliAuth?.kernelErrors.codex).toContain(
            "正在执行中",
        );
        expect(client.state.cliAuth?.kernels.codex.busy).toBe(true);

        // 7. 退出登录清空授权态，startAgent 复位瞬态 cliAuth
        client.command("cli_auth.logout", { kernel_type: "codex" });
        const logoutId = client.pending("AgentCliAuthLogoutReq")!;
        client.resource(
            "AgentCliAuthLogoutRes",
            {
                ret: 1,
                status: {
                    kernel_type: "codex",
                    authorized: false,
                    auth_mode: "",
                    account_label: "",
                    status: "unauthorized",
                    message: "",
                    updated_at: 1700000400000,
                    models: [],
                    default_model_id: "",
                    busy: false,
                    quota_summary: "",
                },
            },
            logoutId,
        );
        expect(
            client.state.kernels?.find((k) => k.type === "codex")?.authorized,
        ).toBe(false);

        const restarted = startAgent(client.state);
        expect(restarted.state.cliAuth?.status).toBe("idle");
        expect(restarted.state.cliAuth?.flows).toEqual({});
    });

    it("supports Codex 7-level reasoning efforts (ultra/persistent) and fast_mode toggle across draft and active sessions", () => {
        const client = new Client();
        client.connect();
        const snap = externalKernelsSnapshot({
            models: [],
            codexAuthorized: true,
        });
        snap.kernels = snap.kernels!.map((k) =>
            k.type === "codex"
                ? {
                      ...k,
                      default_model_id: "gpt-6.3-astra",
                      models: [
                          {
                              id: "gpt-6.3-astra",
                              name: "GPT-6.3-Astra",
                              image_input: true,
                              fast_mode_supported: true,
                              reasoning_efforts: [
                                  "low",
                                  "medium",
                                  "high",
                                  "xhigh",
                                  "max",
                                  "ultra",
                                  "persistent",
                              ],
                              provider_id: "codex",
                              provider_name: "Codex",
                              model_id: "gpt-6.3-astra",
                          },
                          {
                              id: "gpt-6.2-basic",
                              name: "GPT-6.2-Basic",
                              image_input: false,
                              fast_mode_supported: false,
                              reasoning_efforts: ["low", "medium"],
                              provider_id: "codex",
                              provider_name: "Codex",
                              model_id: "gpt-6.2-basic",
                          },
                      ],
                  }
                : k,
        );
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: snap },
            client.pending("AgentSnapshotReq")!,
        );
        client.command("project.select", { id: "演示" });
        client.command("kernel.select", { kernel_type: "codex" });

        // 开启快速模式并选 ultra 思考深度
        client.command("model.select", {
            id: "gpt-6.3-astra",
            reasoningEffort: "ultra",
            fastMode: true,
        });
        expect(client.state.draftKernelModels?.codex).toEqual({
            modelId: "gpt-6.3-astra",
            reasoningEffort: "ultra",
            fastMode: true,
        });

        // 发起新会话携带 fast_mode=true 与 reasoning_effort="ultra"
        const sent = client.command("chat.send", {
            target: "",
            text: "快速执行",
        });
        const chatEffect = sent.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect(chatEffect).toBeTruthy();
        expect((chatEffect!.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "",
                    text: "快速执行",
                    model_id: "gpt-6.3-astra",
                    reasoning_effort: "ultra",
                    fast_mode: true,
                    cloud_project: "演示",
                    project_id: "project/demo",
                    kernel_type: "codex",
                },
                "agent",
            ),
        );

        // 切到不支持快速模式的模型时自动关闭 fastMode，显式强开被拦截
        client.command("model.select", { id: "gpt-6.2-basic" });
        expect(client.state.draftKernelModels?.codex?.fastMode).toBe(false);
        client.command("model.select", {
            id: "gpt-6.2-basic",
            fastMode: true,
        });
        expect(client.state.error).toContain("不支持快速模式");
    });

    it("enforces immutable project_id and scope isolation across same-name chat and workbench projects", () => {
        const client = new Client();
        const wbSession: ChatSession = {
            ...session(1, 2),
            project_id: "p-wb-same",
            cloud_project: "游戏开发",
            session: {
                ...session(1, 2).session,
                id: "s-wb-draft",
                run_id: "r-wb-1",
                scope: "workbench",
                workflow_role: "drafter",
                workflow_project_id: "wf-p1",
                workflow_task_id: "t-1",
            },
        };
        const plannerSession: ChatSession = {
            ...session(1, 2),
            project_id: "p-wb-same",
            cloud_project: "游戏开发",
            session: {
                ...session(1, 2).session,
                id: "s-wb-planner",
                run_id: "",
                scope: "workbench",
                workflow_role: "planner",
                workflow_project_id: "wf-p1",
            },
        };
        const chatSession: ChatSession = {
            ...session(1, 2),
            project_id: "p-chat-same",
            cloud_project: "游戏开发",
            session: {
                ...session(1, 2).session,
                id: "s-chat-1",
                run_id: "",
                scope: "chat",
            },
        };
        client.command("$user", {
            url: origin,
            username: "alice",
            userId: "1",
        });
        client.command("$gateway", { kind: "status", status: "online" });
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    user_id: "1",
                    username: "alice",
                    projects: [
                        // 工作台项目故意排在前面，验证不会误绑定
                        {
                            id: "p-wb-same",
                            cloud_project: "游戏开发",
                            display_name: "游戏开发",
                            scope: "workbench",
                            removed: false,
                        },
                        {
                            id: "p-chat-same",
                            cloud_project: "游戏开发",
                            display_name: "游戏开发",
                            scope: "chat",
                            removed: false,
                        },
                        {
                            id: "p-wb-only",
                            cloud_project: "仅工作台",
                            display_name: "仅工作台",
                            scope: "workbench",
                            removed: false,
                        },
                    ],
                    chat_sessions: [wbSession, plannerSession, chatSession],
                    models: [{ id: "model1", name: "Model 1" }],
                    default_model_id: "model1",
                    permission_model_id: "model1",
                },
            },
            client.pending("AgentSnapshotReq")!,
        );

        expect(activeChatProjects(client.state).map((p) => p.id)).toEqual([
            "p-chat-same",
        ]);
        expect(activeWorkbenchProjects(client.state).map((p) => p.id)).toEqual([
            "p-wb-same",
            "p-wb-only",
        ]);
        expect(activeCloudProjects(client.state)).toEqual(["游戏开发"]);

        // 精准定位同名双 scope 的 activeProjectId
        expect(activeProjectId(client.state, wbSession)).toBe("p-wb-same");
        expect(activeProjectId(client.state, chatSession)).toBe("p-chat-same");

        // project.select 只能选对话项目，且按不可变 project_id 持久化偏好并发送
        client.command("project.select", { id: "p-wb-only" });
        expect(client.state.error).toContain("不可用");
        client.command("project.select", { id: "游戏开发" });
        expect(draftProjectId(client.state)).toBe("p-chat-same");
        expect(draftProject(client.state)).toBe("游戏开发");
        const sent = client.command("chat.send", { target: "", text: "你好" });
        const sendWire = sent.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect((sendWire?.input as { data: string }).data).toBe(
            encodeBody(
                "AgentChatReq",
                {
                    session_id: "",
                    text: "你好",
                    model_id: "model1",
                    cloud_project: "游戏开发",
                    project_id: "p-chat-same",
                },
                "agent",
            ),
        );

        // 删除工作台项目不影响同名对话项目的偏好，且工作台会话绝不回退匹配到同名对话项目
        client.command("models.refresh");
        client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    user_id: "1",
                    username: "alice",
                    projects: [
                        {
                            id: "p-wb-same",
                            cloud_project: "游戏开发",
                            scope: "workbench",
                            removed: true,
                        },
                        {
                            id: "p-chat-same",
                            cloud_project: "游戏开发",
                            scope: "chat",
                            removed: false,
                        },
                    ],
                    chat_sessions: [wbSession, plannerSession, chatSession],
                    models: [{ id: "model1", name: "Model 1" }],
                    default_model_id: "model1",
                    permission_model_id: "model1",
                },
            },
            client.pending("AgentSnapshotReq")!,
        );
        expect(draftProjectId(client.state)).toBe("p-chat-same");
        expect(activeProjectId(client.state, wbSession)).toBe("");

        // 对话会话回滚不被同名工作台正在运行的会话误阻断，且工作台会话禁止普通回滚与分叉
        const validTree = "a".repeat(40);
        client.command("workspace.rollback", {
            session_id: "s-chat-1",
            checkpoint_id: "cp-1",
            expected_tree_id: validTree,
        });
        expect(client.pending("AgentWorkspaceRollbackReq")).toBeTruthy();
        client.command("workspace.rollback", {
            session_id: "s-wb-planner",
            checkpoint_id: "cp-1",
            expected_tree_id: validTree,
        });
        expect(client.state.error).toContain("工作台");
        client.command("session.fork", {
            session_id: "s-wb-planner",
            anchor_message_id: "m1",
        });
        expect(client.state.error).toContain("不支持分叉");

        // 自动编排步骤会话禁止手动发消息与切换模型；规划指挥官允许发消息
        client.command("session.select", { id: "s-wb-draft" });
        client.command("chat.send", { target: "s-wb-draft", text: "强插" });
        expect(client.state.error).toContain("自动编排");
        client.command("model.select", { id: "model1" });
        expect(client.state.error).toContain("自动编排");

        client.command("session.select", { id: "s-wb-planner" });
        client.command("chat.send", {
            target: "s-wb-planner",
            text: "梳理立项书",
        });
        expect(client.state.error).toBe("");

        // 搜索请求携带显式 scope
        const searchTr = client.command("session.search", {
            query: "关键词",
            limit: 10,
            scope: "workbench",
        });
        const searchWire = searchTr.effects?.find(
            (e) => e.kind === "gateway.request",
        );
        expect((searchWire?.input as { data: string }).data).toBe(
            encodeBody(
                "AgentSessionSearchReq",
                { query: "关键词", limit: 10, scope: "workbench" },
                "agent",
            ),
        );
        expect(client.state.sessionSearch?.scope).toBe("workbench");
    });

    it("manages workbench lifecycle, revision dedup, rollback guards, stale proposals and reconnect reload", () => {
        const client = new Client();
        client.login();

        // 1. 加载项目列表与自动拉取详情
        client.command("workflow.projects.load");
        expect(client.state.workflow?.status).toBe("loading");
        const listReq = client.pending("AgentWorkflowProjectListReq")!;
        client.resource(
            "AgentWorkflowProjectListRes",
            {
                ret: 1,
                projects: [
                    {
                        id: "wp-1",
                        status: "proposal",
                        name: "地牢游戏",
                        proposal_doc: "# 立项书",
                        cloud_project_id: "p-wb-1",
                        role_bindings: [],
                        confirm_before_implement: true,
                        planner_session_id: "",
                        revision: 1,
                        updated_at: 1000,
                    },
                ],
            },
            listReq,
        );
        expect(client.state.workflow?.status).toBe("ready");
        expect(client.state.workflow?.selectedProjectId).toBe("wp-1");
        const detailReq = client.pending("AgentWorkflowProjectDetailReq")!;
        client.resource(
            "AgentWorkflowProjectDetailRes",
            {
                ret: 1,
                project: {
                    id: "wp-1",
                    status: "proposal",
                    name: "地牢游戏",
                    proposal_doc: "# 立项书",
                    cloud_project_id: "p-wb-1",
                    role_bindings: [],
                    confirm_before_implement: true,
                    planner_session_id: "",
                    revision: 1,
                    updated_at: 1000,
                },
                milestones: [
                    {
                        id: "ms-1",
                        project_id: "wp-1",
                        title: "核心战斗",
                        goal: "跑通回合制",
                        order: 1,
                        status: "active",
                        source_proposal_id: "",
                        revision: 1,
                        updated_at: 1000,
                    },
                ],
                tasks: [
                    {
                        id: "t-1",
                        project_id: "wp-1",
                        milestone_id: "ms-1",
                        title: "实现地图生成",
                        description: "",
                        acceptance_criteria: "",
                        flow_mode: "standard",
                        order: 1,
                        stage: "implement",
                        round: 1,
                        status: "paused",
                        blocked_reason: "",
                        plan_content: "# 方案",
                        plan_version: 1,
                        review_summary: "",
                        base_checkpoint_id: "wf-t-1-base",
                        current_run_id: "",
                        implement_dispatched: false,
                        step_auto_resume_count: 0,
                        change_notes: [],
                        parent_task_id: "",
                        split_into_task_ids: [],
                        stage_sessions: [],
                        cooldown_until: 0,
                        source_proposal_id: "",
                        revision: 3,
                        updated_at: 1200,
                    },
                ],
                proposals: [
                    {
                        id: "pr-1",
                        project_id: "wp-1",
                        source_session_id: "s-plan",
                        source_task_id: "t-1",
                        target_task_revision: 2,
                        kind: "split_task",
                        rationale: "太大需要拆成两步",
                        payload_json: JSON.stringify({
                            sub_tasks: [{ title: "子1" }, { title: "子2" }],
                        }),
                        status: "pending",
                        revision: 1,
                        created_at: 1100,
                        updated_at: 1100,
                    },
                ],
                runs: [],
            },
            detailReq,
        );

        // 已拍基准快照的暂停任务仍视为占用项目
        expect(isWorkflowProjectOccupied(client.state, "wp-1")).toBe(true);
        expect(
            workflowProjectPendingProposals(client.state, "wp-1"),
        ).toHaveLength(1);

        // 2. 乱序推送去重：低版本 AgentWorkflowTaskUpdatedNtf 被忽略，高版本生效并合并 runs
        client.resource("AgentWorkflowTaskUpdatedNtf", {
            project_id: "wp-1",
            task: {
                ...workflowProjectTasks(client.state, "wp-1")[0],
                status: "running",
                revision: 2,
            },
            runs: [
                {
                    id: "run-stale",
                    project_id: "wp-1",
                    task_id: "t-1",
                    stage: "draft_plan",
                    round: 1,
                    plan_version: 1,
                    role: "drafter",
                    kernel_type: "agy",
                    model_id: "neon",
                    session_id: "s-d",
                    agent_run_id: "ar-1",
                    status: "completed",
                    verdict: "ok",
                    summary: "stale",
                    blocking_issues: [],
                    result_committed: true,
                    checkpoint_id: "",
                    revision: 1,
                    started_at: 100,
                    finished_at: 200,
                },
            ],
        });
        expect(workflowProjectTasks(client.state, "wp-1")[0].status).toBe(
            "paused",
        );
        expect(workflowTaskRuns(client.state, "t-1")).toHaveLength(0);

        client.resource("AgentWorkflowTaskUpdatedNtf", {
            project_id: "wp-1",
            task: {
                ...workflowProjectTasks(client.state, "wp-1")[0],
                status: "awaiting_acceptance",
                stage: "awaiting_acceptance",
                revision: 4,
            },
            runs: [
                {
                    id: "run-1",
                    project_id: "wp-1",
                    task_id: "t-1",
                    stage: "implement",
                    round: 1,
                    plan_version: 1,
                    role: "developer",
                    kernel_type: "codex",
                    model_id: "gpt-6.3",
                    session_id: "s-dev",
                    agent_run_id: "ar-2",
                    status: "completed",
                    verdict: "ok",
                    summary: "done",
                    blocking_issues: [],
                    result_committed: true,
                    checkpoint_id: "cp-dev",
                    revision: 1,
                    started_at: 300,
                    finished_at: 400,
                },
            ],
        });
        expect(workflowProjectTasks(client.state, "wp-1")[0].status).toBe(
            "awaiting_acceptance",
        );
        expect(workflowTaskRuns(client.state, "t-1")).toHaveLength(1);

        // 3. 拆分/作废/提案批准选 rollback 时强校验 40 位十六进制 expected_tree_id，且处理过期提案失败
        client.command("workflow.task.split", {
            task_id: "t-1",
            sub_tasks: [{ title: "子1" }, { title: "子2" }],
            workspace_action: "rollback",
            expected_tree_id: "invalid-tree",
        });
        expect(client.state.workflow?.error).toContain("树凭据");

        const treeHex = "b".repeat(40);
        client.command("workflow.proposal.approve", {
            proposal_id: "pr-1",
            workspace_action: "rollback",
            expected_tree_id: treeHex,
        });
        const approvePropReq = client.pending(
            "AgentWorkflowProposalApproveReq",
        )!;
        client.resource(
            "AgentWorkflowProposalApproveRes",
            {
                ret: 2,
                error: {
                    message: "目标任务已变更（revision 不一致），请重新提案",
                    retryable: false,
                },
            },
            approvePropReq,
        );
        expect(client.state.workflow?.error).toContain("revision 不一致");
        expect(client.state.workflow?.lastTaskAction?.ok).toBe(false);

        // 合法回滚作废：成功后刷新 filesRefreshSeq
        const prevFilesSeq = client.state.filesRefreshSeq ?? 0;
        client.command("workflow.task.drop", {
            task_id: "t-1",
            workspace_action: "rollback",
            expected_tree_id: treeHex,
        });
        const dropReq = client.pending("AgentWorkflowTaskDropReq")!;
        client.resource(
            "AgentWorkflowTaskDropRes",
            {
                ret: 1,
                task: {
                    ...workflowProjectTasks(client.state, "wp-1")[0],
                    status: "dropped",
                    base_checkpoint_id: "",
                    revision: 5,
                },
            },
            dropReq,
        );
        expect(client.state.filesRefreshSeq).toBe(prevFilesSeq + 1);
        expect(isWorkflowProjectOccupied(client.state, "wp-1")).toBe(false);

        // 4. 立项审批与归档
        client.command("workflow.project.approveProposal", {
            project_id: "wp-1",
        });
        client.resource(
            "AgentWorkflowProjectApproveProposalRes",
            {
                ret: 1,
                project: {
                    ...client.state.workflow!.projects[0],
                    status: "active",
                    revision: 2,
                },
            },
            client.pending("AgentWorkflowProjectApproveProposalReq")!,
        );
        expect(client.state.workflow?.projects[0].status).toBe("active");

        // 5. 断线重连后自动保留 selectedProjectId 并重新拉取列表和详情
        client.command("$gateway", { kind: "status", status: "offline" });
        expect(client.state.workflow?.selectedProjectId).toBe("wp-1");
        expect(client.state.workflow?.needsReload).toBe(true);
        client.command("$gateway", { kind: "status", status: "online" });
        client.restore();
        expect(client.pending("AgentWorkflowProjectListReq")).toBeTruthy();
        expect(client.pending("AgentWorkflowProjectDetailReq")).toBeTruthy();
    });
});
