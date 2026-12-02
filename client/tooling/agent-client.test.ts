import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import {
    initialAgentState,
    reduceAgent,
    startAgent,
} from "../packages/agent-client/src/index";
import {
    decodePacket,
    encodePacket,
    fromBase64,
    hash,
    toBase64,
} from "../packages/agent-client/src/protocol";
import type {
    AgentState,
    ChatSession,
} from "../packages/agent-client/src/types";
import {
    draftProject,
    isLocalDirectoryUnavailable,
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
        execution_target: null,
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
    effect(id: string, value: Json = {}) {
        return this.command("$effect", { id, value });
    }
    resource(name: string, body: object, id = 0) {
        return this.command("$resource", {
            key: this.state.connection.key,
            connectionId: this.state.connection.id,
            data: encodePacket(name, id, body),
        });
    }
    pending(name: string) {
        return Number(
            Object.entries(this.state.connection.pending).find(
                ([, value]) => value.name === name,
            )?.[0],
        );
    }
    snapshot(sessions: ChatSession[] = []) {
        return {
            username: "alice",
            user_id: "u1",
            cloud_projects: ["演示"],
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
            this.pending("AgentSessionHistoryReq"),
        );
    }
    open(chat = session()) {
        this.command("session.select", { id: chat.session.id });
        this.history(chat);
    }
    connect() {
        let result = this.command("$user", {
            url: `${origin}/agent`,
            username: "alice",
            userId: "u1",
        });
        const context = result.effects?.find(
            (effect) => effect.kind === "agent.context",
        );
        if (context) result = this.effect(context.id, nativeContext);
        this.effect(
            result.effects!.find((effect) => effect.kind === "socket.open")!.id,
            { connectionId: "physical1" },
        );
    }
    login(sessions: ChatSession[] = []) {
        this.connect();
        this.restore(sessions);
    }
    restore(sessions: ChatSession[] = []) {
        this.resource(
            "LoginRes",
            {
                ret: 1,
                max_message_bytes: 2_000_000,
                identity: { user_id: "u1", username: "alice" },
            },
            this.pending("LoginReq"),
        );
        expect(this.state.connection.status).toBe("restoring");
        this.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: this.snapshot(sessions) },
            this.pending("AgentSnapshotReq"),
        );
    }
}

const nativeContext = {
    deviceId: "mac-1",
    name: "Mac",
    authorizationId: "grant-1",
    remoteEnabled: false,
    workspaces: [
        {
            device_id: "mac-1",
            workspace_id: "work-1",
            directory: "/project",
            platform: "macos",
        },
    ],
};

