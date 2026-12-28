import { readFileSync } from "node:fs";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { MessageRow, PatchFileDiff } from "../builtins/agent/src/Messages";
import {
    RollbackDialog,
    canSubmitRollbackPreview,
    formatSkippedReasonLabel,
} from "../builtins/agent/src/RollbackDialog";
import {
    formatChangesCountLabel,
    projectChangesDiffCacheKey,
} from "../builtins/agent/src/ProjectChanges";
import {
    hasUnconfirmedActiveExec,
    isImplementEntered,
    legalRecoveryOptions,
    parseProposalPayload,
    taskKanbanColumnId,
} from "../builtins/agent/src/workbench/workbenchHelpers";
import { FilePreviewDialog } from "../builtins/agent/src/FilePreviewDialog";
import { PlanBar } from "../builtins/agent/src/PlanBar";
import { TaskPanel } from "../builtins/agent/src/TaskPanel";
import { UsageStatsSettings } from "../builtins/agent/src/UsageStatsSettings";
import {
    ContextUsageRing,
    ModelControl,
} from "../builtins/agent/src/ModelControl";
import { QuestionCard } from "../builtins/agent/src/QuestionCard";
import { WelcomeView } from "../builtins/agent/src/WelcomeView";
import { validateCustomSkillDraft } from "../builtins/agent/src/CustomSkillsSettings";
import {
    CliAuthSettings,
    cliAuthStatusMeta,
    formatCliAuthMode,
    validateAdcJsonInput,
    validateApiKeyInput,
    validateCallbackCodeInput,
} from "../builtins/agent/src/CliAuthSettings";
import { initialAgentState } from "@skynet/agent-client";
import {
    alignMonitorEffort,
    composeModelId,
    effortsForMonitorModel,
    initialModelRows,
    initialProviderDrafts,
    ModelProviderSettings,
    parseContextWindow,
    parseMaxConcurrentRequests,
    serializeProviderInputs,
} from "../builtins/agent/src/ModelProviderSettings";
import { isChatVideoCandidate } from "../builtins/agent/src/image-compress";
import { describe, expect, it } from "vitest";
import type {
    ChatMessage,
    ChatSession,
    ToolCall,
} from "@skynet/agent-client/types";
import {
    STARTER_PROMPTS,
    appendStarterPromptToDraft,
    assistantParts,
    assistantSteps,
    buildAttachmentUploadUrl,
    buildContinueExecutionPrompt,
    buildFileArchiveUrl,
    buildFileContentUrl,
    buildFileDeleteUrl,
    buildFileListUrl,
    buildFileMkdirUrl,
    buildProjectChangeDiffUrl,
    buildProjectUploadUrl,
    compressAssistantParts,
    connectionStatusMeta,
    directoryBasename,
    findLastValidForkAnchor,
    formatAttachmentMeta,
    formatCompactionLabel,
    formatContextUsageTooltip,
    formatFileMtime,
    formatModelCapabilities,
    formatReasoningEffort,
    formatStorageBytes,
    formatTaskDuration,
    formatTaskKind,
    formatTaskStatus,
    formatToolImageName,
    formatUsagePurposeLabel,
    groupSessionsByProject,
    inferCodeLanguage,
    isCompressibleSuccessTool,
    isPresetStarterDraft,
    isPreviewableImageName,
    isValidTimestampMs,
    messageDateLabel,
    parseSafeHttpUrl,
    partitionToolCalls,
    presentToolCall,
    projectGroupStatusKind,
    selectVisibleGroupSessions,
    selectVisibleProjectGroups,
    sessionStatusKind,
    shouldShowDateDivider,
    sortSessions,
    truncateLine,
    truncatePathMiddle,
    validateCloudProjectName,
    validateProjectDisplayName,
} from "../builtins/agent/src/format";
import {
    REASONING_EFFORTS,
    compactionTriggerTokens,
    computeContextUsage,
    resolveReasoningEffort,
} from "@skynet/agent-client/selectors";
import {
    CHAT_IMAGE_MAX_SIDE,
    computeScaledDimensions,
    isGifFile,
    prepareChatImageForUpload,
    replaceImageExtensionToJpg,
    shouldCompressChatImage,
} from "../builtins/agent/src/image-compress";
import { parseApplyPatch } from "../builtins/agent/src/patch";

