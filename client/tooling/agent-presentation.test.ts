import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { MessageRow } from "../builtins/agent/src/Messages";
import { describe, expect, it } from "vitest";
import type {
    ChatMessage,
    ChatSession,
    ExecutionTarget,
    ToolCall,
} from "@skynet/agent-client/types";
import {
    assistantParts,
    assistantSteps,
    connectionStatusMeta,
    directoryBasename,
    formatStorageBytes,
    formatWorkspaceLabel,
    groupSessionsByProject,
    messageDateLabel,
    presentToolCall,
    projectGroupStatusKind,
    sessionStatusKind,
    shouldShowDateDivider,
    sortSessions,
    validateCloudProjectName,
} from "../builtins/agent/src/format";
import { parseApplyPatch } from "../builtins/agent/src/patch";

it("formats occupied bytes and the cloud creation threshold in matching units", () => {
    expect(formatStorageBytes(0)).toBe("0 B");
    expect(formatStorageBytes(1536)).toBe("1.5 KiB");
    expect(formatStorageBytes(10 * 1024 ** 3)).toBe("10 GiB");
});

function makeMessage(overrides: Partial<ChatMessage> = {}): ChatMessage {
    return {
        id: "msg-1",
        role: 2,
        content: "hello",
        created_at: new Date(2026, 10, 26, 10, 0, 0).getTime(),
        status: 2,
        run_id: "run-1",
        error: null,
        ret: 1,
        tool_calls: [],
        reasoning: [],
        replies: [],
        ...overrides,
    };
}

function makeSession(
    id: string,
    overrides: Partial<Omit<ChatSession, "session">> & {
        session?: Partial<ChatSession["session"]>;
    } = {},
): ChatSession {
    const { session: sessionOverrides, ...rest } = overrides;
    return {
        model_id: "default",
        permission_model_id: "perm",
        execution_target: null,
        ...rest,
        session: {
            id,
            title: `会话 ${id}`,
            updated_at: new Date(2026, 10, 26, 10, 0, 0).getTime(),
            revision: 1,
            messages: [],
            run_id: "",
            cancelling: false,
            ...sessionOverrides,
        },
    };
}

function makeToolCall(overrides: Partial<ToolCall> = {}): ToolCall {
    return {
        id: "tool-1",
        name: "exec_command",
        arguments: "{}",
        status: "completed",
        permission_reason: "",
        permission_mode: "default",
        output: "",
        truncated: false,
        changed_files: [],
        error: "",
        process_id: "",
        run_id: "run-1",
        working_directory: "",
        position: 0,
        ...overrides,
    };
}