describe("native Agent development", () => {
    it("loads model service permissions, preserves the revision on conflicts and refreshes the catalog", () => {
        const client = new Client();
        client.login();
        const load = () => client.command("model_provider.load");
        const get = (settings?: object) =>
            client.resource(
                "AgentModelProviderGetRes",
                { ret: 1, model_provider: settings },
                client.pending("AgentModelProviderGetReq"),
            );
        load();
        get();
        expect(client.state.modelProvider.settings).toBeNull();
        client.resource("UserManagementChangedNtf", {});
        get({});
        expect(client.state.modelProvider.settings?.api_key_configured).toBe(
            false,
        );
        const request = {
            revision: "one",
            base_url: "https://example.org",
            api_key: "test-only-key",
            models: [{ id: "fast", name: "快速" }],
            default_model_id: "fast",
            permission_model_id: "",
        };
        load();
        get({ ...request, api_key: undefined });
        load();
        expect(client.state.modelProvider.settings).toBeNull();
        get({ ...request, api_key: undefined });
        const result = client.command("model_provider.set", request);
        const wire = result.effects?.find(
            (effect) => effect.kind === "socket.send",
        );
        expect(wire).toBeTruthy();
        expect(JSON.stringify(client.state)).not.toContain(request.api_key);
        client.resource(
            "AgentModelProviderSetRes",
            { ret: 2, error: { message: "模型服务配置已被修改，请重新加载" } },
            client.pending("AgentModelProviderSetReq"),
        );
        expect(client.state.modelProvider.error).toContain("重新加载");
        expect(client.state.modelProvider.settings?.revision).toBe("one");
        client.command("model_provider.set", request);
        client.resource(
            "AgentModelProviderSetRes",
            { ret: 1 },
            client.pending("AgentModelProviderSetReq"),
        );
        expect(client.state.modelProvider.notice).toBe("模型服务已更新");
        expect(client.pending("AgentModelProviderGetReq")).toBeGreaterThan(0);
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
            client.pending("AgentSnapshotReq"),
        );
        client.command("chat.send", { target: "", text: "测试" });
        expect(client.state.error).toBe("Agent 管理员尚未配置模型服务");
        client.command("models.refresh");
        expect(client.pending("AgentSnapshotReq")).toBeGreaterThan(0);
    });

    it("loads personal usage, refreshes on authorization changes and changes the cloud threshold on the Agent connection", () => {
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
            client.pending("AgentStorageUsageReq"),
        );
        client.resource(
            "AgentStoragePolicyGetRes",
            { ret: 1 },
            client.pending("AgentStoragePolicyGetReq"),
        );
        expect(client.state.cloudStorage.usage?.projects[0].used_bytes).toBe(
            4096,
        );
        expect(client.state.cloudStorage.policy).toBeNull();
        client.resource("UserManagementChangedNtf", {}, 0);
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
            client.pending("AgentStoragePolicyGetReq"),
        );
        expect(client.state.cloudStorage.policy?.limit_mib).toBe(64);
        client.command("storage.limit.set", { limit_mib: 20 });
        client.resource(
            "AgentStoragePolicySetRes",
            { ret: 1 },
            client.pending("AgentStoragePolicySetReq"),
        );
        expect(client.pending("AgentStorageUsageReq")).toBeGreaterThan(0);
        expect(client.pending("AgentStoragePolicyGetReq")).toBeGreaterThan(0);
        expect(client.state.cloudStorage.notice).toContain("上限已更新");
        client.command("connection.reconnect");
        expect(client.state.cloudStorage.policy).toBeNull();
        expect(client.state.cloudStorage.usage).toBeNull();
    });
    it("revokes a removed workspace before registering and clears deleted session drafts", () => {
        const client = new Client();
        client.state.supportsLocal = true;
        client.connect();
        client.resource(
            "LoginRes",
            {
                ret: 1,
                max_message_bytes: 2000000,
                identity: { user_id: "u1", username: "alice" },
            },
            client.pending("LoginReq"),
        );
        client.state.selectedId = "deleted";
        client.state.drafts = { deleted: "private", "": "keep" };
        const response = client.resource(
            "AgentSnapshotRes",
            {
                ret: 1,
                snapshot: {
                    ...client.snapshot(),
                    projects: [
                        {
                            id: "old",
                            target: nativeContext.workspaces[0],
                            removed: true,
                        },
                    ],
                },
            },
            client.pending("AgentSnapshotReq"),
        );
        const revoke = response.effects!.find(
            (e) => e.kind === "agent.directories.revoke",
        )!;
        expect(revoke.input).toEqual({ ids: ["work-1"] });
        expect(client.state.connection.status).toBe("restoring");
        expect(client.state.drafts).toEqual({ "": "keep" });
        expect(client.state.selectedId).toBe("");
        expect(client.pending("AgentDesktopRegisterReq")).toBeNaN();
        client.effect(revoke.id, { ...nativeContext, workspaces: [] });
        expect(client.pending("AgentDesktopRegisterReq")).toBeGreaterThan(0);
    });
    it("keeps the connection through service retirement and registers the desktop with the new pool", () => {
        const client = new Client();
        client.state = startAgent(client.state, true).state;
        client.login([session()]);
        client.resource(
            "AgentDesktopRegisterRes",
            { ret: 1 },
            client.pending("AgentDesktopRegisterReq"),
        );
        client.command("session.select", { id: "s1" });
        const change = (enabled: boolean) =>
            client.resource("AppCenterChangedNtf", {
                app_id: "agent",
                enabled,
            });
        change(false);
        expect(client.state.connection.status).toBe("unavailable");
        expect(client.state.connection.id).toBe("physical1");
        const cleanup = client.resource("AgentExecutionActionNtf", {
            request_id: "cleanup",
            operation: "cancel",
        });
        client.effect(cleanup.effects![0].id, { ok: true });
        expect(client.pending("AgentExecutionResultReq")).toBeGreaterThan(0);
        client.resource("AgentSessionUpdatedNtf", { chat_session: session() });
        expect(client.state.sessions).toEqual({});
        change(true);
        expect(client.state.selectedId).toBe("");
        client.resource(
            "AgentSnapshotRes",
            { ret: 1, snapshot: client.snapshot() },
            client.pending("AgentSnapshotReq"),
        );
        client.resource(
            "AgentDesktopRegisterRes",
            { ret: 1 },
            client.pending("AgentDesktopRegisterReq"),
        );
        expect(client.state.connection.status).toBe("online");
        expect(client.state.connection.id).toBe("physical1");
        expect(client.pending("AgentChatReq")).toBeNaN();
    });
    it("waits on the logged-in connection when Agent is offline at first open", () => {
        const client = new Client();
        client.connect();
        client.resource(
            "LoginRes",
            {
                ret: 1,
                max_message_bytes: 2_000_000,
                identity: { username: "alice", user_id: "u1" },
            },
            client.pending("LoginReq"),
        );
        client.resource(
            "AgentSnapshotRes",
            { ret: 4 },
            client.pending("AgentSnapshotReq"),
        );
        expect(client.state.connection.status).toBe("unavailable");
        client.resource("AppCenterChangedNtf", {
            app_id: "agent",
            enabled: true,
        });
        expect(client.pending("AgentSnapshotReq")).toBeGreaterThan(0);
        expect(client.pending("LoginReq")).toBeNaN();
    });
    it("uses the host identity on mobile without registering a desktop executor", () => {
        const client = new Client();
        client.state = startAgent(client.state, true).state;
        client.command("$agent.context", {
            ...nativeContext,
            canExecute: false,
            workspaces: [],
            authorizationId: "",
        });
        client.login();
        expect(client.state.supportsLocal).toBe(false);
        expect(client.state.connection.status).toBe("online");
        expect(client.pending("AgentDesktopRegisterReq")).toBeNaN();
        expect(
            client.last.effects?.some(
                (effect) => effect.kind === "agent.execute",
            ),
        ).toBe(false);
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
        const next = client.state.connection.nextId;
        client.command("model.select", { id: "model2" });
        expect(client.state.error).toBe("");
        expect(client.state.connection.nextId).toBe(next);
        const updated = session(2, 2);
        updated.model_id = "model2";
        client.resource(
            "AgentSessionModelSetRes",
            { ret: 1, chat_session: updated },
            client.pending("AgentSessionModelSetReq"),
        );
        expect(
            client.command("model.select", { id: "model2" }).effects,
        ).toEqual([]);
        expect(client.state.error).toBe("");
    });
    it("registers the native device before releasing buffered execution actions", () => {
        const client = new Client();
        client.command("$agent.context", nativeContext);
        client.connect();
        client.restore();
        expect(client.state.connection.status).toBe("restoring");
        client.resource("AgentExecutionActionNtf", {
            request_id: "call-1",
            session_id: "s1",
            run_id: "run-1",
            workspace_id: "work-1",
            authorization_id: "grant-1",
            operation: "project",
            arguments: "{}",
        });
        expect(client.state.buffered).toHaveLength(1);
        const registered = client.resource(
            "AgentDesktopRegisterRes",
            { ret: 1 },
            client.pending("AgentDesktopRegisterReq"),
        );
        expect(client.state.connection.status).toBe("online");
        const effect = registered.effects!.find(
            (effect) => effect.kind === "agent.execute",
        )!;
        expect(effect.input.request_id).toBe("call-1");
        const output = "x".repeat(1024 * 1024 - 128);
        client.effect(effect.id, {
            ok: true,
            output,
            project: { workspace: "/project" },
        });
        expect(client.pending("AgentExecutionResultReq")).toBeGreaterThan(0);
        const packet = client.last.effects!.find(
            (effect) => effect.kind === "socket.send",
        )!;
        expect(packet.input.connectionId).toBe("physical1");
        expect(fromBase64(String(packet.input.data)).length).toBeGreaterThan(
            output.length,
        );
    });
    it("starts native context once per business process and ignores results after disconnect", () => {
        const initial = startAgent(initialAgentState(), true);
        expect(initial.effects).toEqual([]);
        const client = new Client();
        client.state = initial.state;
        client.command("$agent.context", nativeContext);
        expect(client.state.local?.deviceId).toBe("mac-1");
        client.state.supportsLocal = false;
        client.login();
        client.resource(
            "AgentDesktopRegisterRes",
            { ret: 1 },
            client.pending("AgentDesktopRegisterReq"),
        );
        const result = client.resource("AgentExecutionActionNtf", {
            request_id: "call-1",
            session_id: "s1",
            run_id: "run-1",
            workspace_id: "work-1",
            authorization_id: "grant-1",
            operation: "execute",
            arguments: "{}",
        });
        const effect = result.effects!.find(
            (effect) => effect.kind === "agent.execute",
        )!;
        client.command("connection.disconnect");
        expect(client.effect(effect.id, { ok: true }).effects).toEqual([]);
        expect(client.state.localEffects).toEqual({});
    });
    it("binds an authorized local target to a new chat and rejects unknown workspaces", () => {
        const client = new Client();
        client.login();
        client.command("$agent.context", nativeContext);
        client.resource("AgentDesktopUpdatedNtf", {
            device: { id: "mac-1", name: "Mac", online: true },
        });
        client.resource(
            "AgentDesktopRegisterRes",
            { ret: 1 },
            client.pending("AgentDesktopRegisterReq"),
        );
        client.command("project.select", { location: "local", id: "forged" });
        expect(client.state.error).toContain("尚未授权");
        client.command("project.select", { location: "local", id: "work-1" });
        expect(draftProject(client.state)).toEqual({
            location: "local",
            id: "work-1",
        });
        const result = client.command("chat.send", {
            target: "",
            text: "local task",
        });
        expect(
            result.effects?.some((effect) => effect.kind === "socket.send"),
        ).toBe(true);
        expect(client.pending("AgentChatReq")).toBeGreaterThan(0);
    });
    it("creates a named project, preserves drafts on rejection and locks selection on first send", () => {
        const client = new Client();
        client.login();
        client.command("draft.set", { target: "", text: "first" });
        client.command("chat.send", { target: "", text: "first" });
        expect(client.state.error).toContain("选择项目");
        client.command("project.create", { location: "cloud", id: "项目 A" });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 2 },
            client.pending("AgentCloudProjectCreateReq"),
        );
        expect(client.state.drafts[""]).toBe("first");
        client.command("project.create", { location: "cloud", id: "项目 A" });
        client.resource("AgentCloudProjectCreatedNtf", { name: "项目 A" });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 1, name: "项目 A" },
            client.pending("AgentCloudProjectCreateReq"),
        );
        expect(client.state.cloudProjects).toEqual(["演示", "项目 A"]);
        expect(draftProject(client.state).id).toBe("项目 A");
        client.command("chat.send", { target: "", text: "first" });
        client.command("project.select", { location: "cloud", id: "演示" });
        expect(draftProject(client.state).id).toBe("项目 A");
        const chat = { ...session(1, 2), cloud_project: "项目 A" };
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: chat },
            client.pending("AgentChatReq"),
        );
        client.command("project.select", { location: "cloud", id: "演示" });
        expect(client.state.error).toContain("固定");
        client.command("session.new");
        expect(draftProject(client.state).id).toBe("项目 A");
    });
    it("remembers local and cloud project selections independently and supports direct project new-session", () => {
        const client = new Client();
        client.login();
        client.command("$agent.context", nativeContext);
        client.resource("AgentDesktopUpdatedNtf", {
            device: { id: "mac-1", name: "Mac", online: true },
        });
        client.resource(
            "AgentDesktopRegisterRes",
            { ret: 1 },
            client.pending("AgentDesktopRegisterReq"),
        );
        client.command("project.select", { location: "local", id: "work-1" });
        expect(draftProject(client.state)).toEqual({
            location: "local",
            id: "work-1",
        });
        client.command("project.select", { location: "cloud" });
        expect(draftProject(client.state)).toEqual({
            location: "cloud",
            id: "",
        });
        client.command("project.select", { location: "cloud", id: "演示" });
        expect(draftProject(client.state)).toEqual({
            location: "cloud",
            id: "演示",
        });
        client.command("project.select", { location: "local" });
        expect(draftProject(client.state)).toEqual({
            location: "local",
            id: "work-1",
        });
        client.command("project.select", { location: "cloud" });
        expect(draftProject(client.state)).toEqual({
            location: "cloud",
            id: "演示",
        });
        client.command("session.new", { location: "local", id: "work-1" });
        expect(client.state.selectedId).toBe("");
        expect(draftProject(client.state)).toEqual({
            location: "local",
            id: "work-1",
        });
        client.command("project.select", { location: "cloud" });
        expect(draftProject(client.state)).toEqual({
            location: "cloud",
            id: "演示",
        });
        client.command("session.new", { location: "cloud", id: "不存在" });
        expect(client.state.error).toContain("不可用");
    });
    it("trims project creation names, restores missing cloud workspaces, and detects revoked local folders", () => {
        const client = new Client();
        client.login();
        client.command("project.create", {
            location: "cloud",
            id: "  项目 B  ",
        });
        const createId = client.pending("AgentCloudProjectCreateReq");
        client.resource("AgentCloudProjectCreatedNtf", { name: "项目 B" });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 1, name: "项目 B" },
            createId,
        );
        expect(client.state.cloudProjects).toContain("项目 B");
        expect(draftProject(client.state)).toEqual({
            location: "cloud",
            id: "项目 B",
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
        const restoreId = client.pending("AgentCloudProjectCreateReq");
        client.resource("AgentCloudProjectCreatedNtf", { name: "丢失项目" });
        client.resource(
            "AgentCloudProjectCreateRes",
            { ret: 1, name: "丢失项目" },
            restoreId,
        );
        expect(client.state.sessions.s1.needs_workspace).toBe(false);
        expect(client.state.sessions.s1.recovery_notice).toBeUndefined();
        client.command("project.restore");
        expect(client.state.error).toContain("无需恢复");

        client.command("$agent.context", {
            ...nativeContext,
            workspaces: [],
        });
        const revokedLocal = {
            ...session(3, 2),
            execution_target: nativeContext.workspaces[0],
        };
        expect(isLocalDirectoryUnavailable(client.state, revokedLocal)).toBe(
            true,
        );
        client.command("$agent.context", nativeContext);
        expect(isLocalDirectoryUnavailable(client.state, revokedLocal)).toBe(
            false,
        );
    });
    it("binds the Agent transport to the identity confirmed by the host", () => {
        const client = new Client();
        client.connect();
        client.resource(
            "LoginRes",
            {
                ret: 1,
                max_message_bytes: 2_000_000,
                identity: { username: "alice", user_id: "other" },
            },
            client.pending("LoginReq"),
        );
        expect(client.state.error).toContain("身份不匹配");
    });
});