it("formats occupied bytes and the cloud creation threshold in matching units", () => {
    expect(formatStorageBytes(0)).toBe("0 B");
    expect(formatStorageBytes(1536)).toBe("1.5 KiB");
    expect(formatStorageBytes(10 * 1024 ** 3)).toBe("10 GiB");
    expect(formatStorageBytes(-1)).toBe("—");
    expect(formatStorageBytes(Number.NaN)).toBe("—");
    expect(formatStorageBytes(Number.POSITIVE_INFINITY)).toBe("—");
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
            label: "同步中",
            dotVariant: "accent",
            badgeVariant: "info",
            pulsing: true,
        });
        expect(connectionStatusMeta("connecting").badgeVariant).toBe("info");
        expect(connectionStatusMeta("restoring").label).toBe("恢复中");
        expect(connectionStatusMeta("retrying")).toMatchObject({
            label: "重连中",
            dotVariant: "warning",
        });
        expect(connectionStatusMeta("unavailable").label).toBe("服务不可用");
        expect(connectionStatusMeta("error").dotVariant).toBe("error");
        expect(connectionStatusMeta("offline").dotVariant).toBe("neutral");
    });

    it("compresses consecutive completed non-risk tools after completion and stops at boundaries", () => {
        const read1 = makeToolCall({
            id: "r1",
            name: "read_file",
            position: 1,
            arguments: JSON.stringify({ path: "a.ts" }),
        });
        const grep2 = makeToolCall({
            id: "g2",
            name: "grep_search",
            position: 2,
            arguments: JSON.stringify({ pattern: "foo" }),
        });
        const failed = makeToolCall({
            id: "f3",
            name: "exec_command",
            position: 2,
            status: "failed",
            error: "exit 1",
        });
        const denied = makeToolCall({
            id: "d4",
            name: "exec_command",
            position: 3,
            status: "denied",
            permission_allowed: false,
            permission_reason: "未授权",
        });
        const patch = makeToolCall({
            id: "p5",
            name: "apply_patch",
            position: 4,
            changed_files: ["src/a.ts"],
        });
        const ask = makeToolCall({
            id: "q6",
            name: "ask_user",
            position: 5,
        });
        const deploy = makeToolCall({
            id: "dep7",
            name: "deploy_test_app",
            position: 6,
        });
        const changedExec = makeToolCall({
            id: "c8",
            name: "exec_command",
            position: 7,
            changed_files: ["out.txt"],
        });
        const find9 = makeToolCall({
            id: "f9",
            name: "find_files",
            position: 8,
        });
        const read10 = makeToolCall({
            id: "r10",
            name: "read_file",
            position: 9,
        });

        expect(isCompressibleSuccessTool(read1)).toBe(true);
        expect(isCompressibleSuccessTool(failed)).toBe(false);
        expect(isCompressibleSuccessTool(denied)).toBe(false);
        expect(isCompressibleSuccessTool(patch)).toBe(false);
        expect(isCompressibleSuccessTool(ask)).toBe(false);
        expect(isCompressibleSuccessTool(deploy)).toBe(false);
        expect(isCompressibleSuccessTool(changedExec)).toBe(false);

        // partitionToolCalls keeps failed/denied isolated from adjacent successes
        expect(
            partitionToolCalls([read1, grep2, failed, find9]).map((seg) => ({
                compressible: seg.compressible,
                ids: seg.tools.map((t) => t.id),
            })),
        ).toEqual([
            { compressible: true, ids: ["r1", "g2"] },
            { compressible: false, ids: ["f3"] },
            { compressible: true, ids: ["f9"] },
        ]);

        const parts = assistantParts(
            makeMessage({
                tool_calls: [
                    read1,
                    grep2,
                    failed,
                    denied,
                    patch,
                    ask,
                    deploy,
                    changedExec,
                    find9,
                    read10,
                ],
                replies: [{ position: 10, text: "已核对完毕" }],
            }),
        );

        // While streaming, every tool stays individual so live steps never collapse prematurely
        const live = compressAssistantParts(parts, true);
        expect(
            live
                .filter((p) => p.kind === "tools")
                .map((p) =>
                    p.kind === "tools" ? p.tools.map((t) => t.id) : [],
                ),
        ).toEqual([
            ["r1"],
            ["g2"],
            ["f3"],
            ["d4"],
            ["p5"],
            ["q6"],
            ["dep7"],
            ["c8"],
            ["f9"],
            ["r10"],
        ]);

        // After completion, consecutive compressible calls merge across adjacent tool positions
        // while stopping immediately at failure, denial, patch, ask_user, deploy, or changed_files
        const settled = compressAssistantParts(parts, false);
        expect(
            settled.map((p) =>
                p.kind === "tools"
                    ? `tools:${p.compressed ? "group" : "keep"}:${p.tools.map((t) => t.id).join("+")}`
                    : p.kind,
            ),
        ).toEqual([
            "tools:group:r1+g2",
            "tools:keep:f3",
            "tools:keep:d4",
            "tools:keep:p5",
            "tools:keep:q6",
            "tools:keep:dep7",
            "tools:keep:c8",
            "tools:group:f9+r10",
            "reply",
        ]);

        // Reply or reasoning between two compressible calls stops merging
        const splitByText = compressAssistantParts(
            assistantParts(
                makeMessage({
                    tool_calls: [read1, read10],
                    replies: [{ position: 5, text: "中间说明" }],
                }),
            ),
            false,
        );
        expect(
            splitByText.map((p) =>
                p.kind === "tools"
                    ? p.tools.map((t) => t.id).join("+")
                    : p.kind,
            ),
        ).toEqual(["r1", "reply", "r10"]);

        // Rendered MessageRow collapses consecutive successes into a single group while keeping denied visible
        const html = renderToStaticMarkup(
            createElement(MessageRow, {
                message: makeMessage({
                    status: 2,
                    content: "完成",
                    tool_calls: [read1, grep2, denied],
                }),
                canRetry: false,
                onRetry: () => {},
            }),
        );
        const toolCallBlocks = html.match(/class="astryx-chat-tool-calls/g);
        expect(toolCallBlocks).toHaveLength(2);
        expect(html).toContain("read_file");
        expect(html).toContain("grep_search");
        expect(html).toContain("权限拒绝 · 未授权");
    });

    it("groups by project identity, sorts activity, and searches child sessions", () => {
        const a = makeSession("a", {
            cloud_project: "demo",
            session: { updated_at: 4 },
        });
        const b = makeSession("b", {
            cloud_project: "demo",
            session: { updated_at: 2 },
        });
        const c = makeSession("c", {
            cloud_project: "other",
            session: { updated_at: 3 },
        });
        const baseProjects = [
            { id: "p-demo", cloud_project: "demo" },
            { id: "p-other", cloud_project: "other" },
            { id: "p-empty", cloud_project: "空项目" },
        ];
        const groups = (query: string) =>
            groupSessionsByProject([b, c, a], baseProjects, query);
        expect(
            groups("").map((g) => g.sessions.map((s) => s.session.id)),
        ).toEqual([["a", "b"], ["c"], []]);
        expect(groups("demo")).toHaveLength(1);
        expect(groups("会话 b")[0].sessions).toEqual([b]);
        expect(groups("缺失")).toEqual([]);
        const projects = [
            {
                id: "cloud-instance",
                cloud_project: "demo",
                display_name: "重命名",
                pinned: true,
            },
            {
                id: "cloud-other",
                cloud_project: "other",
            },
        ];
        const renamed = groupSessionsByProject([a, b, c], projects, "重命名");
        expect(renamed.map((g) => [g.name, g.project])).toEqual([
            ["重命名", "demo"],
        ]);
        const filtered = groupSessionsByProject([a, b, c], projects, "会话 b");
        expect(filtered[0].sessionCount).toBe(2);
        expect(filtered[0].sessions).toEqual([b]);
        expect(sortSessions([b, c, a])).toEqual([a, c, b]);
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
        const missingWorkspace = makeSession("nw", { needs_workspace: true });
        expect(sessionStatusKind(missingWorkspace)).toBe("warning");
        expect(
            projectGroupStatusKind([
                missingWorkspace,
                makeSession("err", {
                    session: {
                        messages: [makeMessage({ role: 2, status: 4 })],
                    },
                }),
            ]),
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

    it("formats directory basenames", () => {
        expect(directoryBasename("/Users/dev/project///")).toBe("project");
        expect(directoryBasename("/")).toBe("/");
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

    it("presents exec_command, apply_patch, and malformed arguments safely", () => {
        const exec = presentToolCall(
            makeToolCall({
                name: "exec_command",
                arguments: JSON.stringify({
                    cmd: "git status --short\ngit diff",
                }),
                working_directory: "/Users/dev/skynet_agent",
            }),
        );
        expect(exec).toMatchObject({
            status: "complete",
            statusLabel: "已完成",
            target: "git status --short",
            node: "skynet_agent",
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

    it.each<[string, Record<string, unknown>, string, string, string?]>([
        [
            "navigate",
            { action: "navigate", url: "http://127.0.0.1:4173/" },
            "浏览器",
            "打开 http://127.0.0.1:4173/",
            "json",
        ],
        [
            "snapshot",
            { action: "snapshot", frame: "SubApp" },
            "浏览器 · SubApp",
            "查看页面快照",
            "json",
        ],
        [
            "click",
            { action: "click", ref: "e3", frame: "Agent" },
            "浏览器 · Agent",
            "点击 @e3",
            "json",
        ],
        [
            "double click",
            { action: "click", ref: "@e4", double_click: true },
            "浏览器",
            "双击 @e4",
            "json",
        ],
        [
            "right click",
            { action: "click", selector: "#menu", button: "right" },
            "浏览器",
            "右键点击 #menu",
            "json",
        ],
        [
            "fill",
            { action: "fill", ref: "e5", value: "Skynet" },
            "浏览器",
            "填写 @e5",
            "json",
        ],
        [
            "fill + submit",
            { action: "fill", ref: "e5", value: "Skynet", submit: true },
            "浏览器",
            "填写 @e5 并提交",
            "json",
        ],
        [
            "press",
            { action: "press", key: "Enter" },
            "浏览器",
            "按键 Enter",
            "json",
        ],
        [
            "select",
            { action: "select", ref: "e6", value: "深色" },
            "浏览器",
            "选择 深色",
            "json",
        ],
        ["hover", { action: "hover", ref: "e7" }, "浏览器", "悬停 @e7", "json"],
        [
            "scroll element",
            { action: "scroll", ref: "e8" },
            "浏览器",
            "滚动到 @e8",
            "json",
        ],
        [
            "scroll page",
            { action: "scroll", delta_y: 400 },
            "浏览器",
            "滚动页面",
            "json",
        ],
        [
            "wait selector > text > url",
            { action: "wait", selector: "#ready", text: "完成", url: "/done" },
            "浏览器",
            "等待 #ready",
            "json",
        ],
        [
            "wait text > url",
            { action: "wait", text: "完成", url: "/done" },
            "浏览器",
            "等待文本「完成」",
            "json",
        ],
        [
            "wait url",
            { action: "wait", url: "/done" },
            "浏览器",
            "等待网址 /done",
            "json",
        ],
        [
            "wait default",
            { action: "wait", wait_ms: 500 },
            "浏览器",
            "等待页面",
            "json",
        ],
        [
            "screenshot path",
            { action: "screenshot", path: "shots/preview.jpg" },
            "浏览器",
            "截取截图 → shots/preview.jpg",
            "json",
        ],
        [
            "screenshot inline",
            { action: "screenshot" },
            "浏览器",
            "截取页面截图",
            "json",
        ],
        [
            "console",
            { action: "console", clear: true },
            "浏览器",
            "查看控制台日志",
            "json",
        ],
        [
            "evaluate",
            { action: "evaluate", script: "document.title" },
            "浏览器",
            "执行页面脚本",
            "javascript",
        ],
        [
            "viewport",
            { action: "viewport", width: 390, height: 844 },
            "浏览器",
            "调整视口 390×844",
            "json",
        ],
        ["close", { action: "close" }, "浏览器", "关闭浏览器会话", "json"],
    ])(
        "presents all 14 browser tool actions consistently (%s)",
        (_label, args, expectedNode, expectedTarget, expectedLanguage) => {
            const presented = presentToolCall(
                makeToolCall({
                    name: "browser",
                    arguments: JSON.stringify(args),
                }),
            );
            expect(presented.node).toBe(expectedNode);
            expect(presented.target).toBe(expectedTarget);
            expect(presented.detailCode?.language).toBe(expectedLanguage);
        },
    );

    it("presents read-only tools read_file, find_files, and grep_search clearly", () => {
        const readRange = presentToolCall(
            makeToolCall({
                name: "read_file",
                arguments: JSON.stringify({
                    path: "src/agent.lua",
                    start_line: 10,
                    end_line: 40,
                }),
            }),
        );
        expect(readRange.target).toBe("src/agent.lua:10-40");
        expect(readRange.detailCode?.title).toBe("读取文件");

        const readStart = presentToolCall(
            makeToolCall({
                name: "read_file",
                arguments: JSON.stringify({
                    path: "README.md",
                    start_line: 50,
                }),
            }),
        );
        expect(readStart.target).toBe("README.md:50-");

        const findDefault = presentToolCall(
            makeToolCall({
                name: "find_files",
                arguments: JSON.stringify({}),
            }),
        );
        expect(findDefault.target).toBe("工作区文件");
        expect(findDefault.detailCode?.title).toBe("查找文件");

        const findScoped = presentToolCall(
            makeToolCall({
                name: "find_files",
                arguments: JSON.stringify({ path: "server", glob: "*.lua" }),
            }),
        );
        expect(findScoped.target).toBe("*.lua · server");

        const grep = presentToolCall(
            makeToolCall({
                name: "grep_search",
                arguments: JSON.stringify({
                    pattern: "parallel_tool_calls",
                    path: "server/agent",
                    glob: "*.lua",
                }),
            }),
        );
        expect(grep.target).toBe("parallel_tool_calls · server/agent · *.lua");
        expect(grep.detailCode?.title).toBe("搜索代码");
    });

    it("renders provider-grouped model settings, provider-level reasoning efforts, remote model fetch list, and composite IDs", () => {
        const supportedModes = [
            {
                id: "openai_responses",
                label: "OpenAI Responses",
                default_reasoning_efforts: [...REASONING_EFFORTS],
                url_hint:
                    "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。",
            },
        ];
        const drafts = initialProviderDrafts(
            [
                {
                    id: "deepseek",
                    name: "DeepSeek",
                    api_mode: "openai_responses",
                    base_url: "https://example.org/v1",
                    api_key_configured: true,
                    reasoning_efforts: ["low", "high"],
                    models: [
                        {
                            id: "text-only",
                            name: "纯文本",
                            image_input: false,
                            context_window: 0,
                        },
                        {
                            id: "vision",
                            name: "视觉模型",
                            image_input: true,
                            context_window: 200000,
                        },
                    ],
                },
            ],
            supportedModes,
        );
        expect(drafts).toHaveLength(1);
        expect(drafts[0].reasoning_efforts).toEqual(["low", "high"]);
        expect(
            initialModelRows([
                { id: "text-only", name: "纯文本" },
                {
                    id: "vision",
                    name: "视觉模型",
                    image_input: true,
                    context_window: 200000,
                },
            ])[1].context_window,
        ).toBe("200000");
        expect(composeModelId("deepseek", "vision")).toBe("deepseek/vision");
        expect(serializeProviderInputs(drafts)).toEqual([
            {
                id: "deepseek",
                name: "DeepSeek",
                api_mode: "openai_responses",
                base_url: "https://example.org/v1",
                api_key: "",
                reasoning_efforts: ["low", "high"],
                models: [
                    {
                        id: "text-only",
                        name: "纯文本",
                        image_input: false,
                        web_search: false,
                        context_window: 0,
                    },
                    {
                        id: "vision",
                        name: "视觉模型",
                        image_input: true,
                        web_search: false,
                        context_window: 200000,
                    },
                ],
            },
        ]);

        expect(parseContextWindow("")).toBe(0);
        expect(parseContextWindow("  ")).toBe(0);
        expect(parseContextWindow("128000")).toBe(128000);
        expect(parseContextWindow("4000000")).toBe(4000000);
        expect(parseContextWindow("0")).toBeNull();
        expect(parseContextWindow("-10")).toBeNull();
        expect(parseContextWindow("12.5")).toBeNull();
        expect(parseContextWindow("4000001")).toBeNull();
        expect(parseContextWindow("abc")).toBeNull();

        const html = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "rev-1",
                    providers: [
                        {
                            id: "deepseek",
                            name: "DeepSeek",
                            api_mode: "openai_responses",
                            base_url: "https://example.org/v1",
                            api_key_configured: true,
                            reasoning_efforts: ["low", "high"],
                            models: [
                                {
                                    id: "text-only",
                                    name: "纯文本",
                                    image_input: false,
                                    context_window: 0,
                                },
                                {
                                    id: "vision",
                                    name: "视觉模型",
                                    image_input: true,
                                    context_window: 200000,
                                },
                            ],
                        },
                        {
                            id: "openai",
                            name: "OpenAI 备用",
                            api_mode: "openai_responses",
                            base_url: "https://api.openai.example/v1",
                            api_key_configured: true,
                            reasoning_efforts: ["low", "medium", "high"],
                            models: [
                                {
                                    id: "gpt-5",
                                    name: "GPT-5",
                                    image_input: true,
                                    context_window: 400000,
                                },
                            ],
                        },
                    ],
                    default_model_id: "deepseek/text-only",
                    permission_model_id: "",
                    supported_api_modes: supportedModes,
                },
                remoteModelsState: {
                    deepseek: {
                        status: "ready",
                        error: "",
                        models: [
                            {
                                id: "text-only",
                                name: "纯文本",
                                context_window: 128000,
                                image_input: false,
                            },
                            {
                                id: "deepseek-reasoner",
                                name: "DeepSeek Reasoner",
                                context_window: 128000,
                                image_input: false,
                            },
                        ],
                    },
                },
                busy: false,
                send: () => Promise.resolve(),
            }),
        );
        expect(html).toContain("供应商清单");
        expect(html).toContain("添加供应商");
        expect(html).toContain("当前供应商");
        expect(html).toContain('data-agent-provider-card="deepseek"');
        expect(html).not.toContain('data-agent-provider-card="openai"');
        expect(html).toContain("API 模式");
        expect(html).toContain("OpenAI Responses");
        expect(html).toContain("获取模型列表");
        expect(html).toContain("手动添加模型");
        expect(html).toContain("支持图片输入");
        expect(html).toContain("思考深度");
        expect(html).toContain('aria-label="思考深度说明"');
        expect(html).toContain('aria-label="供应商清单说明"');
        expect(html).toContain("已获取 2 个远端模型，勾选即启用");
        expect(html).toContain("deepseek-reasoner");
        expect(html).toContain("上下文窗口（tokens）");
        expect(html).toContain('value="200000"');
        // 供应商级 2 个勾选档位 (low/high) + 1 个支持图片输入 + 远端列表 1 个已启用勾选 (text-only) = 4
        const checkedMatches = html.match(/type="checkbox"[^>]*checked/g) ?? [];
        expect(checkedMatches).toHaveLength(4);

        const emptyHtml = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "",
                    providers: [],
                    default_model_id: "",
                    permission_model_id: "",
                    supported_api_modes: supportedModes,
                },
                busy: false,
                send: () => Promise.resolve(),
            }),
        );
        expect(emptyHtml).toContain('data-agent-empty-providers="true"');
        expect(emptyHtml).toContain("尚未配置模型供应商");
    });

    it("resolves reasoning efforts and computes context usage ratio with 80% warning boundary", () => {
        expect(
            resolveReasoningEffort(
                {
                    reasoning_efforts: [
                        "low",
                        "medium",
                        "high",
                        "xhigh",
                        "max",
                    ],
                },
                "",
            ),
        ).toBe("medium");
        expect(
            resolveReasoningEffort(
                { reasoning_efforts: ["low", "high"] },
                "medium",
            ),
        ).toBe("low");
        expect(
            resolveReasoningEffort(
                { reasoning_efforts: ["low", "high"] },
                "max",
            ),
        ).toBe("high");
        expect(resolveReasoningEffort({ reasoning_efforts: [] }, "high")).toBe(
            "",
        );
        expect(formatReasoningEffort("xhigh")).toBe("超高");
        expect(formatReasoningEffort("max")).toBe("极限");
        expect(formatReasoningEffort("invalid")).toBe("");
        expect(
            formatModelCapabilities({
                id: "deepseek/gpt-6.3",
                model_id: "gpt-6.3",
                name: "GPT-6.3 Astra",
                image_input: true,
                reasoning_efforts: ["low", "medium", "high", "xhigh", "max"],
            }),
        ).toBe("gpt-6.3 · 支持思考（5 档） · 支持图片");
        expect(
            formatModelCapabilities({
                id: "legacy",
                name: "legacy",
                image_input: false,
                reasoning_efforts: [],
            }),
        ).toBe("不支持思考");

        expect(compactionTriggerTokens(128000)).toBe(104000);
        expect(compactionTriggerTokens(200000)).toBe(170000);
        expect(compactionTriggerTokens(64000)).toBe(44800);

        const fresh = computeContextUsage(
            { defaultContextWindow: 128000 },
            undefined,
            { context_window: 0 },
        );
        expect(fresh.usedTokens).toBe(0);
        expect(fresh.compactionTokens).toBe(104000);
        expect(fresh.percent).toBe(0);
        expect(fresh.isWarning).toBe(false);

        const belowWarn = computeContextUsage(
            { defaultContextWindow: 128000 },
            {
                context_tokens: 79999,
                context_compaction_tokens: 100000,
                context_window: 128000,
            },
        );
        expect(belowWarn.isWarning).toBe(false);
        expect(belowWarn.percent).toBe(80);

        const atWarn = computeContextUsage(
            { defaultContextWindow: 128000 },
            {
                context_tokens: 80000,
                context_compaction_tokens: 100000,
                context_window: 128000,
            },
        );
        expect(atWarn.isWarning).toBe(true);
        expect(atWarn.ringPercent).toBe(80);
        expect(formatContextUsageTooltip(atWarn)).toBe(
            "上下文占用 80% · 约 80k / 100k tokens（满额自动压缩，窗口 128k）",
        );

        const overflow = computeContextUsage(
            { defaultContextWindow: 128000 },
            {
                context_tokens: 115000,
                context_compaction_tokens: 100000,
                context_window: 128000,
            },
        );
        expect(overflow.isWarning).toBe(true);
        expect(overflow.percent).toBe(115);
        expect(overflow.ringPercent).toBe(100);

        const grayRingHtml = renderToStaticMarkup(
            createElement(ContextUsageRing, {
                state: { defaultContextWindow: 128000 },
                session: {
                    context_tokens: 30000,
                    context_compaction_tokens: 100000,
                    context_window: 128000,
                },
            }),
        );
        expect(grayRingHtml).toContain('role="meter"');
        expect(grayRingHtml).toContain('aria-valuenow="30"');
        expect(grayRingHtml).toContain('data-agent-context-ring="true"');
        expect(grayRingHtml).not.toContain('data-warning="true"');

        const warnRingHtml = renderToStaticMarkup(
            createElement(ContextUsageRing, {
                state: { defaultContextWindow: 128000 },
                session: {
                    context_tokens: 85000,
                    context_compaction_tokens: 100000,
                    context_window: 128000,
                },
            }),
        );
        expect(warnRingHtml).toContain('aria-valuenow="85"');
        expect(warnRingHtml).toContain('data-warning="true"');

        const modelControlHtml = renderToStaticMarkup(
            createElement(ModelControl, {
                state: {
                    version: 1,
                    sequence: 1,
                    configuration: {
                        url: "http://127.0.0.1:18787",
                        username: "alice",
                        userId: "u1",
                        enabled: true,
                    },
                    connection: {
                        status: "online",
                        epoch: 1,
                        gatewayOnline: true,
                        pending: {},
                    },
                    sessions: {},
                    models: [
                        {
                            id: "gpt-6.3",
                            name: "GPT-6.3 Astra",
                            image_input: true,
                            context_window: 200000,
                            reasoning_efforts: [
                                "low",
                                "medium",
                                "high",
                                "xhigh",
                                "max",
                            ],
                        },
                        {
                            id: "plain",
                            name: "Legacy Chat",
                            image_input: false,
                            context_window: 64000,
                            reasoning_efforts: [],
                        },
                    ],
                    defaultModelId: "gpt-6.3",
                    defaultReasoningEffort: "high",
                    defaultContextWindow: 128000,
                    maxMessageLength: 20000,
                    selectedId: "",
                    drafts: { "": "" },
                    draftVersion: 1,
                    buffered: [],
                    syncing: false,
                    error: "",
                    notice: "",
                    projects: [],
                    projectPreferences: {},
                    cloudStorage: {
                        usage: null,
                        policy: null,
                        usageError: "",
                        adminError: "",
                        notice: "",
                    },
                    modelProvider: {
                        settings: null,
                        error: "",
                        notice: "",
                    },
                },
                send: () => Promise.resolve(),
            }),
        );
        expect(modelControlHtml).toContain('data-agent-model-trigger="true"');
        expect(modelControlHtml).toContain("GPT-6.3 Astra");
        expect(modelControlHtml).toContain('data-agent-model-effort="true"');
        expect(modelControlHtml).toContain(">高<");
        expect(modelControlHtml).toContain('data-agent-context-ring="true"');

        const plainModelHtml = renderToStaticMarkup(
            createElement(ModelControl, {
                state: {
                    version: 1,
                    sequence: 1,
                    configuration: {
                        url: "http://127.0.0.1:18787",
                        username: "alice",
                        userId: "u1",
                        enabled: true,
                    },
                    connection: {
                        status: "online",
                        epoch: 1,
                        gatewayOnline: true,
                        pending: {},
                    },
                    sessions: {},
                    models: [
                        {
                            id: "plain",
                            name: "Legacy Chat",
                            image_input: false,
                            context_window: 64000,
                            reasoning_efforts: [],
                        },
                    ],
                    defaultModelId: "plain",
                    defaultReasoningEffort: "",
                    defaultContextWindow: 128000,
                    maxMessageLength: 20000,
                    selectedId: "",
                    drafts: { "": "" },
                    draftVersion: 1,
                    buffered: [],
                    syncing: false,
                    error: "",
                    notice: "",
                    projects: [],
                    projectPreferences: {},
                    cloudStorage: {
                        usage: null,
                        policy: null,
                        usageError: "",
                        adminError: "",
                        notice: "",
                    },
                    modelProvider: {
                        settings: null,
                        error: "",
                        notice: "",
                    },
                },
                send: () => Promise.resolve(),
            }),
        );
        expect(plainModelHtml).toContain("Legacy Chat");
        expect(plainModelHtml).not.toContain('data-agent-model-effort="true"');
    });

    it("truncates emoji lines safely, middle-truncates deep paths keeping filename, and validates rename byte limits", () => {
        expect(truncateLine("🚀".repeat(10), 5)).toBe("🚀🚀🚀🚀…");
        expect(truncateLine("👨‍👩‍👧‍👦".repeat(4), 3)).toBe("👨‍👩‍👧‍👦👨‍👩‍👧‍👦…");

        const deep =
            "client/packages/workspace/src/nested/deep/components/WorkspaceLayoutController.tsx";
        const middle = truncatePathMiddle(deep, 42);
        expect(middle).toContain("…");
        expect(middle.endsWith("/WorkspaceLayoutController.tsx")).toBe(true);

        const move = truncatePathMiddle(
            "packages/very-long-old-directory/OldController.tsx → packages/very-long-new-directory/NewController.tsx",
            48,
        );
        expect(move).toContain(" → ");
        expect(move).toContain("NewController.tsx");
        expect(
            Array.from(truncatePathMiddle(deep, 5)).length,
        ).toBeLessThanOrEqual(5);
        expect(
            Array.from(truncatePathMiddle("abcdef → ghijkl", 10)).length,
        ).toBeLessThanOrEqual(10);
        expect(truncatePathMiddle(deep, 1)).toBe("…");

        expect(validateProjectDisplayName("  正常项目  ")).toEqual({
            value: "正常项目",
            error: "",
        });
        expect(validateProjectDisplayName("   ").error).toContain("请输入");
        expect(validateProjectDisplayName("a\nb").error).toContain("控制字符");
        expect(validateProjectDisplayName("汉".repeat(86)).error).toContain(
            "255 字节",
        );

        expect(isValidTimestampMs(0)).toBe(false);
        expect(isValidTimestampMs(123)).toBe(false);
        expect(isValidTimestampMs(Number.NaN)).toBe(false);
        expect(isValidTimestampMs(now)).toBe(true);
    });

    it("keeps active project and active session visible when collapsed sidebar slices lists", () => {
        const groups = Array.from({ length: 25 }, (_, index) => ({
            key: `project-${index}`,
        }));
        const collapsedGroups = selectVisibleProjectGroups(groups, {
            isCollapsed: true,
            searching: false,
            showAllProjects: true,
            activeGroupKey: "project-24",
            limit: 20,
        });
        expect(collapsedGroups).toHaveLength(21);
        expect(collapsedGroups.some((item) => item.key === "project-24")).toBe(
            true,
        );

        const sessions: ChatSession[] = Array.from(
            { length: 16 },
            (_, index) => ({
                cloud_project: "p",
                model_id: "m",
                permission_model_id: "",
                session: {
                    id: `session-${index}`,
                    title: `会话 ${index}`,
                    updated_at: now - index * 1000,
                    revision: 1,
                    messages: [],
                    run_id: "",
                    cancelling: false,
                },
            }),
        );
        const collapsedSessions = selectVisibleGroupSessions(sessions, {
            isCollapsed: true,
            searching: false,
            expandedList: true,
            selectedId: "session-15",
            visibleLimit: 5,
            collapsedLimit: 12,
        });
        expect(collapsedSessions).toHaveLength(13);
        expect(
            collapsedSessions.some((item) => item.session.id === "session-15"),
        ).toBe(true);
    });

    it("renders a real collapsible toggle for raw patch blocks reaching 20 lines", () => {
        const patchLines = Array.from(
            { length: 22 },
            (_, index) => `+const line${index} = ${index};`,
        ).join("\n");
        const patch = [
            "*** Begin Patch",
            "*** Add File: src/deep/nested/LongPatchExample.ts",
            patchLines,
            "*** End Patch",
        ].join("\n");
        const [parsedFile] = parseApplyPatch(patch)!;
        const html = renderToStaticMarkup(
            createElement(PatchFileDiff, { file: parsedFile }),
        );
        expect(html).toContain("折叠补丁内容");
        expect(html).toContain('aria-expanded="true"');
        expect(html).toContain("LongPatchExample.ts");
    });

    it("orders compaction blocks as standalone steps and renders running, completed, and failed dividers", () => {
        expect(
            formatCompactionLabel({
                position: 1,
                status: "running",
                before_tokens: 90000,
                after_tokens: 0,
            }),
        ).toBe("正在压缩上下文…");
        expect(
            formatCompactionLabel({
                position: 2,
                status: "completed",
                before_tokens: 120000,
                after_tokens: 30000,
            }),
        ).toBe("已压缩上下文（约 120k → 30k）");
        expect(
            formatCompactionLabel({
                position: 3,
                status: "completed",
                before_tokens: 2500,
                after_tokens: 800,
            }),
        ).toBe("已压缩上下文（约 2.5k → 800）");
        expect(
            formatCompactionLabel({
                position: 4,
                status: "failed",
                before_tokens: 100000,
                after_tokens: 0,
            }),
        ).toBe("上下文压缩失败");

        const message: ChatMessage = {
            id: "msg-compact",
            role: 2,
            content: "第一步说明最终答复",
            created_at: 1700000000000,
            status: 2,
            run_id: "r1",
            error: null,
            ret: 0,
            reasoning: [
                {
                    id: "r1",
                    run_id: "r1",
                    model_id: "m",
                    text: "先思考",
                    status: "completed",
                    position: 1,
                },
            ],
            tool_calls: [makeToolCall({ id: "t1", position: 3 })],
            replies: [
                { position: 2, text: "第一步说明" },
                { position: 6, text: "最终答复" },
            ],
            compactions: [
                {
                    position: 4,
                    status: "completed",
                    before_tokens: 120000,
                    after_tokens: 30000,
                },
                {
                    position: 5,
                    status: "failed",
                    before_tokens: 118000,
                    after_tokens: 0,
                },
            ],
        };

        const parts = assistantParts(message);
        expect(parts.map((part) => `${part.kind}:${part.position}`)).toEqual([
            "reasoning:1",
            "reply:2",
            "tools:3",
            "compaction:4",
            "compaction:5",
            "reply:6",
        ]);
        const steps = assistantSteps(parts);
        expect(steps.map((step) => step.map((part) => part.kind))).toEqual([
            ["reasoning", "reply", "tools"],
            ["compaction"],
            ["compaction"],
            ["reply"],
        ]);

        const completedHtml = renderToStaticMarkup(
            createElement(MessageRow, { message }),
        );
        expect(completedHtml).toContain("已压缩上下文（约 120k → 30k）");
        expect(completedHtml).toContain("上下文压缩失败");

        const runningHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: {
                    ...message,
                    status: 1,
                    content: "",
                    reasoning: [],
                    tool_calls: [],
                    replies: [],
                    compactions: [
                        {
                            position: 1,
                            status: "running",
                            before_tokens: 95000,
                            after_tokens: 0,
                        },
                    ],
                },
            }),
        );
        expect(runningHtml).toContain("正在压缩上下文…");
    });

    it("presents ask_user tool calls, interleaves steers in timeline, and renders QuestionCard cleanly", () => {
        const waitingTool = presentToolCall(
            makeToolCall({
                name: "ask_user",
                status: "waiting_user",
                arguments: JSON.stringify({
                    questions: [
                        {
                            id: "q1",
                            question: "采用哪种存储格式？",
                            multi_select: false,
                            options: [{ label: "JSON" }, { label: "SQLite" }],
                        },
                        {
                            id: "q2",
                            question: "需要导出功能吗？",
                            multi_select: true,
                            options: [{ label: "CSV" }, { label: "Markdown" }],
                        },
                    ],
                }),
            }),
        );
        expect(waitingTool).toMatchObject({
            status: "running",
            statusLabel: "等待回答",
            node: "提问",
            target: "采用哪种存储格式？ 等 2 个问题",
        });

        const message = makeMessage({
            content: "第一步已改用简洁格式",
            tool_calls: [
                makeToolCall({
                    id: "ask-1",
                    name: "ask_user",
                    status: "completed",
                    position: 1,
                    arguments: JSON.stringify({
                        questions: [
                            {
                                id: "q1",
                                question: "采用哪种存储格式？",
                                options: [
                                    { label: "JSON" },
                                    { label: "SQLite" },
                                ],
                            },
                        ],
                    }),
                    output: "Q: 采用哪种存储格式？\nA: SQLite",
                }),
            ],
            steers: [
                {
                    id: "steer-1",
                    text: "请顺便把测试补全",
                    created_at: new Date(2026, 10, 26, 10, 5, 0).getTime(),
                    position: 2,
                },
            ],
            replies: [{ position: 3, text: "已按要求补全测试" }],
        });
        const parts = assistantParts(message);
        expect(parts.map((part) => `${part.kind}:${part.position}`)).toEqual([
            "tools:1",
            "steer:2",
            "reply:3",
        ]);
        expect(
            assistantSteps(parts).map((step) => step.map((part) => part.kind)),
        ).toEqual([["tools"], ["steer"], ["reply"]]);

        const rowHtml = renderToStaticMarkup(
            createElement(MessageRow, { message }),
        );
        expect(rowHtml).toContain("中途插话");
        expect(rowHtml).toContain("请顺便把测试补全");
        expect(rowHtml).toContain("采用哪种存储格式？");

        const cardHtml = renderToStaticMarkup(
            createElement(QuestionCard, {
                question: {
                    run_id: "r1",
                    call_id: "c1",
                    questions: [
                        {
                            id: "q1",
                            question: "选择目标平台",
                            multi_select: false,
                            options: [
                                { label: "Web", description: "浏览器运行" },
                                { label: "macOS", description: "桌面客户端" },
                            ],
                        },
                        {
                            id: "q2",
                            question: "附加项",
                            multi_select: true,
                            options: [
                                { label: "暗色主题", description: "" },
                                { label: "快捷键", description: "" },
                            ],
                        },
                    ],
                },
                disabled: false,
                submitting: false,
                onSubmit: () => {},
            }),
        );
        expect(cardHtml).toContain("Agent 需要你确认");
        expect(cardHtml).toContain("选择目标平台");
        expect(cardHtml).toContain("浏览器运行");
        expect(cardHtml).toContain("附加项");
        expect(cardHtml).toContain("其他补充");
        expect(cardHtml).toContain("提交回答");

        const skillTool = presentToolCall(
            makeToolCall({
                name: "read_skill",
                arguments: JSON.stringify({ name: "skynet-app-server" }),
                status: "completed",
            }),
        );
        expect(skillTool.node).toBe("内置技能");
        expect(skillTool.target).toBe("skynet-app-server");
        expect(skillTool.detailCode?.title).toBe("读取内置技能");
    });

    it("compresses oversized PNG/JPEG/WebP to JPEG 0.85 with white backdrop, skips GIF, and falls back when larger or failing", async () => {
        expect(
            computeScaledDimensions(4096, 2048, CHAT_IMAGE_MAX_SIDE),
        ).toEqual({ width: 2048, height: 1024 });
        expect(computeScaledDimensions(800, 600, CHAT_IMAGE_MAX_SIDE)).toEqual({
            width: 800,
            height: 600,
        });
        expect(replaceImageExtensionToJpg("screen.png")).toBe("screen.jpg");
        expect(replaceImageExtensionToJpg("clipboard")).toBe("clipboard.jpg");

        const gif = new File([new Uint8Array(2 * 1024 * 1024)], "anim.gif", {
            type: "image/gif",
        });
        expect(isGifFile(gif)).toBe(true);
        expect(shouldCompressChatImage(gif, 3000, 3000)).toBe(false);
        const gifOut = await prepareChatImageForUpload(gif);
        expect(gifOut.compressed).toBe(false);
        expect(gifOut.blob).toBe(gif);

        // 大尺寸透明 PNG：铺白底 + 等比缩放 + 重编码为 image/jpeg 0.85
        const bigPng = new File([new Uint8Array(600 * 1024)], "retina.png", {
            type: "image/png",
        });
        let filledStyle = "";
        let encodedMime = "";
        let encodedQuality = 0;
        let canvasW = 0;
        let canvasH = 0;
        const compressed = await prepareChatImageForUpload(bigPng, {
            decodeImage: async () => ({
                width: 3000,
                height: 1500,
                drawToCanvas: () => {},
                release: () => {},
            }),
            createCanvas: (w, h) => {
                canvasW = w;
                canvasH = h;
                return {
                    getContext: () =>
                        ({
                            set fillStyle(val: string) {
                                filledStyle = val;
                            },
                            fillRect: () => {},
                            drawImage: () => {},
                        }) as unknown as CanvasRenderingContext2D,
                    toBlob: (
                        cb: BlobCallback,
                        type?: string,
                        quality?: number,
                    ) => {
                        encodedMime = type ?? "";
                        encodedQuality = quality ?? 0;
                        cb(
                            new Blob([new Uint8Array(120 * 1024)], {
                                type: "image/jpeg",
                            }),
                        );
                    },
                } as unknown as HTMLCanvasElement;
            },
        });
        expect(compressed.compressed).toBe(true);
        expect(compressed.filename).toBe("retina.jpg");
        expect(canvasW).toBe(2048);
        expect(canvasH).toBe(1024);
        expect(filledStyle).toBe("#ffffff");
        expect(encodedMime).toBe("image/jpeg");
        expect(encodedQuality).toBe(0.85);

        // 编码后反而变大时平稳回退原图
        const largerOut = await prepareChatImageForUpload(bigPng, {
            decodeImage: async () => ({
                width: 3000,
                height: 1500,
                drawToCanvas: () => {},
                release: () => {},
            }),
            createCanvas: () =>
                ({
                    getContext: () =>
                        ({
                            fillRect: () => {},
                            drawImage: () => {},
                        }) as unknown as CanvasRenderingContext2D,
                    toBlob: (cb: BlobCallback) =>
                        cb(
                            new Blob([new Uint8Array(900 * 1024)], {
                                type: "image/jpeg",
                            }),
                        ),
                }) as unknown as HTMLCanvasElement,
        });
        expect(largerOut.compressed).toBe(false);
        expect(largerOut.blob).toBe(bigPng);
        expect(largerOut.filename).toBe("retina.png");

        // 解码异常回退原图
        const failedOut = await prepareChatImageForUpload(bigPng, {
            decodeImage: async () => {
                throw new Error("corrupt");
            },
        });
        expect(failedOut.compressed).toBe(false);
        expect(failedOut.blob).toBe(bigPng);
    });

    it("formats attachment URLs and renders image-only and file attachments safely", () => {
        expect(buildAttachmentUploadUrl("project/abc", "截图 1.png")).toBe(
            "/files/upload?project_id=project%2Fabc&scope=attachment&filename=%E6%88%AA%E5%9B%BE+1.png",
        );
        expect(
            buildFileContentUrl(
                "project/abc",
                ".skynet-attachments/id-a.jpg",
                "preview",
            ),
        ).toBe(
            "/files/content?project_id=project%2Fabc&path=.skynet-attachments%2Fid-a.jpg&mode=preview",
        );
        expect(
            buildFileDeleteUrl("project/abc", ".skynet-attachments/id-a.jpg"),
        ).toBe(
            "/files?project_id=project%2Fabc&path=.skynet-attachments%2Fid-a.jpg",
        );
        expect(formatAttachmentMeta({ kind: "image", size_bytes: 2048 })).toBe(
            "图片 · 2 KiB",
        );
        expect(formatAttachmentMeta({ kind: "file", size_bytes: 512 })).toBe(
            "文件 · 512 B",
        );

        const userMsg = makeMessage({
            role: 1,
            content: "",
            attachments: [
                {
                    name: "shot.jpg",
                    mime_type: "image/jpeg",
                    size_bytes: 4096,
                    kind: "image",
                    path: ".skynet-attachments/11-shot.jpg",
                },
                {
                    name: "report.pdf",
                    mime_type: "application/octet-stream",
                    size_bytes: 10240,
                    kind: "file",
                    path: ".skynet-attachments/22-report.pdf",
                },
            ],
        });
        const html = renderToStaticMarkup(
            createElement(MessageRow, {
                message: userMsg,
                projectId: "project/abc",
            }),
        );
        expect(html).toContain('data-message-attachments="true"');
        expect(html).toContain("report.pdf");
        expect(html).toContain("文件 · 10 KiB");

        // 缺少可用项目时图片附件平稳降级为“原图已移除”
        const missingHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: userMsg,
                projectId: "",
            }),
        );
        expect(missingHtml).toContain("原图已移除");
    });

    it("formats project file endpoints, code languages, image detection, and mtime", () => {
        expect(buildFileListUrl("project/abc", "src/utils")).toBe(
            "/files?project_id=project%2Fabc&path=src%2Futils",
        );
        expect(buildFileMkdirUrl("project/abc")).toBe(
            "/files/mkdir?project_id=project%2Fabc",
        );
        expect(
            buildProjectUploadUrl("project/abc", "src", "main.lua", false),
        ).toBe(
            "/files/upload?project_id=project%2Fabc&scope=project&dir=src&filename=main.lua&overwrite=0",
        );
        expect(
            buildProjectUploadUrl("project/abc", "src", "main.lua", true),
        ).toBe(
            "/files/upload?project_id=project%2Fabc&scope=project&dir=src&filename=main.lua&overwrite=1",
        );
        expect(buildFileArchiveUrl("project/abc", "src")).toBe(
            "/files/archive?project_id=project%2Fabc&path=src",
        );
        expect(isPreviewableImageName("diagram.PNG")).toBe(true);
        expect(isPreviewableImageName("icon.svg")).toBe(false);
        expect(inferCodeLanguage("init.lua")).toBe("lua");
        expect(inferCodeLanguage("Dockerfile")).toBe("dockerfile");
        expect(inferCodeLanguage("notes.unknown")).toBe("text");
        expect(formatFileMtime(0)).toBe("—");
        expect(formatFileMtime(1_700_000_000)).toMatch(
            /^\d{4}\/\d{2}\/\d{2} \d{2}:\d{2}$/,
        );
    });

    it("detects preset starter drafts, appends cleanly, and groups landing heading, composer, and examples", () => {
        expect(isPresetStarterDraft("")).toBe(true);
        expect(isPresetStarterDraft("   \n  ")).toBe(true);
        expect(isPresetStarterDraft(STARTER_PROMPTS[0].prompt)).toBe(true);
        expect(isPresetStarterDraft(STARTER_PROMPTS[1].prompt.trim())).toBe(
            true,
        );
        expect(
            isPresetStarterDraft("请只检查今天新增的代码，先不要修改文件。"),
        ).toBe(false);
        expect(
            isPresetStarterDraft(`${STARTER_PROMPTS[0].prompt}额外说明`),
        ).toBe(false);

        expect(appendStarterPromptToDraft("", STARTER_PROMPTS[0].prompt)).toBe(
            STARTER_PROMPTS[0].prompt,
        );
        expect(
            appendStarterPromptToDraft(
                "先只读排查，不要改代码。",
                STARTER_PROMPTS[0].prompt,
            ),
        ).toBe(`先只读排查，不要改代码。\n${STARTER_PROMPTS[0].prompt}`);
        expect(
            appendStarterPromptToDraft(
                "先只读排查。\n\n",
                STARTER_PROMPTS[0].prompt,
            ),
        ).toBe(`先只读排查。\n${STARTER_PROMPTS[0].prompt}`);

        const html = renderToStaticMarkup(
            createElement(WelcomeView, {
                state: {
                    version: 1,
                    selectedId: "",
                    sessions: {},
                    drafts: {},
                    models: [],
                    modelId: "",
                    projects: [],
                    draftProject: "",
                    connection: {
                        status: "online",
                        pending: {},
                    },
                    syncing: false,
                    error: "",
                    notice: "",
                } as unknown as Parameters<typeof WelcomeView>[0]["state"],
                wide: true,
                composer: createElement("div", {
                    "data-test-composer": "true",
                }),
                onPickPrompt: () => {},
                onReconnect: () => {},
            }),
        );
        const headingIdx = html.indexOf("想完成什么任务？");
        const composerIdx = html.indexOf('data-test-composer="true"');
        const examplesIdx = html.indexOf('data-welcome-examples="true"');
        expect(html).toContain('data-agent-landing="true"');
        expect(headingIdx).toBeGreaterThan(0);
        expect(composerIdx).toBeGreaterThan(headingIdx);
        expect(examplesIdx).toBeGreaterThan(composerIdx);
    });

    it("replaces Agent ChatLayout blurLayer cleanly and constrains nested SessionSidebar grid tracks", () => {
        const css = readFileSync(
            new URL("../builtins/agent/src/styles.css", import.meta.url),
            "utf8",
        );
        const sidebarSource = readFileSync(
            new URL(
                "../builtins/agent/src/SessionSidebar.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        const selector =
            ".agent-chat.astryx-chat-layout > :last-child > div:empty";

        // 1. Agent blurLayer fallback is strictly scoped to .agent-chat and covers Apple attr, reduced-transparency, and increased-contrast.
        const reduceAttr = css.match(
            /:where\(:root\[data-reduce-transparency="true"\]\)\s+\.agent-chat\.astryx-chat-layout\s+>\s+:last-child\s+>\s+div:empty\s*\{[^}]+\}/,
        );
        expect(reduceAttr).not.toBeNull();
        expect(reduceAttr![0]).toContain("backdrop-filter: none");
        expect(reduceAttr![0]).toContain("var(--color-background-surface)");
        expect(reduceAttr![0]).not.toContain("!important");
        expect(reduceAttr![0]).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);

        const extractBlock = (header: string): string => {
            const start = css.indexOf(header);
            expect(start, `Missing block ${header}`).toBeGreaterThanOrEqual(0);
            const open = css.indexOf("{", start);
            let depth = 0;
            for (let i = open; i < css.length; i++) {
                if (css[i] === "{") depth++;
                else if (css[i] === "}") {
                    depth--;
                    if (depth === 0) return css.slice(open + 1, i);
                }
            }
            throw new Error(`Unclosed block ${header}`);
        };

        const reducedMedia = extractBlock(
            "@media (prefers-reduced-transparency: reduce)",
        );
        expect(reducedMedia).toContain(selector);
        expect(reducedMedia).toContain("backdrop-filter: none");
        expect(reducedMedia).toContain("var(--color-background-surface)");
        expect(reducedMedia).not.toContain("!important");

        const contrastMedia = extractBlock("@media (prefers-contrast: more)");
        expect(contrastMedia).toContain(selector);
        expect(contrastMedia).toContain("backdrop-filter: none");
        expect(contrastMedia).toContain("var(--color-background-surface)");
        expect(contrastMedia).toContain("var(--color-border-emphasized");
        expect(contrastMedia).not.toContain("!important");

        // 2. Nested SideNavItem grid constraint keeps long session titles ellipsized and row actions inside bounds.
        expect(sidebarSource).toContain('data-agent-sessions-nav=""');
        expect(css).toContain('[data-agent-sessions-nav] [role="group"]');
        expect(css).toContain("grid-template-columns: minmax(0, 1fr)");
        expect(css).toContain('[data-agent-sessions-nav] [role="group"] > div');

        // 3. Never targets fragile StyleX hashed utility classes (e.g., .xvn2z4z / .x67t5t6).
        expect(css).not.toMatch(/\.x[a-z0-9]{5,8}\b/);

        // 4. Stage 3C elevated shell, calm project bar, and floating composer refinements stay token-only.
        const viewSource = readFileSync(
            new URL("../builtins/agent/src/view.tsx", import.meta.url),
            "utf8",
        );
        expect(viewSource).toContain('variant="elevated"');
        expect(viewSource).toContain('data-agent-project-bar="true"');
        const stage3cIndex = css.indexOf("Stage 3C:");
        expect(stage3cIndex).toBeGreaterThan(0);
        const stage3cCss = css
            .slice(css.indexOf("*/", stage3cIndex) + 2)
            .replace(/\/\*[\s\S]*?\*\//g, "");
        expect(stage3cCss).toContain(".agent-composer");
        expect(stage3cCss).toContain('[data-agent-project-bar="true"]');
        expect(stage3cCss).toContain('[data-sidebar-row-action="true"]');
        expect(stage3cCss).toContain("@media (prefers-contrast: more)");
        expect(stage3cCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(stage3cCss).not.toContain("!important");
        expect(stage3cCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);
    });

    it("enforces Stage 4D Agent reading hierarchy, streaming memoization, IME guard, grouped settings/files, and CSS boundaries", () => {
        // 1. MessageRow is wrapped in React.memo so historical rows skip re-renders during streaming deltas.
        expect((MessageRow as unknown as { $$typeof?: symbol }).$$typeof).toBe(
            Symbol.for("react.memo"),
        );

        // 2. Denied/failed tool calls visibly surface failure status on the collapsed row, and Steer/QuestionCard carry semantic surface attributes.
        const deniedMsg = makeMessage({
            tool_calls: [
                makeToolCall({
                    id: "tc-deny",
                    name: "exec_command",
                    arguments: JSON.stringify({ cmd: "cat /etc/secret" }),
                    status: "denied",
                    permission_allowed: false,
                    permission_reason: "路径越界",
                    position: 1,
                }),
            ],
            steers: [
                {
                    id: "st-4d",
                    text: "请核对连接释放",
                    created_at: new Date(2026, 10, 26, 10, 5, 0).getTime(),
                    position: 2,
                },
            ],
            replies: [
                {
                    position: 3,
                    text: "```lua\nctx.deadline_ms = math.min(ctx.deadline_ms or 15000, 15000)\n```",
                },
            ],
        });
        const msgHtml = renderToStaticMarkup(
            createElement(MessageRow, { message: deniedMsg }),
        );
        expect(msgHtml).toContain("权限拒绝");
        expect(msgHtml).toContain("cat /etc/secret");
        expect(msgHtml).toContain('data-agent-steer-item="true"');

        const qHtml = renderToStaticMarkup(
            createElement(QuestionCard, {
                question: {
                    run_id: "r1",
                    call_id: "c1",
                    questions: [
                        {
                            id: "q1",
                            question: "确认发布策略？",
                            multi_select: false,
                            options: [{ label: "灰度 10%", description: "" }],
                        },
                    ],
                },
                disabled: false,
                submitting: false,
                onSubmit: () => {},
            }),
        );
        expect(qHtml).toContain('data-agent-question-card="true"');

        // 3. ModelProviderSettings uses unified macOS grouped sections instead of nested white Cards.
        const modelHtml = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "r1",
                    providers: [
                        {
                            id: "p1",
                            name: "主供应商",
                            api_mode: "openai_responses",
                            base_url: "https://api.example.test/v1",
                            api_key_configured: true,
                            reasoning_efforts: ["low", "medium", "high"],
                            models: [
                                {
                                    id: "m1",
                                    name: "Model 1",
                                    image_input: true,
                                },
                            ],
                        },
                    ],
                    default_model_id: "p1/m1",
                    permission_model_id: "",
                },
                busy: false,
                send: async () => {},
            }),
        );
        expect(modelHtml).toContain('data-macos-section-label="true"');
        expect(modelHtml).toContain('data-macos-group="true"');
        expect(modelHtml).toContain("供应商清单");
        expect(modelHtml).toContain("主供应商");
        expect(modelHtml).toContain("模型清单");
        expect(modelHtml).toContain("默认策略");

        // 4. Shared WebKit-safe Chinese IME guard lives in AgentSurface and is reused by Composer, QuestionCard, and ProjectFiles.
        const surfaceSource = readFileSync(
            new URL("../builtins/agent/src/AgentSurface.tsx", import.meta.url),
            "utf8",
        );
        expect(surfaceSource).toContain(
            "export function useImeCompositionGuard",
        );
        expect(surfaceSource).toContain("event.nativeEvent.isComposing");
        expect(surfaceSource).toContain("event.keyCode === 229");
        expect(surfaceSource).toContain("performance.now()");

        const composerSource = readFileSync(
            new URL("../builtins/agent/src/Composer.tsx", import.meta.url),
            "utf8",
        );
        expect(composerSource).toContain("useImeCompositionGuard");
        expect(composerSource).toContain("data-waiting-question=");
        expect(composerSource).toContain('data-agent-waiting-summary="true"');
        expect(composerSource).not.toContain("请先在上方问题卡片提交回答");

        const questionSource = readFileSync(
            new URL("../builtins/agent/src/QuestionCard.tsx", import.meta.url),
            "utf8",
        );
        expect(questionSource).toContain("useImeCompositionGuard");
        expect(questionSource).toContain('data-agent-question-error="true"');
        expect(questionSource).not.toContain(
            "提交后 Agent 将按你的选择继续执行",
        );

        const welcomeSource = readFileSync(
            new URL("../builtins/agent/src/WelcomeView.tsx", import.meta.url),
            "utf8",
        );
        expect(welcomeSource).toContain('vAlign="start"');
        expect(welcomeSource).toContain("clamp(2rem, 18vh, 8rem)");

        // 5. ProjectFiles drives columns from its own ResizeObserver container width (no viewport breakpoint) and never clips Table controls.
        const filesSource = readFileSync(
            new URL("../builtins/agent/src/ProjectFiles.tsx", import.meta.url),
            "utf8",
        );
        expect(filesSource).not.toContain("useMediaQuery");
        expect(filesSource).toContain("ResizeObserver");
        expect(filesSource).toContain('data-agent-files-group="true"');
        expect(filesSource).toContain("focusAfterModalClose");
        expect(filesSource).toContain("useImeCompositionGuard");

        // 6. view.tsx stabilizes completed message references so React.memo(MessageRow) actually skips historical re-executions during streaming.
        const viewSource = readFileSync(
            new URL("../builtins/agent/src/view.tsx", import.meta.url),
            "utf8",
        );
        expect(viewSource).toContain("stableMessagesRef");
        expect(viewSource).toContain('data-agent-project-files-full="true"');
        expect(viewSource).toContain('data-agent-project-files-compact="true"');
        expect(viewSource).toContain('label="分支会话说明"');
        expect(viewSource).not.toContain("· 独立对话，共享同一云端项目文件");

        // 7. Full Agent styles.css remains strictly semantic-token-only with container queries, zero hex, zero !important, zero StyleX hashes.
        const fullCss = readFileSync(
            new URL("../builtins/agent/src/styles.css", import.meta.url),
            "utf8",
        ).replace(/\/\*[\s\S]*?\*\//g, "");
        expect(fullCss).toContain("container: agent-chat / size");
        expect(fullCss).toContain("container: agent-project-bar / inline-size");
        expect(fullCss).toContain('[data-agent-question-card="true"]');
        expect(fullCss).toContain('[data-agent-question-error="true"]');
        expect(fullCss).toContain('[data-agent-steer-item="true"]');
        expect(fullCss).toContain('[data-agent-running-filter="true"]');
        expect(fullCss).toContain('[data-agent-context-ring="true"]');
        expect(fullCss).toContain('[data-agent-model-trigger="true"]');
        expect(fullCss).toContain('[data-agent-model-switch="true"]');
        expect(fullCss).toContain(".agent-effort-slider .astryx-slider-track");
        expect(fullCss).toContain('#agent-message > [aria-hidden="true"]');
        expect(fullCss).toContain(
            '[data-agent-files-group="true"] .astryx-table-scroll-wrapper',
        );
        expect(fullCss).toContain(
            ':where(:root[data-reduce-transparency="true"]) [data-agent-project-bar="true"]',
        );
        expect(fullCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(fullCss).not.toContain("!important");
        expect(fullCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);
    });

    it("formats immutable tool snapshot image names and prevents collapsing tool calls with images", () => {
        expect(
            formatToolImageName(
                ".skynet-attachments/read-0123456789abcdef-mockup.png",
            ),
        ).toBe("mockup.png");
        expect(
            formatToolImageName(
                ".skynet-attachments/browser-fedcba9876543210-screenshot.jpg",
            ),
        ).toBe("screenshot.jpg");
        expect(
            formatToolImageName(
                ".skynet-attachments/0123456789abcdef0123456789abcdef-design.webp",
            ),
        ).toBe("design.webp");

        const plainRead = makeToolCall({
            id: "t-plain",
            name: "read_file",
            status: "completed",
        });
        const imageRead = makeToolCall({
            id: "t-img",
            name: "read_file",
            status: "completed",
            image_paths: [
                ".skynet-attachments/read-0123456789abcdef-mockup.png",
            ],
        });
        expect(isCompressibleSuccessTool(plainRead)).toBe(true);
        expect(isCompressibleSuccessTool(imageRead)).toBe(false);
    });

    it("validates custom pure-text skill drafts and blocks builtin name collisions", () => {
        const builtins = new Set([
            "skynet-app-client",
            "skynet-app-delivery",
            "skynet-app-server",
        ]);
        const existing = new Set(["my-style"]);

        expect(
            validateCustomSkillDraft(
                {
                    name: "skynet-app-delivery",
                    description: "尝试覆盖内置",
                    content: "body",
                },
                builtins,
                existing,
                "",
            ).nameError,
        ).toContain("内置保留技能");

        expect(
            validateCustomSkillDraft(
                {
                    name: "my-style",
                    description: "重复个人名",
                    content: "body",
                },
                builtins,
                existing,
                "",
            ).nameError,
        ).toContain("已存在同名");

        expect(
            validateCustomSkillDraft(
                {
                    name: "my-style",
                    description: "编辑自身允许同名",
                    content: "body",
                },
                builtins,
                existing,
                "my-style",
            ),
        ).toEqual({});

        expect(
            validateCustomSkillDraft(
                {
                    name: "Bad_Name",
                    description: "",
                    content: "   ",
                },
                builtins,
                existing,
                "",
            ),
        ).toMatchObject({
            nameError: expect.stringContaining("小写字母"),
            descriptionError: expect.stringContaining("单行纯文本"),
            contentError: expect.stringContaining("不能为空"),
        });
    });

    it("only allows http/https links in Markdown and blocks javascript/data/file protocols", () => {
        expect(parseSafeHttpUrl("https://example.com/docs?a=1")).toEqual({
            href: "https://example.com/docs?a=1",
            host: "example.com",
        });
        expect(parseSafeHttpUrl("http://localhost:8080/path")).toEqual({
            href: "http://localhost:8080/path",
            host: "localhost:8080",
        });
        expect(parseSafeHttpUrl("javascript:alert(1)")).toBeNull();
        expect(parseSafeHttpUrl("JAVASCRIPT:alert(1)")).toBeNull();
        expect(
            parseSafeHttpUrl("data:text/html,<script>1</script>"),
        ).toBeNull();
        expect(parseSafeHttpUrl("file:///etc/passwd")).toBeNull();
        expect(parseSafeHttpUrl("vbscript:msgbox(1)")).toBeNull();
        expect(parseSafeHttpUrl("")).toBeNull();

        const html = renderToStaticMarkup(
            createElement(MessageRow, {
                message: makeMessage({
                    role: 2,
                    status: 2,
                    content:
                        "安全 [官方文档](https://example.com/guide) 与危险 [恶意点击](javascript:alert(1)) 及 [数据链接](data:text/html,hi)",
                }),
                canRegenerate: true,
                onRegenerate: () => {},
                canFork: true,
                onFork: () => {},
            }),
        );
        expect(html).toContain('href="https://example.com/guide"');
        expect(html).not.toMatch(/href\s*=\s*"javascript:/i);
        expect(html).not.toMatch(/href\s*=\s*"data:/i);
        expect(html).toContain("恶意点击");
        expect(html).toContain('data-message-action="regenerate"');
        expect(html).toContain('data-message-action="fork"');
    });

    it("avoids mounting ChatMessageList before history arrives and positions scroll directly at latest on session switch", () => {
        const viewSource = readFileSync(
            new URL("../builtins/agent/src/view.tsx", import.meta.url),
            "utf8",
        );
        // Do not mount ChatMessageList while messages are empty (otherwise Astryx's
        // useChatNewMessages/useChatStreamScroll schedules a spring rAF from scrollTop=0
        // before fast localhost history arrives, sweeping from top to bottom).
        expect(viewSource).toMatch(
            /\{!messages\.length\s*\?[\s\S]*?<Spinner\s+label="正在加载历史消息…"[\s\S]*?:\s*\(\s*<ChatMessageList/,
        );
        // Position the scroll container synchronously in useLayoutEffect once the selected
        // session's messages are ready, without animating from top.
        expect(viewSource).toContain("positionedSessionIdRef");
        expect(viewSource).toContain(
            "const target = Math.max(0, el.scrollHeight - el.clientHeight);",
        );
    });

    it("supports model web_search toggle, web_fetch presentation, and safe web citations", () => {
        const rows = initialModelRows([
            {
                id: "gpt-5",
                name: "GPT-5",
                image_input: true,
                web_search: true,
                context_window: 128000,
            },
        ]);
        expect(rows[0].web_search).toBe(true);
        const serialized = serializeProviderInputs([
            {
                row: 0,
                id: "p1",
                name: "OpenAI",
                api_mode: "openai_responses",
                base_url: "https://api.openai.com/v1",
                saved_base_url: "https://api.openai.com/v1",
                api_key: "",
                api_key_configured: true,
                reasoning_efforts: ["medium"],
                models: rows,
                remoteOpen: false,
                remoteQuery: "",
            },
        ]);
        expect(serialized[0].models[0].web_search).toBe(true);
        expect(
            formatModelCapabilities({
                id: "p1/gpt-5",
                name: "GPT-5",
                model_id: "gpt-5",
                image_input: true,
                web_search: true,
                reasoning_efforts: ["medium"],
            }),
        ).toContain("联网搜索");

        const settingsHtml = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "1",
                    default_model_id: "p1/gpt-5",
                    permission_model_id: "",
                    providers: [
                        {
                            id: "p1",
                            name: "OpenAI",
                            api_mode: "openai_responses",
                            base_url: "https://api.openai.com/v1",
                            api_key_configured: true,
                            reasoning_efforts: ["medium"],
                            models: [
                                {
                                    id: "gpt-5",
                                    name: "GPT-5",
                                    image_input: true,
                                    web_search: true,
                                    context_window: 128000,
                                },
                            ],
                        },
                    ],
                },
                busy: false,
                send: async () => {},
            }),
        );
        expect(settingsHtml).toContain("官方联网搜索");
        expect(settingsHtml).toContain('aria-label="官方联网搜索说明"');
        const providerSettingsSource = readFileSync(
            new URL(
                "../builtins/agent/src/ModelProviderSettings.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(providerSettingsSource).toContain("不经过本地沙盒代理");
        const skillsSource = readFileSync(
            new URL(
                "../builtins/agent/src/CustomSkillsSettings.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(skillsSource).toContain('label="个人纯文本技能说明"');
        expect(skillsSource).toContain("skynet-spin");
        expect(skillsSource).not.toContain('loading ? "spin"');
        expect(skillsSource).toContain("onBlurCapture");
        const usageSource = readFileSync(
            new URL(
                "../builtins/agent/src/UsageStatsSettings.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(usageSource).toContain('label="Token 用量说明"');
        expect(usageSource).not.toContain("原始 ${total.");
        const changesSource = readFileSync(
            new URL(
                "../builtins/agent/src/ProjectChanges.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(changesSource).toContain('label="改动汇总说明"');

        const wfPresentation = presentToolCall({
            position: 1,
            id: "wf-1",
            name: "web_fetch",
            arguments: JSON.stringify({
                url: "https://developers.openai.com/api/docs/guides/tools-web-search",
            }),
            status: "completed",
            permission_reason: "读取公开文档",
            permission_allowed: true,
            output: "标题: Web Search",
            truncated: false,
            changed_files: [],
            error: "",
            process_id: "",
            run_id: "run-1",
            working_directory: "/workspace",
        });
        expect(wfPresentation.node).toBe("网页抓取");
        expect(wfPresentation.target).toContain("developers.openai.com");

        const citedHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: makeMessage({
                    role: 2,
                    status: 2,
                    content: "根据官方文档说明如下。",
                    citations: [
                        {
                            url: "https://developers.openai.com/api/docs/guides/tools-web-search",
                            title: "OpenAI Web Search",
                        },
                        {
                            url: "javascript:alert(1)",
                            title: "Blocked",
                        },
                    ],
                }),
            }),
        );
        expect(citedHtml).toContain('data-message-citations="true"');
        expect(citedHtml).toContain("参考来源");
        expect(citedHtml).toContain("OpenAI Web Search");
        expect(citedHtml).not.toMatch(/href\s*=\s*"javascript:/i);
        expect(citedHtml).not.toContain("Blocked");
    });

    it("renders rollback checkpoint action on user messages with boundary notice and builds diff URLs", () => {
        const userWithCp = renderToStaticMarkup(
            createElement(MessageRow, {
                message: makeMessage({
                    role: 1,
                    status: 2,
                    content: "帮我修改 3 个文件",
                    checkpoint_id: "cp-1700000000000-abcd1234",
                }),
                canRollbackCheckpoint: true,
                onRollbackCheckpoint: () => {},
            }),
        );
        expect(userWithCp).toContain(
            'data-message-action="rollback-checkpoint"',
        );

        const userWithoutCp = renderToStaticMarkup(
            createElement(MessageRow, {
                message: makeMessage({
                    role: 1,
                    status: 2,
                    content: "纯问答不产生检查点",
                }),
                canRollbackCheckpoint: true,
                onRollbackCheckpoint: () => {},
            }),
        );
        expect(userWithoutCp).not.toContain(
            'data-message-action="rollback-checkpoint"',
        );

        const rollbackDialogSource = readFileSync(
            new URL(
                "../builtins/agent/src/RollbackDialog.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(rollbackDialogSource).toContain(".gitignore 忽略的文件");
        expect(rollbackDialogSource).toContain("node_modules/");
        expect(rollbackDialogSource).toContain("超过 10 MiB 的大文件");
        expect(rollbackDialogSource).toContain(".skynet-attachments/");
        expect(rollbackDialogSource).toContain("嵌套子 Git 仓库");
        expect(rollbackDialogSource).toContain("未还原");
        expect(rollbackDialogSource).toContain("刷新预览");

        expect(formatSkippedReasonLabel("nested_repo")).toBe("嵌套子仓库");
        expect(formatSkippedReasonLabel("too_large")).toBe("超过 10 MiB");
        expect(formatSkippedReasonLabel("unreadable")).toBe("无读取权限");
        expect(formatSkippedReasonLabel("special_file")).toBe("特殊文件类型");

        const validTree = "b".repeat(40);
        expect(
            canSubmitRollbackPreview({
                projectId: "p1",
                online: true,
                canRollback: true,
                submitting: false,
                localSubmitting: false,
                preview: {
                    loading: false,
                    error: "",
                    restored: 2,
                    deleted: 1,
                    treeId: validTree,
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                },
            }),
        ).toBe(true);
        // 离线、加载中、无改动、无效 tree_id、提交中均禁用确认
        expect(
            canSubmitRollbackPreview({
                projectId: "p1",
                online: false,
                canRollback: true,
                submitting: false,
                localSubmitting: false,
                preview: {
                    loading: false,
                    error: "",
                    restored: 2,
                    deleted: 0,
                    treeId: validTree,
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                },
            }),
        ).toBe(false);
        expect(
            canSubmitRollbackPreview({
                projectId: "p1",
                online: true,
                canRollback: true,
                submitting: false,
                localSubmitting: false,
                preview: {
                    loading: false,
                    error: "",
                    restored: 0,
                    deleted: 0,
                    treeId: validTree,
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                },
            }),
        ).toBe(false);
        expect(
            canSubmitRollbackPreview({
                projectId: "p1",
                online: true,
                canRollback: true,
                submitting: false,
                localSubmitting: true,
                preview: {
                    loading: false,
                    error: "",
                    restored: 1,
                    deleted: 0,
                    treeId: validTree,
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                },
            }),
        ).toBe(false);
        expect(
            canSubmitRollbackPreview({
                projectId: "p1",
                online: true,
                canRollback: true,
                submitting: false,
                localSubmitting: false,
                preview: {
                    loading: false,
                    error: "",
                    restored: 1,
                    deleted: 0,
                    treeId: "not-hex",
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                },
            }),
        ).toBe(false);

        const dialogClosedMarkup = renderToStaticMarkup(
            createElement(RollbackDialog, {
                target: null,
                projectId: "p1",
                online: true,
                canRollback: true,
                submitting: false,
                onClose: () => {},
                onConfirm: () => {},
            }),
        );
        expect(dialogClosedMarkup).toBe("");

        const projectFilesSource = readFileSync(
            new URL("../builtins/agent/src/ProjectFiles.tsx", import.meta.url),
            "utf8",
        );
        expect(projectFilesSource).toContain('data-project-files-tabs="true"');
        expect(projectFilesSource).toContain('label="改动汇总"');
    });

    it("formats inspect_video tool calls, video frame timestamps, and renders video attachments", () => {
        expect(
            isChatVideoCandidate({
                name: "demo.mp4",
                type: "video/mp4",
                size: 1024,
            }),
        ).toBe(true);
        expect(
            isChatVideoCandidate({
                name: "clip.webm",
                type: "",
                size: 1024,
            }),
        ).toBe(true);
        expect(
            isChatVideoCandidate({
                name: "notes.txt",
                type: "text/plain",
                size: 1024,
            }),
        ).toBe(false);

        expect(formatAttachmentMeta({ kind: "video", size_bytes: 2048 })).toBe(
            "视频 · 2 KiB",
        );
        expect(
            formatToolImageName(
                ".skynet-attachments/video-0123456789abcdef-02_t65.25s.jpg",
            ),
        ).toBe("第 2 帧 · 01:05.25");

        const metaPres = presentToolCall(
            makeToolCall({
                name: "inspect_video",
                arguments: JSON.stringify({
                    path: "recordings/demo.mp4",
                    action: "metadata",
                }),
            }),
        );
        expect(metaPres.node).toBe("视频查看");
        expect(metaPres.target).toBe("查看元信息 · recordings/demo.mp4");

        const framesPres = presentToolCall(
            makeToolCall({
                name: "inspect_video",
                arguments: JSON.stringify({
                    path: "recordings/demo.mp4",
                    action: "frames",
                    start_seconds: 1,
                    end_seconds: 8,
                    max_frames: 4,
                }),
            }),
        );
        expect(framesPres.node).toBe("视频查看");
        expect(framesPres.target).toContain("1s–8s");
        expect(framesPres.target).toContain("最多 4 帧");

        const userVideoHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                projectId: "proj-1",
                message: makeMessage({
                    role: 1,
                    status: 2,
                    content: "看看这段录屏",
                    attachments: [
                        {
                            name: "ui-flow.mp4",
                            mime_type: "video/mp4",
                            size_bytes: 1_048_576,
                            kind: "video",
                            path: ".skynet-attachments/11111111111111111111111111111111-ui-flow.mp4",
                        },
                    ],
                }),
            }),
        );
        expect(userVideoHtml).toContain('data-message-attachment-kind="video"');
        expect(userVideoHtml).toContain("ui-flow.mp4");
        expect(userVideoHtml).toContain("视频 · 1 MiB");
    });

    it("validates global max_concurrent_requests, renders subagent settings/usage/TaskPanel/FilePreviewDialog fallback, and preserves layout stability hooks", () => {
        expect(parseMaxConcurrentRequests("1")).toBe(1);
        expect(parseMaxConcurrentRequests("10")).toBe(10);
        expect(parseMaxConcurrentRequests("100")).toBe(100);
        expect(parseMaxConcurrentRequests("0")).toBeNull();
        expect(parseMaxConcurrentRequests("101")).toBeNull();
        expect(parseMaxConcurrentRequests("-5")).toBeNull();
        expect(parseMaxConcurrentRequests("1.5")).toBeNull();
        expect(parseMaxConcurrentRequests("")).toBeNull();

        expect(formatUsagePurposeLabel({ key: "subagent", label: "" })).toBe(
            "子智能体",
        );
        expect(formatTaskKind("subagent")).toBe("子智能体");
        expect(formatTaskKind("command")).toBe("后台命令");
        expect(formatTaskStatus("interrupted")).toBe("已中断");
        expect(formatTaskDuration(1000, 4200)).toBe("3.2s");
        expect(formatTaskDuration(1000, 73000)).toBe("1m 12s");

        const settingsHtml = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "r1",
                    providers: [
                        {
                            id: "p1",
                            name: "默认",
                            api_mode: "openai_responses",
                            base_url: "https://api.example.com/v1",
                            api_key_configured: true,
                            models: [{ id: "m1", name: "主模型" }],
                        },
                    ],
                    default_model_id: "p1/m1",
                    permission_model_id: "",
                    subagent_model_id: "p1/m1",
                    max_concurrent_requests: 12,
                },
                busy: false,
                send: async () => {},
            }),
        );
        expect(settingsHtml).toContain("子智能体模型");
        expect(settingsHtml).toContain("全局最大并发请求数");
        expect(settingsHtml).toContain("默认策略说明");
        expect(settingsHtml).toContain('value="12"');

        const usageHtml = renderToStaticMarkup(
            createElement(UsageStatsSettings, {
                state: {
                    version: 1,
                    sequence: 0,
                    configuration: {
                        url: "",
                        username: "alice",
                        userId: "u1",
                        enabled: true,
                    },
                    connection: {
                        status: "online",
                        epoch: 1,
                        gatewayOnline: true,
                        pending: {},
                    },
                    sessions: {},
                    models: [],
                    defaultModelId: "",
                    defaultReasoningEffort: "",
                    defaultContextWindow: 128000,
                    maxMessageLength: 20000,
                    selectedId: "",
                    drafts: {},
                    draftVersion: 0,
                    buffered: [],
                    syncing: false,
                    error: "",
                    notice: "",
                    projects: [],
                    projectPreferences: {},
                    cloudStorage: {
                        usage: null,
                        policy: null,
                        usageError: "",
                        adminError: "",
                        notice: "",
                    },
                    modelProvider: {
                        settings: null,
                        error: "",
                        notice: "",
                    },
                    usageStats: {
                        scope: "me",
                        range: "7d",
                        status: "ready",
                        total: {
                            input_tokens: 1000,
                            cached_tokens: 200,
                            output_tokens: 300,
                            requests: 3,
                        },
                        by_model: [],
                        by_purpose: [
                            {
                                key: "subagent",
                                label: "子智能体",
                                usage: {
                                    input_tokens: 600,
                                    cached_tokens: 100,
                                    output_tokens: 200,
                                    requests: 2,
                                },
                            },
                        ],
                        by_user: [],
                        error: "",
                    },
                },
                send: async () => {},
                isAdmin: false,
            }),
        );
        expect(usageHtml).toContain("子智能体");

        // 失权瞬间即使 state.usageStats 残留 scope="all"，非管理员视图绝不渲染全站汇总数值或他人用户名
        const revokedUsageHtml = renderToStaticMarkup(
            createElement(UsageStatsSettings, {
                state: {
                    version: 1,
                    sequence: 0,
                    configuration: {
                        url: "",
                        username: "alice",
                        userId: "u1",
                        enabled: true,
                    },
                    connection: {
                        status: "online",
                        epoch: 1,
                        gatewayOnline: true,
                        pending: {},
                    },
                    sessions: {},
                    models: [],
                    defaultModelId: "",
                    defaultReasoningEffort: "",
                    defaultContextWindow: 128000,
                    maxMessageLength: 20000,
                    selectedId: "",
                    drafts: {},
                    draftVersion: 0,
                    buffered: [],
                    syncing: false,
                    error: "",
                    notice: "",
                    projects: [],
                    projectPreferences: {},
                    cloudStorage: {
                        usage: null,
                        policy: null,
                        usageError: "",
                        adminError: "",
                        notice: "",
                    },
                    modelProvider: {
                        settings: null,
                        error: "",
                        notice: "",
                    },
                    usageStats: {
                        scope: "all",
                        range: "7d",
                        status: "ready",
                        total: {
                            input_tokens: 987654,
                            cached_tokens: 12345,
                            output_tokens: 54321,
                            requests: 777,
                        },
                        by_model: [
                            {
                                key: "p1/secret-m",
                                label: "机密模型",
                                usage: {
                                    input_tokens: 987654,
                                    cached_tokens: 12345,
                                    output_tokens: 54321,
                                    requests: 777,
                                },
                            },
                        ],
                        by_purpose: [],
                        by_user: [
                            {
                                user_id: "u2",
                                username: "bob-secret",
                                usage: {
                                    input_tokens: 987654,
                                    cached_tokens: 12345,
                                    output_tokens: 54321,
                                    requests: 777,
                                },
                            },
                        ],
                        error: "",
                    },
                },
                send: async () => {},
                isAdmin: false,
            }),
        );
        expect(revokedUsageHtml).toContain("个人视角");
        expect(revokedUsageHtml).not.toContain("bob-secret");
        expect(revokedUsageHtml).not.toContain("机密模型");
        expect(revokedUsageHtml).not.toContain("777");

        // TaskPanel + MessageRow 协作任务卡片渲染、合并与防抖动锚定校验
        const taskMsg = makeMessage({
            status: 1,
            tasks: [
                {
                    id: "sub-1-aaaa",
                    kind: "subagent",
                    title: "调研并发限流",
                    status: "running",
                    turn_count: 2,
                    output_path: ".skynet-tasks/s1/sub-1-aaaa-t2.md",
                    summary: "",
                    resumable: false,
                    created_at: 1700000000000,
                    finished_at: 0,
                    position: 2,
                    run_id: "run-1",
                },
                {
                    id: "cmd-2-bbbb",
                    kind: "command",
                    title: "运行全量构建",
                    status: "completed",
                    turn_count: 1,
                    output_path: ".skynet-tasks/s1/cmd-2-bbbb.log",
                    summary: "构建成功，共耗时 8 秒",
                    exit_code: 0,
                    resumable: false,
                    created_at: 1700000000000,
                    finished_at: 1700000008000,
                    position: 3,
                    run_id: "run-1",
                },
            ],
        });
        const mergedParts = compressAssistantParts(
            assistantParts(taskMsg),
            true,
        );
        const taskPart = mergedParts.find((part) => part.kind === "tasks");
        expect(taskPart?.kind === "tasks" ? taskPart.tasks.length : 0).toBe(2);

        const taskHtml = renderToStaticMarkup(
            createElement(TaskPanel, {
                tasks: taskMsg.tasks!,
                projectId: "proj-1",
                online: true,
                canCancel: true,
                onPreviewOutput: () => {},
                onCancelTask: () => {},
            }),
        );
        expect(taskHtml).toContain('data-agent-task-panel="true"');
        expect(taskHtml).toContain('data-agent-task-status-slot="true"');
        expect(taskHtml).toContain("调研并发限流");
        expect(taskHtml).toContain("第 2 轮");
        expect(taskHtml).toContain("查看报告");
        expect(taskHtml).toContain("查看日志");
        expect(taskHtml).toContain('data-agent-task-cancel="sub-1-aaaa"');
        expect(taskHtml).not.toContain('data-agent-task-cancel="cmd-2-bbbb"');

        // 取消中任务展示“取消中”固定槽位文案，防止重复点击且不抖动
        const cancellingTaskHtml = renderToStaticMarkup(
            createElement(TaskPanel, {
                tasks: [
                    {
                        id: "sub-1-aaaa",
                        kind: "subagent",
                        title: "调研并发限流",
                        status: "running",
                        turn_count: 1,
                        output_path: "",
                        summary: "",
                        resumable: false,
                        created_at: 1700000001000,
                        finished_at: 0,
                        position: 2,
                        run_id: "r1",
                    },
                ],
                projectId: "proj-1",
                online: true,
                canCancel: true,
                cancellingTaskIds: new Set(["sub-1-aaaa"]),
                onCancelTask: () => {},
            }),
        );
        expect(cancellingTaskHtml).toContain("取消中");
        expect(cancellingTaskHtml).toContain(
            'data-agent-task-status="cancelling"',
        );

        // PlanBar 与 waitingSummary 共享单行头部槽位，不叠高跳动
        const planWaitHtml = renderToStaticMarkup(
            createElement(PlanBar, {
                steps: [{ title: "分析模块", status: "in_progress" }],
                waitingSummary: "等待 2 个任务 · 可随时插话",
            }),
        );
        expect(planWaitHtml).toContain('data-agent-plan-bar="true"');
        expect(planWaitHtml).toContain('data-agent-waiting-bar="true"');
        expect(planWaitHtml).toContain("等待 2 个任务 · 可随时插话");
        expect(planWaitHtml).toContain("0/1");

        // 从 TaskPanel 打开未知大小的报告/日志时，首帧呈现加载态而非闪现空白 CodeBlock
        const pendingPreviewHtml = renderToStaticMarkup(
            createElement(FilePreviewDialog, {
                projectId: "proj-1",
                online: true,
                file: {
                    name: "sub-1-aaaa-t1.md",
                    path: ".skynet-tasks/s1/sub-1-aaaa-t1.md",
                    kind: "file",
                    size_bytes: 0,
                    mtime: 0,
                },
                onClose: () => {},
            }),
        );
        expect(pendingPreviewHtml).toContain("正在加载文件内容");
        expect(pendingPreviewHtml).not.toContain("project-file-preview-code");

        // 工具调用文案覆盖新增 4 个协作工具
        expect(
            presentToolCall(
                makeToolCall({
                    name: "spawn_subagent",
                    arguments: JSON.stringify({
                        title: "模块梳理",
                        prompt: "分析入口",
                    }),
                }),
            ),
        ).toMatchObject({ node: "子智能体", target: "模块梳理" });
        expect(
            presentToolCall(
                makeToolCall({
                    name: "wait_tasks",
                    arguments: JSON.stringify({
                        task_ids: ["sub-1", "sub-2"],
                        mode: "all",
                    }),
                }),
            ),
        ).toMatchObject({
            node: "等待任务",
            target: "等待 2 个任务（全部完成）",
        });

        // 超 256 KiB 日志预览降级引导一键下载
        const bigLogHtml = renderToStaticMarkup(
            createElement(FilePreviewDialog, {
                projectId: "proj-1",
                online: true,
                file: {
                    name: "cmd-2-bbbb.log",
                    path: ".skynet-tasks/s1/cmd-2-bbbb.log",
                    kind: "file",
                    size_bytes: 512 * 1024,
                    mtime: 1700000000,
                },
                onClose: () => {},
            }),
        );
        expect(bigLogHtml).toContain("文件超过在线预览上限");
        expect(bigLogHtml).toContain("下载完整文件");

        // 校验布局稳定性约束：TaskPanel 使用 vAlign="start"，ModelProviderSettings 走 onBlurCapture，view.tsx 集成等待条与预览弹窗
        const taskPanelSource = readFileSync(
            new URL("../builtins/agent/src/TaskPanel.tsx", import.meta.url),
            "utf8",
        );
        expect(taskPanelSource).toContain('vAlign="start"');
        const providerSource = readFileSync(
            new URL(
                "../builtins/agent/src/ModelProviderSettings.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(providerSource).toContain("onBlurCapture");
        const viewSource = readFileSync(
            new URL("../builtins/agent/src/view.tsx", import.meta.url),
            "utf8",
        );
        expect(viewSource).toContain('data-agent-waiting-bar="true"');
        expect(viewSource).toContain("FilePreviewDialog");
    });

    it("renders monitor model/reasoning controls, monitor usage label, continue execution action, and read-only prefix fork helpers", () => {
        // 1. 「任务监控」用途标签
        expect(
            formatUsagePurposeLabel({ key: "monitor", label: "monitor" }),
        ).toBe("任务监控");

        // 2. ModelProviderSettings 渲染「任务监控模型」与「任务监控思考深度」选择器（含关闭不思考与受支持档位）
        const providerHtml = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "rev-mon-ui",
                    default_model_id: "p1/m1",
                    permission_model_id: "",
                    subagent_model_id: "p1/m2",
                    monitor_model_id: "p1/m2",
                    monitor_reasoning_effort: "",
                    max_concurrent_requests: 10,
                    providers: [
                        {
                            id: "p1",
                            name: "DeepSeek",
                            api_mode: "openai_responses",
                            base_url: "https://api.example.com/v1",
                            api_key_configured: true,
                            reasoning_efforts: ["low", "high"],
                            models: [
                                { id: "m1", name: "主模型" },
                                { id: "m2", name: "轻量模型" },
                            ],
                        },
                    ],
                },
                busy: false,
                send: () => Promise.resolve(),
            }),
        );
        expect(providerHtml).toContain("任务监控模型");
        expect(providerHtml).toContain("任务监控思考深度");
        expect(providerHtml).toContain("关闭（不思考）");

        // 2b. 监控模型/思考深度纯函数过滤与联动校准（含供应商不支持思考时锁定禁用提示）
        const sampleDrafts = initialProviderDrafts(
            [
                {
                    id: "p1",
                    name: "P1",
                    api_mode: "openai_responses",
                    base_url: "https://api.example.com/v1",
                    api_key_configured: true,
                    reasoning_efforts: ["low", "high"],
                    models: [
                        { id: "m1", name: "主模型" },
                        { id: "m2", name: "轻量模型" },
                    ],
                },
                {
                    id: "p2",
                    name: "P2",
                    api_mode: "openai_responses",
                    base_url: "https://api2.example.com/v1",
                    api_key_configured: true,
                    reasoning_efforts: [],
                    models: [{ id: "no-think", name: "无思考模型" }],
                },
            ],
            [],
        );
        expect(effortsForMonitorModel(sampleDrafts, "")).toEqual([
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
        ]);
        expect(effortsForMonitorModel(sampleDrafts, "p1/m2")).toEqual([
            "low",
            "high",
        ]);
        expect(effortsForMonitorModel(sampleDrafts, "p2/no-think")).toEqual([]);
        expect(alignMonitorEffort(sampleDrafts, "p1/m2", "")).toBe("");
        expect(alignMonitorEffort(sampleDrafts, "p1/m2", "medium")).toBe("low");
        expect(alignMonitorEffort(sampleDrafts, "p2/no-think", "high")).toBe(
            "",
        );
        expect(alignMonitorEffort(sampleDrafts, "", "xhigh")).toBe("xhigh");
        const lockedEffortHtml = renderToStaticMarkup(
            createElement(ModelProviderSettings, {
                settings: {
                    revision: "rev-mon-locked",
                    default_model_id: "p2/no-think",
                    permission_model_id: "",
                    subagent_model_id: "",
                    monitor_model_id: "p2/no-think",
                    monitor_reasoning_effort: "",
                    max_concurrent_requests: 10,
                    providers: [
                        {
                            id: "p2",
                            name: "P2",
                            api_mode: "openai_responses",
                            base_url: "https://api2.example.com/v1",
                            api_key_configured: true,
                            reasoning_efforts: [],
                            models: [{ id: "no-think", name: "无思考模型" }],
                        },
                    ],
                },
                busy: false,
                send: () => Promise.resolve(),
            }),
        );
        expect(lockedEffortHtml).toContain("任务监控思考深度");
        expect(lockedEffortHtml).toContain("disabled");

        // 3. findLastValidForkAnchor 精准停在首个 gap-*、中断工具或未落盘 finish 占位轮次前，且分页态返回 null
        const validTurn1: ChatMessage = {
            id: "a1",
            role: 2,
            content: "第1轮完成",
            created_at: 1700000001000,
            status: 2,
            run_id: "r1",
            error: null,
            ret: 0,
            tool_calls: [],
            reasoning: [],
            replies: [],
        };
        const unfinishedCorruptTurn2: ChatMessage = {
            ...validTurn1,
            id: "a2-unfin",
            status: 4,
            error: {
                message:
                    "服务中断，可发送消息继续（如有尚未执行的排队插话请重新发送）",
                retryable: false,
            },
        };
        const gapMsg: ChatMessage = {
            id: "gap-4",
            role: 2,
            content: "历史损坏占位",
            created_at: 1700000002000,
            status: 4,
            run_id: "",
            error: null,
            ret: 0,
            tool_calls: [],
            reasoning: [],
            replies: [],
        };
        const afterGap: ChatMessage = {
            ...validTurn1,
            id: "a2",
            content: "损坏后的消息不应选中",
        };
        expect(
            findLastValidForkAnchor([
                validTurn1,
                unfinishedCorruptTurn2,
                gapMsg,
                afterGap,
            ])?.id,
        ).toBe("a1");
        expect(
            findLastValidForkAnchor([unfinishedCorruptTurn2, gapMsg]),
        ).toBeNull();
        expect(
            findLastValidForkAnchor([validTurn1, gapMsg, afterGap], 5),
        ).toBeNull();
        expect(findLastValidForkAnchor([gapMsg, afterGap])).toBeNull();

        // 4. buildContinueExecutionPrompt 按 task.id 最新轮次去重，不误报已续跑完成的旧中断轮次
        const cancelledMsg: ChatMessage = {
            ...validTurn1,
            id: "a-cancel",
            status: 3,
            tasks: [
                {
                    id: "sub-1-aabbccdd",
                    kind: "subagent",
                    title: "深度代码调研",
                    status: "interrupted",
                    turn_count: 1,
                    output_path: "",
                    summary: "",
                    resumable: true,
                    created_at: 1700000001000,
                    finished_at: 1700000005000,
                    position: 1,
                    run_id: "r1:task:sub-1-aabbccdd",
                },
                {
                    id: "sub-2-11223344",
                    kind: "subagent",
                    title: "已完成调研",
                    status: "interrupted",
                    turn_count: 1,
                    output_path: "",
                    summary: "",
                    resumable: true,
                    created_at: 1700000001000,
                    finished_at: 1700000002000,
                    position: 2,
                    run_id: "r1:task:sub-2-11223344",
                },
                {
                    id: "sub-2-11223344",
                    kind: "subagent",
                    title: "已完成调研",
                    status: "completed",
                    turn_count: 2,
                    output_path: ".skynet-tasks/s/sub-2-11223344-t2.md",
                    summary: "完成",
                    resumable: true,
                    created_at: 1700000003000,
                    finished_at: 1700000006000,
                    position: 3,
                    run_id: "r1:task:sub-2-11223344:t2",
                },
            ],
        };
        const contPrompt = buildContinueExecutionPrompt(cancelledMsg);
        expect(contPrompt).toContain("message_subagent");
        expect(contPrompt).toContain("sub-1-aabbccdd");
        expect(contPrompt).not.toContain("sub-2-11223344");

        // 5. MessageRow 对已取消（含空正文取消）与不可重试失败展示「继续执行」；可重试失败维持「重试本轮任务」不重复展示
        const cancelledHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: cancelledMsg,
                online: true,
                canContinue: true,
                onContinue: () => {},
            }),
        );
        expect(cancelledHtml).toContain('data-agent-continue-button="true"');
        expect(cancelledHtml).toContain("继续执行");

        const emptyCancelledHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: {
                    ...validTurn1,
                    id: "a-empty-cancel",
                    content: "",
                    status: 3,
                    tasks: [],
                },
                online: true,
                canContinue: true,
                onContinue: () => {},
            }),
        );
        expect(emptyCancelledHtml).toContain(
            'data-agent-continue-button="true"',
        );
        expect(emptyCancelledHtml).toContain("继续执行");

        const noticeHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: { ...validTurn1, id: "a-stream", status: 1 },
                online: true,
                statusNotice: "工具执行耗时较长，正在持续巡检，可随时停止。",
            }),
        );
        expect(noticeHtml).toContain('aria-label="任务状态提示"');

        const nonRetryFailHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: {
                    ...validTurn1,
                    id: "a-fail",
                    status: 4,
                    error: {
                        message: "服务中断，任务已停止",
                        retryable: false,
                    },
                },
                online: true,
                canContinue: true,
                onContinue: () => {},
            }),
        );
        expect(nonRetryFailHtml).toContain('data-agent-continue-button="true"');
        expect(nonRetryFailHtml).toContain("继续执行");

        const retryableFailHtml = renderToStaticMarkup(
            createElement(MessageRow, {
                message: {
                    ...validTurn1,
                    id: "a-retry",
                    status: 4,
                    error: { message: "临时错误", retryable: true },
                },
                online: true,
                canRetry: true,
                onRetry: () => {},
                canContinue: false,
            }),
        );
        expect(retryableFailHtml).toContain("重试本轮任务");
        expect(retryableFailHtml).not.toContain(
            'data-agent-continue-button="true"',
        );

        // 6. view.tsx 接入只读有效前缀分叉按钮与继续执行入口
        const viewSource = readFileSync(
            new URL("../builtins/agent/src/view.tsx", import.meta.url),
            "utf8",
        );
        expect(viewSource).toContain('data-agent-readonly-fork="true"');
        expect(viewSource).toContain("从最后完整处分叉继续");
        expect(viewSource).toContain("buildContinueExecutionPrompt");
    });

    it("Task 3.2: SessionDrawer binds isCollapsed to !isOpen and splits clear/debounce/invalidation search effects", () => {
        const sidebarSource = readFileSync(
            new URL(
                "../builtins/agent/src/SessionSidebar.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(sidebarSource).toContain("isCollapsed={!isOpen}");
        expect(sidebarSource).not.toContain("isCollapsed={false}");
        expect(sidebarSource).not.toContain("remoteSearchQuery");
        expect(sidebarSource).toContain("searchInvalidationSeq");
        expect(sidebarSource).toContain("lastInvalidationSeqRef");
        expect(sidebarSource).toContain(
            "[isCollapsed, online, runningOnly, trimmedQuery]",
        );
    });

    it("Task 4.1: ProjectChanges guards out-of-order diffs, avoids project-switch 404, formats truncated counts, and handles oversized first hunk + retry", () => {
        // 1. 缓存键必须同时隔离 viewSeq / projectId / baseId / path，避免同名路径跨项目或跨基线混入旧内容
        const k1 = projectChangesDiffCacheKey(1, "p1", "baseline", "src/a.ts");
        const k2 = projectChangesDiffCacheKey(2, "p1", "baseline", "src/a.ts");
        const k3 = projectChangesDiffCacheKey(1, "p2", "baseline", "src/a.ts");
        const k4 = projectChangesDiffCacheKey(1, "p1", "cp-1", "src/a.ts");
        expect(new Set([k1, k2, k3, k4]).size).toBe(4);

        // 2. 顶部数量徽标在截断时展示完整受控文件总数，避免 500 截断造成误导
        const baseSummary = {
            project_id: "p1",
            has_baseline: true,
            base_checkpoint_id: "cp-1",
            checkpoints: [],
            files: Array.from({ length: 500 }, (_, idx) => ({
                path: `f-${idx}.ts`,
                status: "modified" as const,
                additions: 1,
                deletions: 0,
                binary: false,
            })),
            total_additions: 500,
            total_deletions: 0,
            restored_count: 420,
            deleted_count: 185,
            truncated: true,
        };
        expect(formatChangesCountLabel(baseSummary)).toBe(
            "已展示 500 / 共 605 个文件",
        );
        expect(
            formatChangesCountLabel({
                ...baseSummary,
                files: baseSummary.files.slice(0, 3),
                truncated: false,
            }),
        ).toBe("3 个文件");

        // 3. 核验 ProjectChanges 源码具备 lastProjectRef 切项目复基线、seqRef/mountedRef 乱序与卸载守卫、首个 hunk 超 128 KiB 提示与重试入口
        const changesSource = readFileSync(
            new URL(
                "../builtins/agent/src/ProjectChanges.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(changesSource).toContain("lastProjectRef");
        expect(changesSource).toContain("mountedRef");
        expect(changesSource).toContain("requestSeq !== seqRef.current");
        expect(changesSource).toContain("首个变更块过大");
        expect(changesSource).toContain('label="重试"');

        // 4. Task 4.2: buildProjectChangeDiffUrl 携带 tree_id 与重命名 old_path，ProjectChanges 显式处理 409 刷新汇总
        const treeHex = "a".repeat(40);
        const renamedUrl = buildProjectChangeDiffUrl(
            "p1",
            "src/new.ts",
            "cp-1",
            treeHex,
            "src/old.ts",
        );
        expect(renamedUrl).toContain(`tree_id=${treeHex}`);
        expect(renamedUrl).toContain("old_path=src%2Fold.ts");
        expect(renamedUrl).toContain("base=cp-1");

        const samePathUrl = buildProjectChangeDiffUrl(
            "p1",
            "src/a.ts",
            undefined,
            treeHex,
            "src/a.ts",
        );
        expect(samePathUrl).toContain(`tree_id=${treeHex}`);
        expect(samePathUrl).not.toContain("old_path=");
        expect(changesSource).toContain("err.status === 409");
        expect(changesSource).toContain('label="刷新改动汇总"');
    });

    it("formats app_repo tool calls and treats app_repo as a risk boundary tool", () => {
        const cloneTool = makeToolCall({
            id: "repo-1",
            name: "app_repo",
            arguments: JSON.stringify({ action: "clone", app_id: "notes" }),
        });
        const pushTool = makeToolCall({
            id: "repo-2",
            name: "app_repo",
            arguments: JSON.stringify({ action: "push", app_id: "notes" }),
        });
        expect(isCompressibleSuccessTool(cloneTool)).toBe(false);
        expect(isCompressibleSuccessTool(pushTool)).toBe(false);
        const clonePres = presentToolCall(cloneTool);
        expect(clonePres.node).toBe("应用仓库");
        expect(clonePres.target).toBe("克隆应用仓库 notes (main)");
        const pushPres = presentToolCall(pushTool);
        expect(pushPres.node).toBe("应用仓库");
        expect(pushPres.target).toBe("推送应用仓库 notes (main)");
    });

    it("validates CLI auth inputs, formats workflow usage purpose, and renders deterministic lock recovery without force unlock", () => {
        expect(formatUsagePurposeLabel({ key: "workflow", label: "" })).toBe(
            "工作台编排",
        );
        expect(cliAuthStatusMeta("locked_unconfirmed")).toEqual({
            label: "旧沙盒未确认",
            variant: "error",
        });
        expect(formatCliAuthMode("adc")).toBe("GCP ADC 凭据");
        expect(validateApiKeyInput("")).toContain("API Key");
        expect(validateApiKeyInput("sk-abc\n123")).toContain("换行");
        expect(validateApiKeyInput("sk-valid-key")).toBe("");
        expect(validateAdcJsonInput("{bad")).toContain("格式无效");
        expect(validateAdcJsonInput("[]")).toContain("JSON 对象");
        expect(validateAdcJsonInput('{"type":"authorized_user"}')).toBe("");
        expect(validateCallbackCodeInput("")).toContain("授权码");
        expect(validateCallbackCodeInput("4/valid-code")).toBe("");

        const state = initialAgentState();
        state.connection.status = "online";
        state.cliAuth = {
            status: "ready",
            error: "",
            notice: "",
            kernelErrors: {},
            kernelNotices: {},
            kernels: {
                agy: {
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
                codex: {
                    kernel_type: "codex",
                    authorized: true,
                    auth_mode: "oauth",
                    account_label: "alice@openai.com",
                    status: "locked_unconfirmed",
                    message: "旧沙盒未确认销毁",
                    updated_at: 1700000000000,
                    models: [],
                    default_model_id: "gpt-5.4",
                    busy: false,
                    active_exec: {
                        exec_id: "exec-99",
                        state: "unconfirmed",
                        template_name: "codex-rw",
                        lease_key: "chat-demo",
                        pod_name: "sbx-codex-99",
                        pod_uid: "uid-99",
                        started_at: 1700000000000,
                    },
                    quota_summary: "",
                },
            },
            flows: {
                agy: {
                    kernel_type: "agy",
                    flow_id: "f-agy",
                    flow_state: "pending",
                    verification_url:
                        "https://accounts.google.com/o/oauth2/auth",
                    user_code: "",
                    needs_callback_code: true,
                    message: "",
                },
            },
        };

        const html = renderToStaticMarkup(
            createElement(CliAuthSettings, {
                state,
                send: async () => {},
            }),
        );
        expect(html).toContain("Antigravity");
        expect(html).toContain("Codex");
        expect(html).not.toContain("Antigravity (Neon)");
        expect(html).not.toContain("Codex (GPT)");
        expect(html).toContain("重新检查并销毁旧沙盒");
        expect(html).toContain("sbx-codex-99");
        expect(html).not.toContain("强制解锁");
        expect(html).toContain("https://accounts.google.com/o/oauth2/auth");
        expect(html).toContain("提交授权码");

        // ModelControl 在外部草稿内核下渲染内核简称与模型名
        const draftState = initialAgentState();
        draftState.connection.status = "online";
        draftState.draftKernelType = "codex";
        draftState.kernels = [
            {
                type: "native",
                display_name: "内置引擎",
                authorized: false,
                auth_mode: "",
                account_label: "",
                status: "unauthorized",
                message: "",
                models: [],
                default_model_id: "",
                busy: false,
                quota_summary: "",
            },
            {
                type: "codex",
                display_name: "Codex",
                authorized: true,
                auth_mode: "oauth",
                account_label: "alice@openai.com",
                status: "authorized",
                message: "",
                models: [
                    {
                        id: "gpt-6.3-astra",
                        name: "GPT-6.3-Astra",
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
                    },
                ],
                default_model_id: "gpt-6.3-astra",
                busy: false,
                quota_summary: "",
            },
        ];
        draftState.draftKernelModels = {
            codex: {
                modelId: "gpt-6.3-astra",
                reasoningEffort: "ultra",
                fastMode: true,
            },
        };
        const modelHtml = renderToStaticMarkup(
            createElement(ModelControl, {
                state: draftState,
                send: async () => {},
            }),
        );
        expect(modelHtml).toContain("Codex · GPT-6.3-Astra");
        expect(modelHtml).toContain("超强");
        expect(modelHtml).toContain('data-agent-model-fast-badge="true"');
        expect(formatReasoningEffort("ultra")).toBe("超强");
        expect(formatReasoningEffort("persistent")).toBe("持续");

        // Codex exec_command（cmd 与旧历史 command 字段）、file_change 与 web_search 及 Agy 通用参数展示
        const codexCmd = presentToolCall(
            makeToolCall({
                name: "exec_command",
                arguments: JSON.stringify({
                    cmd: "echo hello",
                    cwd: "/workspace",
                }),
                working_directory: "/workspace",
            }),
        );
        expect(codexCmd.target).toBe("echo hello");
        expect(codexCmd.detailCode?.language).toBe("bash");

        const legacyCodexCmd = presentToolCall(
            makeToolCall({
                name: "exec_command",
                arguments: JSON.stringify({ command: "ls -la" }),
            }),
        );
        expect(legacyCodexCmd.target).toBe("ls -la");

        const codexFileChange = presentToolCall(
            makeToolCall({
                name: "file_change",
                arguments: JSON.stringify({
                    changes: [
                        {
                            path: "src/app.ts",
                            kind: "update",
                            diff: "@@ -1,1 +1,2 @@\n-old\n+new\n+more\n",
                        },
                    ],
                }),
                changed_files: ["src/app.ts"],
            }),
        );
        expect(codexFileChange.node).toBe("修改文件");
        expect(codexFileChange.target).toBe("src/app.ts");
        expect(codexFileChange.additions).toBe(2);
        expect(codexFileChange.deletions).toBe(1);
        expect(codexFileChange.detailCode?.language).toBe("diff");

        const codexSearch = presentToolCall(
            makeToolCall({
                name: "web_search",
                arguments: JSON.stringify({ query: "ACP protocol spec" }),
            }),
        );
        expect(codexSearch.node).toBe("联网搜索");
        expect(codexSearch.target).toBe("ACP protocol spec");

        const agyFallback = presentToolCall(
            makeToolCall({
                name: "read_file_tool",
                arguments: JSON.stringify({ file_path: "README.md" }),
            }),
        );
        expect(agyFallback.target).toBe("README.md");
    });

    it("Task 2.6: isolates chat sidebar from workbench projects, formats workflow tools, locks ProjectChanges baseline, and resolves legal recovery options", () => {
        // 1. 同名工作台项目与工作台会话绝不混入普通对话侧栏
        const wbSession = makeSession("s-wb", {
            project_id: "p-wb-1",
            cloud_project: "游戏开发",
            session: { scope: "workbench", workflow_role: "planner" },
        });
        const chatSession = makeSession("s-chat", {
            project_id: "p-chat-1",
            cloud_project: "游戏开发",
            session: { scope: "chat" },
        });
        const groups = groupSessionsByProject(
            [wbSession, chatSession],
            [
                {
                    id: "p-wb-1",
                    cloud_project: "游戏开发",
                    display_name: "工作台版游戏开发",
                    scope: "workbench",
                },
                {
                    id: "p-chat-1",
                    cloud_project: "游戏开发",
                    display_name: "对话版游戏开发",
                    scope: "chat",
                },
                {
                    id: "p-wb-only",
                    cloud_project: "仅工作台项目",
                    scope: "workbench",
                },
            ],
            "",
        );
        expect(groups).toHaveLength(1);
        expect(groups[0].name).toBe("对话版游戏开发");
        expect(groups[0].sessions.map((s) => s.session.id)).toEqual(["s-chat"]);

        // 2. 指挥官工具卡片友好展示
        const stateTool = presentToolCall(
            makeToolCall({
                name: "workflow_get_state",
                arguments: JSON.stringify({ include_runs: true }),
            }),
        );
        expect(stateTool.node).toBe("工作台状态");
        const proposeTool = presentToolCall(
            makeToolCall({
                name: "workflow_propose_changes",
                arguments: JSON.stringify({
                    kind: "split_task",
                    rationale: "拆分为两步更稳妥",
                    payload: { sub_tasks: [{ title: "A" }, { title: "B" }] },
                }),
            }),
        );
        expect(proposeTool.node).toBe("工作台提案");
        expect(proposeTool.target).toContain("split_task");

        // 3. ProjectChanges 固定基线与 skipped_paths 提示校验
        const changesSource = readFileSync(
            new URL(
                "../builtins/agent/src/ProjectChanges.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(changesSource).toContain("fixedBaseCheckpointId");
        expect(changesSource).toContain("data-project-changes-fixed-base");
        expect(changesSource).toContain("data-project-changes-skipped");

        // 4. 工作台看板分组与按 blocked_reason 合法恢复策略
        const baseTask = {
            id: "t-1",
            project_id: "wp-1",
            milestone_id: "",
            title: "实现关卡",
            description: "",
            acceptance_criteria: "",
            flow_mode: "standard",
            order: 1,
            stage: "implement",
            round: 1,
            status: "needs_human",
            blocked_reason: "implement_interrupted",
            plan_content: "",
            plan_version: 1,
            review_summary: "",
            base_checkpoint_id: "wf-t-1-base",
            current_run_id: "",
            implement_dispatched: true,
            active_exec: null,
            step_auto_resume_count: 0,
            change_notes: [],
            parent_task_id: "",
            split_into_task_ids: [],
            stage_sessions: [],
            cooldown_until: 0,
            source_proposal_id: "",
            revision: 3,
            updated_at: 1000,
        };
        expect(taskKanbanColumnId(baseTask)).toBe("attention");
        expect(legalRecoveryOptions(baseTask).map((opt) => opt.action)).toEqual(
            ["continue_implement", "rollback_and_redo", "redraft"],
        );
        // 存在未确认 active_exec 时禁止直接恢复，必须先 retryDestroy
        expect(
            legalRecoveryOptions({
                ...baseTask,
                active_exec: {
                    exec_id: "ex-1",
                    state: "unconfirmed",
                    template_name: "cli_workspace",
                    lease_key: "wf:1",
                    pod_name: "sb-1",
                    pod_uid: "uid-1",
                    started_at: 100,
                },
            }),
        ).toEqual([]);
        expect(
            legalRecoveryOptions({
                ...baseTask,
                stage: "final_review",
                base_checkpoint_id: "",
                implement_dispatched: false,
                blocked_reason: "final_review_rejected",
            }).map((opt) => opt.action),
        ).toEqual(["redraft", "rereview", "approve_plan"]);
        // P0-1 回归：未进入编码阶段即便 blocked_reason=change_requested / plan_updated，也严禁提供 continue_implement
        expect(
            isImplementEntered({
                ...baseTask,
                stage: "review_loop",
                base_checkpoint_id: "",
                implement_dispatched: false,
            }),
        ).toBe(false);
        expect(
            legalRecoveryOptions({
                ...baseTask,
                stage: "review_loop",
                base_checkpoint_id: "",
                implement_dispatched: false,
                blocked_reason: "change_requested",
            }).map((opt) => opt.action),
        ).toEqual(["redraft", "rereview", "approve_plan"]);
        expect(
            legalRecoveryOptions({
                ...baseTask,
                stage: "pending_approval",
                base_checkpoint_id: "",
                implement_dispatched: false,
                blocked_reason: "change_requested",
            }),
        ).toEqual([]);
        // P1-1 回归：正常编码运行中的 active_exec 不得判定为未确认异常沙盒；非 running 或 unconfirmed 才触发核查销毁
        const runningExec = {
            exec_id: "ex-live",
            state: "running",
            template_name: "codex-rw",
            lease_key: "workflow:wp-1:t-1",
            pod_name: "sb-live",
            pod_uid: "uid-live",
            started_at: 100,
        };
        expect(
            hasUnconfirmedActiveExec({
                ...baseTask,
                status: "running",
                active_exec: runningExec,
            }),
        ).toBe(false);
        expect(
            hasUnconfirmedActiveExec({
                ...baseTask,
                status: "running",
                active_exec: { ...runningExec, state: "unconfirmed" },
            }),
        ).toBe(true);
        expect(
            hasUnconfirmedActiveExec({
                ...baseTask,
                status: "needs_human",
                active_exec: runningExec,
            }),
        ).toBe(true);
        const drawerSource = readFileSync(
            new URL(
                "../builtins/agent/src/workbench/TaskDetailDrawer.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(drawerSource).toContain("hasUnconfirmedActiveExec(task)");
        expect(drawerSource).toContain("isImplementEntered(task)");
        expect(
            parseProposalPayload({
                id: "pr-1",
                project_id: "wp-1",
                source_session_id: "",
                source_task_id: "",
                target_task_revision: 0,
                kind: "add_task",
                rationale: "",
                payload_json: JSON.stringify({ title: "新任务" }),
                status: "pending",
                revision: 1,
                created_at: 1,
                updated_at: 1,
            }),
        ).toEqual({ title: "新任务" });
    });

    it("keeps complex Agent popovers solid while inheriting shared frosted menus/InfoPopovers and preserving effort slider + project bar a11y fallbacks", () => {
        const modelControl = readFileSync(
            new URL("../builtins/agent/src/ModelControl.tsx", import.meta.url),
            "utf8",
        );
        const composer = readFileSync(
            new URL("../builtins/agent/src/Composer.tsx", import.meta.url),
            "utf8",
        );
        const agentCss = readFileSync(
            new URL("../builtins/agent/src/styles.css", import.meta.url),
            "utf8",
        );
        const agentView = readFileSync(
            new URL("../builtins/agent/src/view.tsx", import.meta.url),
            "utf8",
        );

        // Agent relies on AppBoundary (viewport.css) for shared frosted menus/InfoPopovers without bundling S1 shaders.
        expect(agentView).toContain("AppBoundary");
        expect(agentView).not.toContain("@skynet/ui/s1");

        // Complex operational Popovers stay solid (never carry menu role or info-popover attribute).
        expect(modelControl).toContain('data-agent-model-popover="effort"');
        expect(modelControl).toContain(
            'containerClassName="agent-effort-slider"',
        );
        expect(modelControl).not.toContain("data-info-popover-content");
        expect(composer).toContain('label="添加聊天附件"');
        expect(composer).not.toContain("data-info-popover-content");

        // Fixed 88% project bar preserves all three accessibility solid fallbacks and does not track low slider values.
        expect(agentCss).toContain('[data-agent-project-bar="true"]');
        expect(agentCss).not.toContain("--skynet-menu-");
        expect(agentCss).toContain(
            ':where(:root[data-reduce-transparency="true"]) [data-agent-project-bar="true"]',
        );
        expect(agentCss).toContain(
            "@media (prefers-reduced-transparency: reduce)",
        );
        expect(agentCss).toContain("@media (prefers-contrast: more)");
    });
});