describe("agent UI presentation helpers", () => {
    const now = new Date(2026, 10, 26, 14, 30, 0).getTime();

    it("orders assistant parts and groups tools from the same response", () => {
        const message = makeMessage({
            reasoning: [
                {
                    id: "first",
                    text: "先查看",
                    position: 1,
                    status: "completed",
                    run_id: "run-1",
                    model_id: "default",
                },
                {
                    id: "second",
                    text: "再核对",
                    position: 4,
                    status: "completed",
                    run_id: "run-1",
                    model_id: "default",
                },
            ],
            tool_calls: [
                makeToolCall({ id: "read", position: 3 }),
                makeToolCall({ id: "list", position: 3 }),
                makeToolCall({ id: "verify", position: 5 }),
                makeToolCall({ id: "finish", position: 6 }),
            ],
            replies: [
                { position: 7, text: "完成" },
                { position: 2, text: "开始检查" },
            ],
        });
        expect(
            assistantParts(message).map((part) => [
                part.position,
                part.kind,
                part.kind === "tools"
                    ? part.tools.map((tool) => tool.id)
                    : undefined,
            ]),
        ).toEqual([
            [1, "reasoning", undefined],
            [2, "reply", undefined],
            [3, "tools", ["read", "list"]],
            [4, "reasoning", undefined],
            [5, "tools", ["verify"]],
            [6, "tools", ["finish"]],
            [7, "reply", undefined],
        ]);
    });

    it("splits assistant parts into model steps", () => {
        const reasoning = (id: string, position: number) => ({
            id,
            text: "思考",
            position,
            status: "completed",
            run_id: "run-1",
            model_id: "default",
        });
        const message = makeMessage({
            reasoning: [
                reasoning("r1", 1),
                reasoning("r2", 4),
                reasoning("r3", 6),
                reasoning("r4", 7),
            ],
            tool_calls: [
                makeToolCall({ id: "t1", position: 3 }),
                makeToolCall({ id: "t2", position: 5 }),
                makeToolCall({ id: "t3", position: 8 }),
                makeToolCall({ id: "t4", position: 9 }),
            ],
            replies: [
                { position: 2, text: "开始检查" },
                { position: 10, text: "完成" },
                { position: 11, text: "补充说明" },
            ],
        });
        expect(
            assistantSteps(assistantParts(message)).map((step) =>
                step.map((part) => `${part.kind}@${part.position}`),
            ),
        ).toEqual([
            ["reasoning@1", "reply@2", "tools@3"],
            ["reasoning@4", "tools@5"],
            ["reasoning@6"],
            ["reasoning@7", "tools@8"],
            ["tools@9"],
            ["reply@10"],
            ["reply@11"],
        ]);
    });

    it("returns no steps for an empty assistant message", () => {
        expect(assistantSteps([])).toEqual([]);
    });

    it.each([
        ["未获得本次授权", "", "权限拒绝 · 未获得本次授权"],
        ["未获得本次授权", "历史错误", "权限拒绝 · 未获得本次授权"],
        ["", "历史错误", "权限拒绝 · 历史错误"],
    ])(
        "presents a denial as a tool failure (%s / %s)",
        (reason, error, errorMessage) => {
            const denied = presentToolCall(
                makeToolCall({
                    status: "denied",
                    permission_reason: reason,
                    error,
                }),
            );
            expect(denied).toMatchObject({
                status: "error",
                statusLabel: "执行失败",
                errorMessage,
                failureReason: "权限拒绝",
            });
        },
    );

    it("maps permission decision and reason only when judged", () => {
        const allowed = presentToolCall(
            makeToolCall({
                status: "completed",
                permission_allowed: true,
                permission_reason: " 合理 ",
            }),
        );
        expect(allowed.permission).toEqual({
            allowed: true,
            reason: "合理",
        });

        const denied = presentToolCall(
            makeToolCall({
                status: "denied",
                permission_allowed: false,
                permission_reason: "越权",
            }),
        );
        expect(denied.permission).toEqual({
            allowed: false,
            reason: "越权",
        });

        const unjudged = presentToolCall(
            makeToolCall({
                status: "cancelled",
                permission_reason: "未记录判定",
            }),
        );
        expect(unjudged.permission).toBeUndefined();
    });

    it("maps connection states and gives syncing priority", () => {
        expect(connectionStatusMeta("online", false)).toMatchObject({
            label: "已连接",
            dotVariant: "success",
            pulsing: false,
        });
        expect(connectionStatusMeta("online", true)).toMatchObject({
            label: "同步会话",
            dotVariant: "accent",
            badgeVariant: "info",
            pulsing: true,
        });
        expect(connectionStatusMeta("connecting").badgeVariant).toBe("info");
        expect(connectionStatusMeta("retrying").dotVariant).toBe("warning");
        expect(connectionStatusMeta("unavailable").label).toBe("服务已下线");
        expect(connectionStatusMeta("error").dotVariant).toBe("error");
        expect(connectionStatusMeta("offline").dotVariant).toBe("neutral");
    });

    it("groups by project identity, sorts activity, and searches child sessions", () => {
        const dir = {
            device_id: "mac",
            workspace_id: "one",
            directory: "/work/demo",
            platform: "macos",
        };
        const a = makeSession("a", {
            cloud_project: "demo",
            session: { updated_at: 4 },
        });
        const b = makeSession("b", {
            cloud_project: "demo",
            session: { updated_at: 2 },
        });
        const c = makeSession("c", {
            execution_target: dir,
            session: { updated_at: 3 },
        });
        const groups = (query: string) =>
            groupSessionsByProject([b, c, a], ["demo", "空项目"], [dir], query);
        expect(
            groups("").map((g) => g.sessions.map((s) => s.session.id)),
        ).toEqual([["a", "b"], ["c"], []]);
        expect(groups("demo")).toHaveLength(2);
        expect(groups("会话 b")[0].sessions).toEqual([b]);
        expect(groups("缺失")).toEqual([]);
        const projects = [
            {
                id: "cloud-instance",
                cloud_project: "demo",
                display_name: "重命名",
                pinned: true,
            },
        ];
        const renamed = groupSessionsByProject(
            [a, b, c],
            ["demo"],
            [dir],
            "重命名",
            "mac",
            [],
            projects,
        );
        expect(renamed.map((g) => [g.name, g.project?.id])).toEqual([
            ["重命名", "demo"],
        ]);
        const filtered = groupSessionsByProject(
            [a, b, c],
            ["demo"],
            [dir],
            "会话 b",
            "mac",
            [],
            projects,
        );
        expect(filtered[0].sessionCount).toBe(2);
        expect(filtered[0].sessions).toEqual([b]);
        expect(sortSessions([b, c, a])).toEqual([a, c, b]);
    });
    it("distinguishes local, remote, and cloud groups without leaking raw device ids", () => {
        const localTarget: ExecutionTarget = {
            device_id: "mac-local",
            workspace_id: "ws-local",
            directory: "/work/skynet_agent",
            platform: "macos",
        };
        const remoteTarget: ExecutionTarget = {
            device_id: "mac-studio-raw-id",
            workspace_id: "ws-remote",
            directory: "/work/skynet_agent",
            platform: "macos",
        };
        const localChat = makeSession("s-local", {
            execution_target: localTarget,
            session: { updated_at: 4 },
        });
        const remoteChat = makeSession("s-remote", {
            execution_target: remoteTarget,
            session: { updated_at: 3 },
        });
        const groups = groupSessionsByProject(
            [localChat, remoteChat],
            ["云端演示"],
            [],
            "",
            "mac-local",
            [
                {
                    id: "mac-studio-raw-id",
                    name: "Studio Mac",
                    online: true,
                    remote_enabled: true,
                },
            ],
        );
        const localGroup = groups.find((item) => item.kind === "local");
        const remoteGroup = groups.find((item) => item.kind === "remote");
        const cloudGroup = groups.find((item) => item.kind === "cloud");
        expect(localGroup).toMatchObject({
            name: "skynet_agent · 此计算机",
            detail: "/work/skynet_agent",
            selectable: false,
        });
        expect(remoteGroup).toMatchObject({
            name: "skynet_agent · Studio Mac",
            detail: "Studio Mac · /work/skynet_agent",
            selectable: false,
        });
        expect(remoteGroup?.name).not.toContain("mac-studio-raw-id");
        expect(cloudGroup).toMatchObject({
            selectable: true,
            project: { location: "cloud", id: "云端演示" },
        });
    });
    it("disambiguates duplicate directory basenames using shortest unique parent path", () => {
        const wsA: ExecutionTarget = {
            device_id: "mac-local",
            workspace_id: "ws-a",
            directory: "/private/tmp/alpha-run/workspace",
            platform: "macos",
        };
        const wsB: ExecutionTarget = {
            device_id: "mac-local",
            workspace_id: "ws-b",
            directory: "/private/tmp/beta-run/workspace",
            platform: "macos",
        };
        const wsC: ExecutionTarget = {
            device_id: "mac-local",
            workspace_id: "ws-c",
            directory: "/Users/alice/team/app",
            platform: "macos",
        };
        const wsD: ExecutionTarget = {
            device_id: "mac-local",
            workspace_id: "ws-d",
            directory: "/Users/bob/team/app",
            platform: "macos",
        };
        const groups = groupSessionsByProject(
            [],
            ["app"],
            [wsA, wsB, wsC, wsD],
            "",
            "mac-local",
        );
        const names = groups.map((group) => group.name);
        expect(names).toContain("workspace · alpha-run");
        expect(names).toContain("workspace · beta-run");
        expect(names).toContain("app · alice/team");
        expect(names).toContain("app · bob/team");
        expect(names).toContain("app · 云端");
    });
    it("validates and trims cloud project names and blocks duplicates", () => {
        expect(validateCloudProjectName("  项目 A  ", ["演示"])).toEqual({
            value: "项目 A",
            error: "",
        });
        expect(validateCloudProjectName("   ", ["演示"]).error).toContain(
            "有效",
        );
        expect(validateCloudProjectName("..", ["演示"]).error).toContain(
            "有效",
        );
        expect(validateCloudProjectName("a/b", ["演示"]).error).toContain(
            "有效",
        );
        expect(validateCloudProjectName(" 演示 ", ["演示"]).error).toContain(
            "已存在",
        );
    });
    it("classifies session status dot priority", () => {
        expect(
            sessionStatusKind(
                makeSession("run", {
                    read_only: true,
                    session: { run_id: "run-9" },
                }),
            ),
        ).toBe("running");
        expect(
            sessionStatusKind(
                makeSession("err", {
                    session: {
                        messages: [
                            makeMessage({ id: "u1", role: 1, status: 2 }),
                            makeMessage({ id: "a1", role: 2, status: 4 }),
                        ],
                    },
                }),
            ),
        ).toBe("error");
        expect(
            sessionStatusKind(
                makeSession("recovered", {
                    session: {
                        messages: [
                            makeMessage({ id: "a1", role: 2, status: 4 }),
                            makeMessage({ id: "a2", role: 2, status: 2 }),
                        ],
                    },
                }),
            ),
        ).toBeNull();
        expect(sessionStatusKind(makeSession("ro", { read_only: true }))).toBe(
            "warning",
        );
        expect(
            sessionStatusKind(makeSession("nw", { needs_workspace: true })),
        ).toBe("warning");
        const localTarget: ExecutionTarget = {
            device_id: "mac-1",
            workspace_id: "ws-1",
            directory: "/work/demo",
            platform: "macos",
        };
        const localContext = {
            deviceId: "mac-1",
            name: "Mac",
            authorizationId: "auth-1",
            remoteEnabled: false,
            workspaces: [],
        };
        const revokedLocal = makeSession("revoked", {
            execution_target: localTarget,
        });
        expect(sessionStatusKind(revokedLocal, localContext)).toBe("warning");
        expect(
            projectGroupStatusKind(
                [
                    revokedLocal,
                    makeSession("err", {
                        session: {
                            messages: [makeMessage({ role: 2, status: 4 })],
                        },
                    }),
                ],
                localContext,
            ),
        ).toBe("error");
        expect(
            projectGroupStatusKind([
                makeSession("err", {
                    session: {
                        messages: [makeMessage({ role: 2, status: 4 })],
                    },
                }),
                makeSession("run", { session: { run_id: "run-1" } }),
            ]),
        ).toBe("running");
    });

    it("computes message date dividers and formatted labels across days and years", () => {
        const day1Morning = makeMessage({
            id: "1",
            created_at: new Date(2026, 10, 25, 9, 0, 0).getTime(),
        });
        const day1Night = makeMessage({
            id: "2",
            created_at: new Date(2026, 10, 25, 22, 0, 0).getTime(),
        });
        const day2 = makeMessage({
            id: "3",
            created_at: new Date(2026, 10, 26, 8, 0, 0).getTime(),
        });
        const invalid = makeMessage({ id: "0", created_at: 0 });

        expect(shouldShowDateDivider(undefined, invalid)).toBe(false);
        expect(shouldShowDateDivider(undefined, day1Morning)).toBe(true);
        expect(shouldShowDateDivider(invalid, day1Morning)).toBe(true);
        expect(shouldShowDateDivider(day1Morning, day1Night)).toBe(false);
        expect(shouldShowDateDivider(day1Night, day2)).toBe(true);

        expect(messageDateLabel(0, now)).toBeNull();
        expect(messageDateLabel(day2.created_at, now)).toBe("今天");
        expect(messageDateLabel(day1Morning.created_at, now)).toBe("昨天");
        expect(
            messageDateLabel(new Date(2026, 2, 5, 10, 0, 0).getTime(), now),
        ).toBe("3月5日");
        expect(
            messageDateLabel(new Date(2025, 11, 31, 10, 0, 0).getTime(), now),
        ).toBe("2025年12月31日");
    });

    it("formats workspace basenames and target labels", () => {
        expect(directoryBasename("/Users/dev/project///")).toBe("project");
        expect(directoryBasename("/")).toBe("/");
        const local: ExecutionTarget[] = [
            {
                device_id: "mac",
                workspace_id: "ws-1",
                directory: "/Users/dev/skynet_agent/",
                platform: "macos",
            },
        ];
        expect(
            formatWorkspaceLabel(makeSession("1", { cloud_project: "演示" })),
        ).toBe("云端 · 演示");
        const chat = makeSession("1", { execution_target: local[0] });
        expect(formatWorkspaceLabel(chat, "mac")).toBe(
            "此计算机 · skynet_agent",
        );
        expect(formatWorkspaceLabel(chat, "other")).toBe(
            "远程桌面 · skynet_agent",
        );
        expect(
            formatWorkspaceLabel(chat, "other", [
                {
                    id: "mac",
                    name: "开发机",
                    online: true,
                    remote_enabled: true,
                },
            ]),
        ).toBe("开发机 · skynet_agent");
    });

    it("previews each file in a Codex patch and keeps its original hunk anchors for copying", () => {
        const patch = [
            "*** Begin Patch",
            "*** Update File: src/manifest.json",
            "*** Move to: config/manifest.json",
            '@@   "name": "Agent",',
            '    "settings": {',
            '-    "version": "1.3.6",',
            '+    "version": "1.3.7",',
            "@@",
            "--- a line starting with two minuses",
            "+++ a line starting with two pluses",
            "*** End of File",
            "*** Add File: src/new file.ts",
            "+const ok = true;",
            "+",
            "+  ",
            "*** Delete File: src/old.ts",
            "*** End Patch",
            "",
        ].join("\r\n");

        const files = parseApplyPatch(patch);
        expect(files).toMatchObject([
            {
                operation: "Update",
                path: "src/manifest.json",
                moveTo: "config/manifest.json",
                additions: 2,
                deletions: 2,
                code: [
                    '    "settings": {',
                    '-    "version": "1.3.6",',
                    '+    "version": "1.3.7",',
                    " …",
                    "--- a line starting with two minuses",
                    "+++ a line starting with two pluses",
                ].join("\n"),
            },
            {
                operation: "Add",
                path: "src/new file.ts",
                additions: 3,
                deletions: 0,
                code: "+const ok = true;\n+\n+  ",
            },
            {
                operation: "Delete",
                path: "src/old.ts",
                additions: 0,
                deletions: 0,
                code: "",
                patch: "*** Begin Patch\n*** Delete File: src/old.ts\n*** End Patch",
            },
        ]);
        expect(files?.map((file) => parseApplyPatch(file.patch))).toEqual(
            files?.map((file) => [file]),
        );
        expect(files?.[0].patch).toBe(
            patch.replace(/\r\n/g, "\n").split("*** Add File:")[0] +
                "*** End Patch",
        );
    });

    it("starts with the patch summary visible and the file diff collapsed", () => {
        const tool = makeToolCall({
            name: "apply_patch",
            arguments: JSON.stringify({
                patch: "*** Begin Patch\n*** Update File: TODO\n@@\n keep\n+inserted\n*** End Patch",
            }),
            patch_diffs: [
                {
                    path: "TODO",
                    operation: "update",
                    unified_diff: "@@ -5,2 +5,3 @@\n keep\n+inserted\n next\n",
                },
            ],
        });
        const html = renderToStaticMarkup(
            createElement(MessageRow, {
                message: makeMessage({ content: "", tool_calls: [tool] }),
                canRetry: false,
                onRetry: () => {},
            }),
        );
        expect(html).toContain("apply_patch");
        expect(html).toContain("TODO");
        expect(html).toContain('aria-expanded="false"');
        expect(html).not.toContain("agent-applied-diff");
        expect(html).not.toContain("inserted");
    });

    it("prefers the written diff and numbers each hunk in the right file", () => {
        const patch =
            "*** Begin Patch\n*** Update File: report.md\n@@\n-| category |\n+dingdalong\n+| category |\n@@\n-old\n+new\n*** End Patch";
        const tool = makeToolCall({
            name: "apply_patch",
            arguments: JSON.stringify({ patch }),
            patch_diffs: [
                {
                    path: "report.md",
                    operation: "update",
                    unified_diff:
                        "@@ -5,2 +5,3 @@\n heading\n+dingdalong\n | category |\n" +
                        "@@ -10,2 +11,2 @@\n-old\n+new\n following\n",
                },
            ],
        });
        expect(presentToolCall(tool)).toMatchObject({
            additions: 2,
            deletions: 1,
            appliedPatchFiles: [
                {
                    copyText: patch,
                    hunks: [
                        [
                            { kind: "context", number: 5, text: "heading" },
                            { kind: "add", number: 6, text: "dingdalong" },
                            {
                                kind: "context",
                                number: 7,
                                text: "| category |",
                            },
                        ],
                        [
                            { kind: "delete", number: 10, text: "old" },
                            { kind: "add", number: 11, text: "new" },
                            { kind: "context", number: 12, text: "following" },
                        ],
                    ],
                },
            ],
        });
        expect(presentToolCall({ ...tool, patch_diffs: [] })).toMatchObject({
            additions: 3,
            deletions: 2,
            patchFiles: [
                {
                    code: "-| category |\n+dingdalong\n+| category |\n …\n-old\n+new",
                },
            ],
        });
    });

    it("shows zero changes for a no-op and preserves old coordinates for a deleted file", () => {
        const tool = makeToolCall({
            name: "apply_patch",
            arguments: JSON.stringify({
                patch: "*** Begin Patch\n*** Update File: same.md\n@@\n-x\n+x\n*** Delete File: gone.md\n*** End Patch",
            }),
            patch_diffs: [
                { path: "same.md", operation: "update", unified_diff: "" },
                {
                    path: "gone.md",
                    operation: "delete",
                    unified_diff:
                        "@@ -1,1 +0,0 @@\n-line\n\\ No newline at end of file\n",
                },
            ],
        });
        expect(presentToolCall(tool)).toMatchObject({
            additions: undefined,
            deletions: 1,
            appliedPatchFiles: [
                { path: "same.md", hunks: [], additions: 0, deletions: 0 },
                {
                    path: "gone.md",
                    hunks: [[{ kind: "delete", number: 1, text: "line" }]],
                },
            ],
        });
        expect(
            presentToolCall({
                ...tool,
                patch_diffs: [
                    {
                        path: "same.md",
                        operation: "update",
                        unified_diff: "@@ -1,2 +1,1 @@\n-x\n+x\n",
                    },
                ],
            }).patchFiles?.[0],
        ).toMatchObject({ path: "same.md", code: "-x\n+x" });
    });

    it("shows a move without content and counts it as one file", () => {
        const patch =
            "*** Begin Patch\n*** Update File: a.ts\n*** Move to: b.ts\n*** End Patch";
        const presentation = presentToolCall(
            makeToolCall({
                name: "apply_patch",
                arguments: JSON.stringify({ patch }),
                changed_files: ["/repo/b.ts", "/repo/a.ts"],
            }),
        );
        expect(presentation).toMatchObject({
            target: "a.ts → b.ts",
            patchFiles: [{ path: "a.ts", moveTo: "b.ts", code: "", patch }],
        });
        expect(
            parseApplyPatch(
                "*** Begin Patch\n*** Add File: empty.txt\n*** End Patch",
            ),
        ).toMatchObject([
            {
                operation: "Add",
                path: "empty.txt",
                code: "",
                additions: 0,
                deletions: 0,
            },
        ]);
    });

    it.each([
        "",
        "*** Begin Patch\n*** Add File: a.txt\n+unfinished",
        "*** Begin Patch\n*** Add File: a.txt\n+valid\n*** Update File: b.txt\n@@\n*** End Patch",
        "*** Begin Patch\n*** Delete File: a.txt\n-unsupported body\n*** End Patch",
        "*** Begin Patch\n*** Add File: a.txt\n+x\n*** End Patch\ntrailing text",
    ])("keeps an incomplete or malformed patch as raw input (%j)", (patch) => {
        const presentation = presentToolCall(
            makeToolCall({
                name: "apply_patch",
                arguments: JSON.stringify({ patch }),
                status: "failed",
                error: "无法执行补丁",
            }),
        );
        expect(presentation).toMatchObject({
            status: "error",
            failureReason: "无法执行补丁",
            patchFiles: undefined,
            detailCode: { title: "原始补丁", code: patch },
        });
    });

    it("presents exec_command, apply_patch, write_stdin, and malformed arguments safely", () => {
        const exec = presentToolCall(
            makeToolCall({
                name: "exec_command",
                arguments: JSON.stringify({
                    cmd: "git status --short\ngit diff",
                    justification: "检查工作区",
                }),
                permission_mode: "require_escalated",
                working_directory: "/Users/dev/skynet_agent",
            }),
        );
        expect(exec).toMatchObject({
            status: "complete",
            statusLabel: "已完成",
            target: "git status --short",
            node: "沙盒外",
            justification: "检查工作区",
            detailCode: {
                title: "执行命令",
                language: "bash",
                code: "git status --short\ngit diff",
            },
        });

        const sandboxedExec = presentToolCall(
            makeToolCall({
                name: "exec_command",
                arguments: JSON.stringify({ cmd: "pwd" }),
                working_directory: "/workspace",
                status: "running",
            }),
        );
        expect(sandboxedExec.node).toBe("workspace");
        expect(sandboxedExec.status).toBe("running");

        const patchCall = presentToolCall(
            makeToolCall({
                name: "apply_patch",
                arguments: JSON.stringify({
                    patch: "*** Begin Patch\n*** Update File: a.ts\n@@\n-x\n+y\n+z\n*** Update File: b.ts\n@@\n+w\n*** End Patch",
                }),
            }),
        );
        expect(patchCall).toMatchObject({
            target: "a.ts 等 2 个文件",
            additions: 3,
            deletions: 1,
            patchFiles: [
                {
                    path: "a.ts",
                    additions: 2,
                    deletions: 1,
                    code: "-x\n+y\n+z",
                },
                { path: "b.ts", additions: 1, deletions: 0, code: "+w" },
            ],
        });

        const stdinWrite = presentToolCall(
            makeToolCall({
                name: "write_stdin",
                arguments: JSON.stringify({
                    session_id: 42,
                    chars: "npm test\n",
                }),
            }),
        );
        expect(stdinWrite).toMatchObject({
            target: "输入 → 会话 42 · npm test",
            terminalSessionId: "42",
            detailCode: {
                title: "终端输入",
                language: "plaintext",
                code: "npm test\n",
            },
        });

        const stdinPoll = presentToolCall(
            makeToolCall({
                name: "write_stdin",
                arguments: JSON.stringify({ session_id: "term-7", chars: "" }),
            }),
        );
        expect(stdinPoll.target).toBe("读取输出 · 会话 term-7");
        expect(stdinPoll.detailCode).toBeUndefined();

        const malformed = presentToolCall(
            makeToolCall({
                name: "custom_tool",
                arguments: "{not-json",
                status: "denied",
                working_directory: "/repo",
            }),
        );
        expect(malformed).toMatchObject({
            status: "error",
            statusLabel: "执行失败",
            failureReason: "权限拒绝",
            target: "/repo",
            detailCode: {
                title: "调用参数",
                language: "json",
                code: "{not-json",
            },
        });
    });
});