describe("public protobuf protocol", () => {
    it("matches shared Lua/C envelope vectors and UTF-8 payloads", () => {
        expect(hash("skynet.agent.v1.LoginReq")).toBe(vectors.hashes.login_req);
        expect(hex(encodePacket("LoginReq", 1, { username: "alice" }))).toBe(
            vectors.frames.login_request,
        );
        expect(
            hex(
                encodePacket("AgentChatReq", 2, {
                    session_id: "session-1",
                    text: "你好",
                }),
            ),
        ).toBe(vectors.frames.chat_request);
        const login = decodePacket(frame(vectors.frames.login_success));
        expect(login.id).toBe(1);
        expect(login.body.identity).toEqual({
            username: "alice",
            user_id: "user-1",
        });
        for (const key of [
            "message_streaming",
            "message_completed",
            "message_cancelled",
            "message_failed",
        ])
            expect(decodePacket(frame(vectors.frames[key])).id).toBe(0);
    });
    it("rejects invalid direction, compression, sizes and request numbers", () => {
        expect(() => decodePacket(encodePacket("LoginReq", 1, {}))).toThrow(
            "方向",
        );
        expect(() => decodePacket(encodePacket("LoginRes", 0, {}))).toThrow(
            "方向",
        );
        const bytes = fromBase64(encodePacket("LoginRes", 1, {}));
        bytes[0] = 1;
        expect(() => decodePacket(toBase64(bytes))).toThrow("帧");
        expect(() => decodePacket("bad")).toThrow();
        expect(() => encodePacket("LoginReq", 0x1_0000_0000, {})).toThrow();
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
    it("buffers notifications arriving before login and preserves newer full snapshots", () => {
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
        expect(client.pending("AgentSessionHistoryReq")).toBeNaN();
        client.open(page);
        client.command("history.load", { target: "s1" });
        const pending = client.pending("AgentSessionHistoryReq");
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
        const late = client.pending("AgentSessionHistoryReq");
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
        const id = client.pending("AgentSnapshotReq");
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
        client.command("project.select", { location: "cloud", id: "演示" });
        client.command("draft.set", { target: "", text: "新任务" });
        client.command("chat.send", { target: "", text: "新任务" });
        const id = client.pending("AgentChatReq");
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
        client.command("project.select", { location: "cloud", id: "演示" });
        client.command("chat.send", { target: "", text: "第一条" });
        const id = client.pending("AgentChatReq");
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
        const cancelled = client.pending("AgentMessageCancelReq");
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
    it("binds cancel and retry to the displayed run and preserves prepared input", () => {
        const client = new Client();
        client.login([session()]);
        client.open();
        client.command("chat.cancel", { target: "s1", runId: "expired" });
        expect(client.pending("AgentMessageCancelReq")).toBeNaN();
        const failed = session(2, 4);
        failed.session.messages[0].error = {
            message: "temporary",
            retryable: true,
        };
        client.resource("AgentSessionUpdatedNtf", { chat_session: failed });
        client.command("draft.set", { target: "s1", text: "下一条草稿" });
        client.command("chat.retry", { target: "s1", runId: "expired" });
        expect(client.pending("AgentChatReq")).toBeNaN();
        client.command("chat.retry", { target: "s1", runId: "r1" });
        const retried = session(3);
        retried.session.run_id = "r2";
        retried.session.messages[0].run_id = "r2";
        client.resource(
            "AgentChatRes",
            { ret: 1, chat_session: retried },
            client.pending("AgentChatReq"),
        );
        expect(client.state.sessions.s1.session.messages[0].id).toBe(
            failed.session.messages[0].id,
        );
        expect(client.state.sessions.s1.session.run_id).toBe("r2");
        expect(client.state.drafts.s1).toBe("下一条草稿");
    });
    it("bounds timeouts, rejects stale identities and never automatically replays chat", () => {
        const client = new Client();
        client.login();
        client.command("project.select", { location: "cloud", id: "演示" });
        client.command("chat.send", { target: "", text: "hello" });
        const connection = { ...client.state.connection };
        for (let i = 0; i < 15; i++)
            client.effect(client.state.connection.clock);
        expect(client.state.connection.status).toBe("retrying");
        expect(client.state.notice).toContain("未确认");
        expect(client.state.drafts[""]).toBe("hello");
        const reconnect = client.state.connection.clock;
        client.command("$resource", {
            key: connection.key,
            connectionId: connection.id,
            data: encodePacket("AgentChatRes", 2, {
                ret: 1,
                chat_session: session(),
            }),
        });
        expect(client.state.sessions).toEqual({});
        const result = client.effect(reconnect);
        expect(
            result.effects?.some((effect) => effect.kind === "socket.send"),
        ).toBe(false);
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
});
