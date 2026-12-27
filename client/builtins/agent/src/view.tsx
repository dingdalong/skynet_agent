import {
    Fragment,
    useCallback,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
} from "react";
import { createRoot } from "react-dom/client";
import {
    AppShell,
    Badge,
    Banner,
    Button,
    Center,
    ChatLayout,
    ChatMessageList,
    ChatSystemMessage,
    Dialog,
    DialogHeader,
    EmptyState,
    HStack,
    Icon,
    IconButton,
    LayerProvider,
    Layout,
    LayoutContent,
    LayoutFooter,
    LayoutHeader,
    Spinner,
    StatusDot,
    Text,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    DocumentDuplicateIcon,
    ExclamationTriangleIcon,
    FolderIcon,
    FolderOpenIcon,
} from "@heroicons/react/24/outline";
import {
    AppBoundary,
    useAppSnapshot,
    usePaneToolbar,
} from "@skynet/app-sdk/react";
import { InfoPopover } from "@skynet/ui";
import { app } from "@skynet/app-sdk";
import {
    activeKernelCapabilities,
    activeKernelType,
    activeProjectId,
    canRetryUserMessage,
    cancellingTaskIds,
    creatingProject,
    isAnsweringQuestion,
    isCancellingRun,
    isForkingSession,
    isRewindingSession,
    isRollingBackWorkspace,
    isSending,
    isWorkbenchSession,
    isWorkflowAutomatedSession,
    kernelShortLabel,
    latestAssistant,
    pendingQuestion,
    resolveMaxMessageBytes,
    waitingSummary,
    workflowProjectPendingProposals,
} from "@skynet/agent-client/selectors";
import type {
    AgentState,
    AgentTask,
    ChatMessage,
} from "@skynet/agent-client/types";
import { Composer, type ComposerHandle, type Send } from "./Composer";
import { AgentSettings, type SettingsTab } from "./AgentSettings";
import { focusAfterModalClose } from "./AgentSurface";
import { Connection } from "./Connection";
import { FilePreviewDialog } from "./FilePreviewDialog";
import { MessageRow } from "./Messages";
import { PlanBar } from "./PlanBar";
import { ProjectFiles } from "./ProjectFiles";
import { QuestionCard } from "./QuestionCard";
import { RollbackDialog, type RollbackTarget } from "./RollbackDialog";
import { SessionDrawer, SessionSideNav } from "./SessionSidebar";
import { WelcomeView } from "./WelcomeView";
import { WorkbenchView } from "./workbench/WorkbenchView";
import { workflowRoleMeta } from "./workbench/workbenchHelpers";
import {
    appendStarterPromptToDraft,
    buildContinueExecutionPrompt,
    connectionStatusMeta,
    findLastValidForkAnchor,
    isPresetStarterDraft,
    messageDateLabel,
    shouldShowDateDivider,
    taskOutputFileEntry,
    type ProjectFileEntry,
    type StarterPrompt,
} from "./format";
import "./styles.css";

function sameJsonValue(a: unknown, b: unknown): boolean {
    if (Object.is(a, b)) return true;
    if (
        typeof a !== "object" ||
        typeof b !== "object" ||
        a === null ||
        b === null
    ) {
        return false;
    }
    if (Array.isArray(a) || Array.isArray(b)) {
        if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length)
            return false;
        for (let i = 0; i < a.length; i += 1) {
            if (!sameJsonValue(a[i], b[i])) return false;
        }
        return true;
    }
    const keysA = Object.keys(a);
    const keysB = Object.keys(b);
    if (keysA.length !== keysB.length) return false;
    for (const key of keysA) {
        if (
            !Object.prototype.hasOwnProperty.call(b, key) ||
            !sameJsonValue(
                (a as Record<string, unknown>)[key],
                (b as Record<string, unknown>)[key],
            )
        ) {
            return false;
        }
    }
    return true;
}

function Agent() {
    const snapshot = useAppSnapshot<AgentState>();
    const showToast = useToast();
    const iosPlatform = snapshot?.capabilities?.platform === "ios";
    const [filesRefreshKey, setFilesRefreshKey] = useState(0);
    const lastRollbackSeqRef = useRef(0);
    const [connectionOpen, setConnectionOpen] = useState(false);
    const [settingsOpen, setSettingsOpen] = useState(false);
    const [settingsInitialTab, setSettingsInitialTab] = useState<
        SettingsTab | undefined
    >(undefined);
    const [appMode, setAppMode] = useState<"chat" | "workbench">("chat");
    const lastPlannerOpenSeqRef = useRef(0);
    const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
    const [drawerOpen, setDrawerOpen] = useState(false);
    const [filesDrawerOpen, setFilesDrawerOpen] = useState(false);
    const [filesProjectId, setFilesProjectId] = useState<string | null>(null);
    const [previewTaskFile, setPreviewTaskFile] =
        useState<ProjectFileEntry | null>(null);
    const [bridgeError, setBridgeError] = useState("");
    const [pendingPrompt, setPendingPrompt] = useState<{
        item: StarterPrompt;
        targetSessionId: string;
    } | null>(null);
    const wide = useMediaQuery("(min-width: 720px)");
    const wideFilesExpanded = useMediaQuery("(min-width: 1080px)");
    const wideFilesCollapsed = useMediaQuery("(min-width: 900px)");
    const shortViewport = useMediaQuery("(max-height: 240px)");
    const wideFilesPanel =
        wide && (sidebarCollapsed ? wideFilesCollapsed : wideFilesExpanded);
    useEffect(() => {
        if (wide) setDrawerOpen(false);
    }, [wide]);
    const composerHandle = useRef<ComposerHandle>(null);
    const hadSessionRef = useRef(false);
    const savedChatScrollRef = useRef(0);
    const wasAtBottomRef = useRef(true);
    const wasChatHiddenRef = useRef(false);
    const prevSelectedIdRef = useRef<string | undefined>(undefined);
    const positionedSessionIdRef = useRef<string | null>(null);
    const send = useCallback<Send>(async (name, payload = {}) => {
        try {
            await app.command(name, payload);
        } catch (error) {
            setBridgeError(
                error instanceof Error ? error.message : String(error),
            );
        }
    }, []);
    const state = snapshot?.state;
    const sessions = Object.values(state?.sessions ?? {});
    const session = state?.sessions?.[state.selectedId];
    // Bridge snapshots deserialize fresh JSON objects on every streaming delta.
    // Reuse unchanged completed message references per active session (with zero-allocation
    // structural comparison) so React.memo(MessageRow) skips historical re-executions during streaming.
    const stableMessagesRef = useRef<{
        sessionId: string;
        byId: Map<string, ChatMessage>;
    }>({ sessionId: "", byId: new Map() });
    const rawMessages = session?.session.messages;
    const selectedSessionId = state?.selectedId ?? "";
    const messages = useMemo(() => {
        if (!rawMessages?.length) {
            stableMessagesRef.current = {
                sessionId: selectedSessionId,
                byId: new Map(),
            };
            return [];
        }
        const prev =
            stableMessagesRef.current.sessionId === selectedSessionId
                ? stableMessagesRef.current.byId
                : new Map<string, ChatMessage>();
        const nextById = new Map<string, ChatMessage>();
        const stabilized = rawMessages.map((item) => {
            if (item.status === 1) return item;
            const cached = prev.get(item.id);
            const resolved =
                cached && sameJsonValue(cached, item) ? cached : item;
            nextById.set(item.id, resolved);
            return resolved;
        });
        stableMessagesRef.current = {
            sessionId: selectedSessionId,
            byId: nextById,
        };
        return stabilized;
    }, [rawMessages, selectedSessionId]);
    const scroll = useRef<HTMLDivElement>(null);
    const anchor = useRef<{
        element: HTMLElement;
        offset: number;
        start: number;
    } | null>(null);
    const previousTop = useRef(0);
    const historyRequestedForStart = useRef<number | null>(null);
    const wasLoadingHistory = useRef(false);
    const start = session?.session.message_start ?? 0;
    const loading = Object.values(state?.connection.pending ?? {}).some(
        (request) =>
            request.name === "AgentSessionHistoryReq" &&
            request.target === state?.selectedId,
    );
    const loadHistory = () => {
        if (
            !session ||
            loading ||
            historyRequestedForStart.current === start ||
            state?.connection.status !== "online"
        )
            return;
        historyRequestedForStart.current = start;
        const element = scroll.current?.querySelector<HTMLElement>(
            "[data-history-message]",
        );
        if (element && scroll.current)
            anchor.current = {
                element,
                offset:
                    element.getBoundingClientRect().top +
                    scroll.current.scrollTop,
                start,
            };
        void send("history.load", { target: session.session.id });
    };
    useLayoutEffect(() => {
        const selectedChanged = prevSelectedIdRef.current !== state?.selectedId;
        prevSelectedIdRef.current = state?.selectedId;
        if (selectedChanged) {
            savedChatScrollRef.current = 0;
            wasAtBottomRef.current = true;
        }
        const saved = anchor.current;
        if (
            saved &&
            saved.start > start &&
            saved.element.isConnected &&
            scroll.current
        ) {
            scroll.current.scrollTop +=
                saved.element.getBoundingClientRect().top +
                scroll.current.scrollTop -
                saved.offset;
        }
        anchor.current = null;
        historyRequestedForStart.current = null;
        previousTop.current = scroll.current?.scrollTop ?? 0;
    }, [state?.selectedId, start]);
    useLayoutEffect(() => {
        if (wasLoadingHistory.current && !loading) {
            historyRequestedForStart.current = null;
        }
        wasLoadingHistory.current = loading;
    }, [loading]);
    const activeFilesProjectId =
        filesProjectId ??
        (state?.version === 1 ? activeProjectId(state, session) : "") ??
        null;
    const activeFilesProject = activeFilesProjectId
        ? state?.projects?.find(
              (item) => item.id === activeFilesProjectId && !item.removed,
          )
        : undefined;
    const filesOpen = filesDrawerOpen && Boolean(activeFilesProject);
    const showWorkbench =
        appMode === "workbench" &&
        !settingsOpen &&
        !(filesOpen && !wideFilesPanel);
    const hideChat =
        settingsOpen ||
        (filesOpen && !wideFilesPanel) ||
        appMode === "workbench";
    const captureChatScroll = useCallback(() => {
        if (hideChat || !scroll.current) return;
        const el = scroll.current;
        savedChatScrollRef.current = el.scrollTop;
        wasAtBottomRef.current =
            el.scrollHeight - el.clientHeight - el.scrollTop <= 16;
    }, [hideChat]);
    useLayoutEffect(() => {
        const wasHidden = wasChatHiddenRef.current;
        wasChatHiddenRef.current = hideChat;
        if (wasHidden && !hideChat && scroll.current) {
            const el = scroll.current;
            const target = wasAtBottomRef.current
                ? Math.max(0, el.scrollHeight - el.clientHeight)
                : savedChatScrollRef.current;
            el.scrollTop = target;
            previousTop.current = target;
        }
    }, [hideChat]);
    useLayoutEffect(() => {
        if (!selectedSessionId || messages.length === 0) {
            positionedSessionIdRef.current = null;
            return;
        }
        if (hideChat || positionedSessionIdRef.current === selectedSessionId) {
            return;
        }
        const el = scroll.current;
        if (!el) return;
        positionedSessionIdRef.current = selectedSessionId;
        const target = Math.max(0, el.scrollHeight - el.clientHeight);
        el.scrollTop = target;
        previousTop.current = target;
        savedChatScrollRef.current = target;
        wasAtBottomRef.current = true;
    }, [selectedSessionId, messages.length, hideChat]);
    const hasSession = state?.version === 1 && Boolean(session);
    useLayoutEffect(() => {
        if (!hadSessionRef.current && hasSession && !hideChat) {
            composerHandle.current?.focus();
        }
        hadSessionRef.current = hasSession;
    }, [hasSession, hideChat]);
    const connection = state
        ? connectionStatusMeta(state.connection.status, state.syncing)
        : null;
    const selectedIdForRetry = state?.selectedId ?? "";
    const lastRunIdForRetry = latestAssistant(session)?.run_id ?? "";
    const retryLast = useCallback(() => {
        if (!lastRunIdForRetry) return;
        void send("chat.retry", {
            target: selectedIdForRetry,
            runId: lastRunIdForRetry,
        });
    }, [lastRunIdForRetry, selectedIdForRetry, send]);
    const continueLast = useCallback(() => {
        const currentLast = latestAssistant(session);
        if (!selectedIdForRetry || !currentLast) return;
        void send("chat.send", {
            target: selectedIdForRetry,
            text: buildContinueExecutionPrompt(currentLast),
            preserve_draft: true,
        });
    }, [selectedIdForRetry, send, session]);
    const editResendMessage = useCallback(
        (message: ChatMessage, text: string) => {
            if (!selectedIdForRetry) return;
            void send("message.edit_resend", {
                session_id: selectedIdForRetry,
                message_id: message.id,
                text,
            });
        },
        [selectedIdForRetry, send],
    );
    const regenerateMessage = useCallback(
        (message: ChatMessage) => {
            if (!selectedIdForRetry) return;
            void send("message.regenerate", {
                session_id: selectedIdForRetry,
                message_id: message.id,
            });
        },
        [selectedIdForRetry, send],
    );
    const forkFromMessage = useCallback(
        (message: ChatMessage) => {
            if (!selectedIdForRetry) return;
            void send("session.fork", {
                session_id: selectedIdForRetry,
                anchor_message_id: message.id,
                mode: "after",
            });
        },
        [selectedIdForRetry, send],
    );
    const [rollbackTarget, setRollbackTarget] = useState<RollbackTarget | null>(
        null,
    );
    const lastFilesRefreshSeqRef = useRef(0);
    useEffect(() => {
        setRollbackTarget(null);
    }, [selectedIdForRetry]);
    const openRollbackDialog = useCallback(
        (message: ChatMessage) => {
            if (!selectedIdForRetry || !message.checkpoint_id) return;
            setRollbackTarget({
                sessionId: selectedIdForRetry,
                messageId: message.id,
                checkpointId: message.checkpoint_id,
            });
        },
        [selectedIdForRetry],
    );
    const confirmRollbackToCheckpoint = useCallback(
        async (checkpointId: string, expectedTreeId: string) => {
            if (!selectedIdForRetry || !checkpointId || !expectedTreeId) return;
            await app.command("workspace.rollback", {
                session_id: selectedIdForRetry,
                checkpoint_id: checkpointId,
                expected_tree_id: expectedTreeId,
            });
        },
        [selectedIdForRetry],
    );
    const closeRollbackDialog = useCallback(() => {
        setRollbackTarget(null);
        focusAfterModalClose(() =>
            document.querySelector<HTMLElement>(
                "#agent-message [contenteditable]",
            ),
        );
    }, []);
    const previewTaskOutput = useCallback((task: AgentTask) => {
        const entry = taskOutputFileEntry(task);
        if (entry) setPreviewTaskFile(entry);
    }, []);
    const activeRunIdForCancel = session?.session.run_id ?? "";
    const cancelTask = useCallback(
        (task: AgentTask) => {
            if (!selectedIdForRetry || !activeRunIdForCancel) return;
            void send("task.cancel", {
                session_id: selectedIdForRetry,
                run_id: activeRunIdForCancel,
                task_id: task.id,
            });
        },
        [activeRunIdForCancel, selectedIdForRetry, send],
    );
    const activeCancellingTasks = useMemo(
        () =>
            state?.version === 1 && selectedIdForRetry
                ? cancellingTaskIds(state, selectedIdForRetry)
                : new Set<string>(),
        [selectedIdForRetry, state],
    );
    const filesRefreshSeq = state?.filesRefreshSeq ?? 0;
    useEffect(() => {
        if (filesRefreshSeq <= lastFilesRefreshSeqRef.current) return;
        lastFilesRefreshSeqRef.current = filesRefreshSeq;
        setFilesRefreshKey((n) => n + 1);
    }, [filesRefreshSeq]);
    const lastRollback = state?.lastRollback;
    useEffect(() => {
        if (!lastRollback || lastRollback.seq <= lastRollbackSeqRef.current)
            return;
        lastRollbackSeqRef.current = lastRollback.seq;
        showToast({
            uniqueID: "agent-workspace-rollback",
            body: `已回滚项目代码（还原 ${lastRollback.restoredCount} 个、清理 ${lastRollback.deletedCount} 个；已自动备份）`,
            type: "info",
            autoHideDuration: 4000,
        });
    }, [lastRollback, showToast]);
    const toggleSidebar = () => {
        if (wide) setSidebarCollapsed((collapsed) => !collapsed);
        else setDrawerOpen((open) => !open);
    };
    const lastPlannerOpen = state?.workflow?.lastPlannerOpen;
    useEffect(() => {
        if (!lastPlannerOpen) return;
        if (lastPlannerOpen.seq <= lastPlannerOpenSeqRef.current) return;
        lastPlannerOpenSeqRef.current = lastPlannerOpen.seq;
        setSettingsOpen(false);
        setAppMode("chat");
    }, [lastPlannerOpen]);
    const handleAppModeChange = useCallback(
        (mode: "chat" | "workbench") => {
            setSettingsOpen(false);
            setAppMode(mode);
            if (mode === "workbench") {
                if (state?.connection.status === "online") {
                    void send("workflow.projects.load");
                }
            }
        },
        [send, state?.connection.status],
    );
    const openWorkbenchSession = useCallback(
        (sessionId: string) => {
            setSettingsOpen(false);
            setAppMode("chat");
            void send("session.select", { id: sessionId });
        },
        [send],
    );
    const createSession = () => {
        setDrawerOpen(false);
        setSettingsOpen(false);
        setAppMode("chat");
        if (!wideFilesPanel) {
            setFilesDrawerOpen(false);
            setFilesProjectId(null);
        }
        void send("session.new");
    };
    const createSessionInProject = (project: string) => {
        setDrawerOpen(false);
        setSettingsOpen(false);
        setAppMode("chat");
        if (!wideFilesPanel) {
            setFilesDrawerOpen(false);
            setFilesProjectId(null);
        }
        void send("session.new", { id: project });
        focusAfterModalClose(() =>
            document.querySelector<HTMLElement>(
                "#agent-message [contenteditable]",
            ),
        );
    };
    const selectSession = (sessionId: string) => {
        setSettingsOpen(false);
        setAppMode("chat");
        if (!wideFilesPanel) {
            setFilesDrawerOpen(false);
            setFilesProjectId(null);
        }
        void send("session.select", { id: sessionId });
    };
    const openSettings = useCallback(() => {
        captureChatScroll();
        setSettingsInitialTab(undefined);
        setSettingsOpen(true);
    }, [captureChatScroll]);
    const openCliAuthSettings = useCallback(() => {
        captureChatScroll();
        setSettingsInitialTab("cli_auth");
        setSettingsOpen(true);
    }, [captureChatScroll]);
    const closeSettings = useCallback(() => {
        setSettingsOpen(false);
        setSettingsInitialTab(undefined);
        requestAnimationFrame(() => composerHandle.current?.focus());
    }, []);
    const closeProjectFiles = useCallback(() => {
        setFilesDrawerOpen(false);
        setFilesProjectId(null);
        if (!wideFilesPanel) {
            requestAnimationFrame(() => composerHandle.current?.focus());
        }
    }, [wideFilesPanel]);
    const openProjectFiles = useCallback(
        (projectId: string) => {
            setSettingsOpen(false);
            captureChatScroll();
            setFilesProjectId(projectId);
            setFilesDrawerOpen(true);
        },
        [captureChatScroll],
    );
    const toggleProjectFiles = useCallback(
        (projectId: string) => {
            setSettingsOpen(false);
            if (filesDrawerOpen && activeFilesProjectId === projectId) {
                setFilesDrawerOpen(false);
                setFilesProjectId(null);
                return;
            }
            captureChatScroll();
            setFilesProjectId(projectId);
            setFilesDrawerOpen(true);
        },
        [activeFilesProjectId, captureChatScroll, filesDrawerOpen],
    );
    const reconnect = useCallback(() => {
        void send("connection.reconnect");
    }, [send]);
    useEffect(() => {
        setPendingPrompt(null);
    }, [state?.selectedId, hasSession]);
    const handlePickPrompt = useCallback(
        (item: StarterPrompt) => {
            const currentDraft =
                composerHandle.current?.getDraft() ??
                state?.drafts?.[state?.selectedId ?? ""] ??
                "";
            if (isPresetStarterDraft(currentDraft)) {
                composerHandle.current?.applyDraft(item.prompt);
                return;
            }
            setPendingPrompt({
                item,
                targetSessionId: state?.selectedId ?? "",
            });
        },
        [state?.drafts, state?.selectedId],
    );
    const keepOriginalDraft = useCallback(() => {
        setPendingPrompt(null);
        requestAnimationFrame(() => composerHandle.current?.focus());
    }, []);
    const appendPendingPrompt = useCallback(() => {
        if (!pendingPrompt) return;
        if ((state?.selectedId ?? "") === pendingPrompt.targetSessionId) {
            const currentDraft =
                composerHandle.current?.getDraft() ??
                state?.drafts?.[state?.selectedId ?? ""] ??
                "";
            composerHandle.current?.applyDraft(
                appendStarterPromptToDraft(
                    currentDraft,
                    pendingPrompt.item.prompt,
                ),
            );
        }
        setPendingPrompt(null);
    }, [pendingPrompt, state?.drafts, state?.selectedId]);
    const replacePendingPrompt = useCallback(() => {
        if (!pendingPrompt) return;
        if ((state?.selectedId ?? "") === pendingPrompt.targetSessionId) {
            composerHandle.current?.applyDraft(pendingPrompt.item.prompt);
        }
        setPendingPrompt(null);
    }, [pendingPrompt, state?.selectedId]);
    useLayoutEffect(() => {
        if (
            filesDrawerOpen &&
            state?.version === 1 &&
            (!activeFilesProjectId || !activeFilesProject)
        ) {
            setFilesDrawerOpen(false);
            setFilesProjectId(null);
        }
    }, [
        activeFilesProject,
        activeFilesProjectId,
        filesDrawerOpen,
        state?.version,
    ]);
    usePaneToolbar(
        state?.version === 1
            ? [
                  {
                      id: "sidebar",
                      label: "会话列表",
                      icon: "sidebar",
                      placement: "start",
                      selected: wide ? !sidebarCollapsed : drawerOpen,
                  },
                  {
                      id: "new",
                      label: "新建会话",
                      icon: "newChat",
                      placement: "end",
                  },
              ]
            : [],
        (id) => {
            if (id === "new") createSession();
            else if (id === "sidebar") toggleSidebar();
        },
    );
    if (state?.version !== 1)
        return (
            <VStack
                as="main"
                aria-label="Agent"
                height={iosPlatform ? "100%" : "100dvh"}
                width="100%"
            >
                <Center axis="both" height="100%" padding={6}>
                    {snapshot?.error ? (
                        <EmptyState
                            data-selectable="true"
                            style={{ width: "100%", overflowWrap: "anywhere" }}
                            icon={
                                <Icon
                                    icon={ExclamationTriangleIcon}
                                    size="lg"
                                />
                            }
                            title="应用运行时已停止"
                            description={snapshot.error}
                            actions={
                                <Button
                                    label="重新载入界面"
                                    variant="primary"
                                    onClick={() => location.reload()}
                                />
                            }
                        />
                    ) : (
                        <Spinner label="正在载入对话…" />
                    )}
                </Center>
            </VStack>
        );
    const last = latestAssistant(session);
    const previousUser =
        messages.length >= 2 &&
        messages[messages.length - 1]?.id === last?.id &&
        messages[messages.length - 2]?.role === 1
            ? messages[messages.length - 2]
            : undefined;
    const error = bridgeError || state.error;
    const online = state.connection.status === "online";
    const restoringProject = creatingProject(state);
    const currentQuestion = pendingQuestion(session);
    const activeWaitingSummary =
        online && !loading ? waitingSummary(session) : "";
    const answeringQuestion = isAnsweringQuestion(state, state.selectedId);
    const cancellingRun = isCancellingRun(state, state.selectedId);
    const currentKernelType = activeKernelType(state, session);
    const currentKernelCapabilities = activeKernelCapabilities(state, session);
    const currentProjectId = activeProjectId(state, session);
    const currentProject = currentProjectId
        ? state.projects?.find(
              (item) => item.id === currentProjectId && !item.removed,
          )
        : undefined;
    const currentProjectName =
        currentProject?.display_name ||
        session?.cloud_project ||
        (currentProjectId ? "云端项目" : "");
    const showProjectTopBar = Boolean(
        session &&
        currentProjectId &&
        !shortViewport &&
        !session.needs_workspace,
    );
    const inWorkbenchSession = isWorkbenchSession(session);
    const inAutomatedWorkflowSession = isWorkflowAutomatedSession(session);
    const canRetryLast =
        !!last &&
        !inAutomatedWorkflowSession &&
        canRetryUserMessage(previousUser) &&
        last.status === 4 &&
        !!last.error?.retryable &&
        !session?.session.run_id &&
        !session?.read_only &&
        !session?.needs_workspace &&
        !state.syncing &&
        online &&
        !isSending(state, state.selectedId);
    const canContinueLast =
        !!last &&
        !inAutomatedWorkflowSession &&
        last.role === 2 &&
        (last.status === 3 || (last.status === 4 && !last.error?.retryable)) &&
        !session?.session.run_id &&
        !session?.read_only &&
        !session?.needs_workspace &&
        !state.syncing &&
        online &&
        !isSending(state, state.selectedId);
    const isStorageFailedReadOnly =
        session?.recovery_notice === "数据库写入未确认，请重新同步";
    const readOnlyForkAnchor =
        session?.read_only &&
        !inWorkbenchSession &&
        !isStorageFailedReadOnly &&
        !session.needs_workspace &&
        !session.session.run_id
            ? findLastValidForkAnchor(
                  messages,
                  session.session.message_start ?? 0,
              )
            : null;
    const canOperateMessages =
        !!session &&
        !inAutomatedWorkflowSession &&
        !session.session.run_id &&
        !session.read_only &&
        !session.needs_workspace &&
        !state.syncing &&
        online &&
        !isSending(state, state.selectedId) &&
        !isForkingSession(state, state.selectedId) &&
        !isRewindingSession(state, state.selectedId) &&
        !isRollingBackWorkspace(state, state.selectedId);
    const projectHasRunningSession = Boolean(
        session &&
        sessions.some((item) => {
            if (!item.session.run_id) return false;
            if (session.project_id)
                return item.project_id === session.project_id;
            return (
                !item.project_id &&
                !isWorkbenchSession(item) &&
                Boolean(session.cloud_project) &&
                item.cloud_project === session.cloud_project
            );
        }),
    );
    const sessionWorkflowProjectId = session?.session.workflow_project_id || "";
    const sessionWorkflowPendingProposals = sessionWorkflowProjectId
        ? workflowProjectPendingProposals(state, sessionWorkflowProjectId)
              .length
        : 0;
    const maxMessageBytes = resolveMaxMessageBytes(state);
    const forkedFrom = session?.session.forked_from?.session_id
        ? session.session.forked_from
        : null;
    const forkParentExists = Boolean(
        forkedFrom && state.sessions[forkedFrom.session_id],
    );
    const showForkBanner = Boolean(forkedFrom && !shortViewport);
    const reduceMotion = snapshot?.preferences.reduceMotion ?? false;
    const showOfflineBanner =
        !!session && !online && !error && !state.notice && !!connection;
    const canReconnectBanner = [
        "offline",
        "error",
        "retrying",
        "unavailable",
    ].includes(state.connection.status);
    const hasHeaderContent =
        inWorkbenchSession ||
        showProjectTopBar ||
        showForkBanner ||
        showOfflineBanner ||
        Boolean(session?.recovery_notice) ||
        Boolean(error || state.notice);
    const composerElement = (
        <Composer
            state={state}
            projectId={currentProjectId}
            send={send}
            wide={wide}
            shortViewport={shortViewport}
            onOpenProjectFiles={toggleProjectFiles}
            onOpenCliAuth={openCliAuthSettings}
            handleRef={composerHandle}
        />
    );
    return (
        <Fragment>
            <AppShell
                variant="elevated"
                height="fill"
                style={iosPlatform ? { height: "100%" } : undefined}
                mobileNav={{ breakpoint: "none" }}
                sideNav={
                    wide ? (
                        <SessionSideNav
                            state={state}
                            sessions={sessions}
                            appMode={appMode}
                            onAppModeChange={handleAppModeChange}
                            isCollapsed={sidebarCollapsed}
                            onCollapsedChange={setSidebarCollapsed}
                            onSelectSession={selectSession}
                            onCreateSessionInProject={createSessionInProject}
                            onOpenProjectFiles={openProjectFiles}
                            onOpenConnection={() => setConnectionOpen(true)}
                            onReconnect={reconnect}
                            onOpenSettings={openSettings}
                        />
                    ) : undefined
                }
            >
                <HStack
                    gap={0}
                    width="100%"
                    height="100%"
                    style={{ minHeight: 0, minWidth: 0 }}
                >
                    <VStack
                        gap={0}
                        height="100%"
                        style={{
                            flex: 1,
                            minWidth: 0,
                            minHeight: 0,
                            display: hideChat ? "none" : "flex",
                        }}
                    >
                        <Layout
                            height="fill"
                            padding={0}
                            header={
                                hasHeaderContent ? (
                                    <LayoutHeader padding={0}>
                                        {inWorkbenchSession && (
                                            <HStack
                                                data-agent-workbench-drill-bar="true"
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                                width="100%"
                                                paddingInline={wide ? 5 : 3}
                                                paddingBlock={1.5}
                                            >
                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                    wrap="wrap"
                                                >
                                                    <Badge
                                                        variant="info"
                                                        label="工作台"
                                                    />
                                                    <Text weight="semibold">
                                                        {
                                                            workflowRoleMeta(
                                                                session?.session
                                                                    .workflow_role ||
                                                                    "planner",
                                                            ).label
                                                        }
                                                    </Text>
                                                    {inAutomatedWorkflowSession && (
                                                        <Badge
                                                            variant="neutral"
                                                            label="自动步骤 · 只读查看"
                                                        />
                                                    )}
                                                </HStack>
                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                >
                                                    {sessionWorkflowPendingProposals >
                                                        0 && (
                                                        <Button
                                                            label={`待审批提案 (${sessionWorkflowPendingProposals})`}
                                                            size="sm"
                                                            variant="primary"
                                                            onClick={() => {
                                                                if (
                                                                    sessionWorkflowProjectId
                                                                ) {
                                                                    void send(
                                                                        "workflow.project.select",
                                                                        {
                                                                            project_id:
                                                                                sessionWorkflowProjectId,
                                                                        },
                                                                    );
                                                                }
                                                                handleAppModeChange(
                                                                    "workbench",
                                                                );
                                                            }}
                                                        />
                                                    )}
                                                    <Button
                                                        data-agent-return-workbench="true"
                                                        label="返回工作台"
                                                        size="sm"
                                                        variant="secondary"
                                                        onClick={() => {
                                                            if (
                                                                sessionWorkflowProjectId
                                                            ) {
                                                                void send(
                                                                    "workflow.project.select",
                                                                    {
                                                                        project_id:
                                                                            sessionWorkflowProjectId,
                                                                    },
                                                                );
                                                            }
                                                            handleAppModeChange(
                                                                "workbench",
                                                            );
                                                        }}
                                                    />
                                                </HStack>
                                            </HStack>
                                        )}
                                        {showProjectTopBar &&
                                            currentProjectId && (
                                                <HStack
                                                    data-agent-project-bar="true"
                                                    hAlign="between"
                                                    vAlign="center"
                                                    gap={2}
                                                    width="100%"
                                                    paddingInline={wide ? 5 : 3}
                                                    paddingBlock={1.5}
                                                >
                                                    <HStack
                                                        gap={2}
                                                        vAlign="center"
                                                        style={{
                                                            flex: "1 1 0",
                                                            minWidth: 0,
                                                            overflow: "hidden",
                                                        }}
                                                    >
                                                        <HStack
                                                            gap={1.5}
                                                            vAlign="center"
                                                            style={{
                                                                flex: "0 1 auto",
                                                                minWidth: 0,
                                                                overflow:
                                                                    "hidden",
                                                            }}
                                                        >
                                                            <Icon
                                                                icon={
                                                                    FolderIcon
                                                                }
                                                                size="sm"
                                                                color="secondary"
                                                                style={{
                                                                    flexShrink: 0,
                                                                }}
                                                            />
                                                            <Text
                                                                size="sm"
                                                                weight="medium"
                                                                color="secondary"
                                                                maxLines={1}
                                                                style={{
                                                                    minWidth: 0,
                                                                }}
                                                            >
                                                                {
                                                                    currentProjectName
                                                                }
                                                            </Text>
                                                        </HStack>
                                                        {currentKernelType !==
                                                            "native" && (
                                                            <Badge
                                                                variant="info"
                                                                label={kernelShortLabel(
                                                                    currentKernelType,
                                                                )}
                                                            />
                                                        )}
                                                        {online &&
                                                            (currentQuestion ||
                                                                session?.session
                                                                    .run_id) && (
                                                                <HStack
                                                                    gap={1}
                                                                    vAlign="center"
                                                                    style={{
                                                                        flexShrink: 0,
                                                                    }}
                                                                    data-agent-session-live-status="true"
                                                                >
                                                                    <StatusDot
                                                                        variant="accent"
                                                                        isPulsing
                                                                        label={
                                                                            currentQuestion
                                                                                ? "等待确认"
                                                                                : activeWaitingSummary
                                                                                  ? "等待任务"
                                                                                  : "执行中"
                                                                        }
                                                                    />
                                                                    <Text
                                                                        type="supporting"
                                                                        color="secondary"
                                                                        style={{
                                                                            whiteSpace:
                                                                                "nowrap",
                                                                        }}
                                                                    >
                                                                        {currentQuestion
                                                                            ? "等待确认"
                                                                            : activeWaitingSummary
                                                                              ? "等待任务"
                                                                              : "执行中"}
                                                                    </Text>
                                                                </HStack>
                                                            )}
                                                    </HStack>
                                                    <Button
                                                        data-agent-project-files-full="true"
                                                        label="项目文件"
                                                        size="sm"
                                                        variant={
                                                            filesOpen &&
                                                            activeFilesProjectId ===
                                                                currentProjectId
                                                                ? "secondary"
                                                                : "ghost"
                                                        }
                                                        icon={
                                                            <Icon
                                                                icon={
                                                                    filesOpen &&
                                                                    activeFilesProjectId ===
                                                                        currentProjectId
                                                                        ? FolderOpenIcon
                                                                        : DocumentDuplicateIcon
                                                                }
                                                                size="sm"
                                                            />
                                                        }
                                                        isDisabled={!online}
                                                        style={{
                                                            flexShrink: 0,
                                                            whiteSpace:
                                                                "nowrap",
                                                        }}
                                                        onClick={() =>
                                                            toggleProjectFiles(
                                                                currentProjectId,
                                                            )
                                                        }
                                                    />
                                                    <IconButton
                                                        data-agent-project-files-compact="true"
                                                        label="项目文件"
                                                        tooltip="项目文件"
                                                        size="sm"
                                                        variant={
                                                            filesOpen &&
                                                            activeFilesProjectId ===
                                                                currentProjectId
                                                                ? "secondary"
                                                                : "ghost"
                                                        }
                                                        icon={
                                                            <Icon
                                                                icon={
                                                                    filesOpen &&
                                                                    activeFilesProjectId ===
                                                                        currentProjectId
                                                                        ? FolderOpenIcon
                                                                        : DocumentDuplicateIcon
                                                                }
                                                                size="sm"
                                                            />
                                                        }
                                                        isDisabled={!online}
                                                        style={{
                                                            flexShrink: 0,
                                                        }}
                                                        onClick={() =>
                                                            toggleProjectFiles(
                                                                currentProjectId,
                                                            )
                                                        }
                                                    />
                                                </HStack>
                                            )}
                                        {showForkBanner && forkedFrom && (
                                            <HStack
                                                data-agent-fork-banner="true"
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                width="100%"
                                                paddingInline={wide ? 5 : 3}
                                                paddingBlock={1}
                                            >
                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                    style={{
                                                        minWidth: 0,
                                                        flex: 1,
                                                    }}
                                                >
                                                    <Badge
                                                        variant="neutral"
                                                        label="分支"
                                                    />
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        maxLines={1}
                                                        style={{ minWidth: 0 }}
                                                    >
                                                        {`源自「${forkedFrom.title || "原会话"}」`}
                                                    </Text>
                                                    <InfoPopover label="分支会话说明">
                                                        独立分支对话，与原会话共享同一云端项目文件。
                                                    </InfoPopover>
                                                </HStack>
                                                {forkParentExists && (
                                                    <Button
                                                        label="查看原会话"
                                                        size="sm"
                                                        variant="ghost"
                                                        style={{
                                                            flexShrink: 0,
                                                        }}
                                                        onClick={() =>
                                                            selectSession(
                                                                forkedFrom.session_id,
                                                            )
                                                        }
                                                    />
                                                )}
                                            </HStack>
                                        )}
                                        {showOfflineBanner && (
                                            <Banner
                                                status={
                                                    state.connection.status ===
                                                    "error"
                                                        ? "error"
                                                        : "warning"
                                                }
                                                title={connection.label}
                                                description={
                                                    connection.description
                                                }
                                                endContent={
                                                    canReconnectBanner ? (
                                                        <Button
                                                            label="重新连接"
                                                            variant="secondary"
                                                            size="sm"
                                                            onClick={() =>
                                                                void send(
                                                                    "connection.reconnect",
                                                                )
                                                            }
                                                        />
                                                    ) : undefined
                                                }
                                            />
                                        )}
                                        {session?.recovery_notice && (
                                            <Banner
                                                status="warning"
                                                title={session.recovery_notice}
                                                description={
                                                    session.read_only
                                                        ? readOnlyForkAnchor
                                                            ? "可阅读已恢复的消息，可从最后完整处分叉继续，或另开会话。"
                                                            : "可阅读已恢复的消息，请另开会话继续。"
                                                        : undefined
                                                }
                                                endContent={
                                                    session.read_only ||
                                                    session.needs_workspace ? (
                                                        <HStack
                                                            gap={1.5}
                                                            wrap="wrap"
                                                        >
                                                            {session.read_only &&
                                                                readOnlyForkAnchor && (
                                                                    <Button
                                                                        data-agent-readonly-fork="true"
                                                                        label="从最后完整处分叉继续"
                                                                        variant="primary"
                                                                        size="sm"
                                                                        isLoading={isForkingSession(
                                                                            state,
                                                                            state.selectedId,
                                                                        )}
                                                                        isDisabled={
                                                                            !online ||
                                                                            state.syncing ||
                                                                            Boolean(
                                                                                session
                                                                                    .session
                                                                                    .run_id,
                                                                            ) ||
                                                                            isForkingSession(
                                                                                state,
                                                                                state.selectedId,
                                                                            )
                                                                        }
                                                                        onClick={() =>
                                                                            forkFromMessage(
                                                                                readOnlyForkAnchor,
                                                                            )
                                                                        }
                                                                    />
                                                                )}
                                                            {session.needs_workspace &&
                                                                !session.read_only &&
                                                                session.cloud_project && (
                                                                    <Button
                                                                        label="重建项目目录"
                                                                        variant="primary"
                                                                        size="sm"
                                                                        isLoading={
                                                                            restoringProject
                                                                        }
                                                                        isDisabled={
                                                                            !online ||
                                                                            state.syncing
                                                                        }
                                                                        onClick={() =>
                                                                            void send(
                                                                                "project.restore",
                                                                            )
                                                                        }
                                                                    />
                                                                )}
                                                            <Button
                                                                label="新建会话"
                                                                variant="secondary"
                                                                size="sm"
                                                                onClick={
                                                                    createSession
                                                                }
                                                            />
                                                        </HStack>
                                                    ) : undefined
                                                }
                                            />
                                        )}
                                        {(error || state.notice) && (
                                            <Banner
                                                status={
                                                    error ? "error" : "warning"
                                                }
                                                title={
                                                    error
                                                        ? "需要处理"
                                                        : "发送结果未确认"
                                                }
                                                description={
                                                    error || state.notice
                                                }
                                                data-selectable="true"
                                                isDismissable
                                                dismissLabel="关闭提示"
                                                onDismiss={() => {
                                                    setBridgeError("");
                                                    void send("error.dismiss");
                                                }}
                                                endContent={
                                                    [
                                                        "retrying",
                                                        "error",
                                                    ].includes(
                                                        state.connection.status,
                                                    ) && (
                                                        <Button
                                                            label="重新连接"
                                                            variant="secondary"
                                                            onClick={() =>
                                                                void send(
                                                                    "connection.reconnect",
                                                                )
                                                            }
                                                        />
                                                    )
                                                }
                                            />
                                        )}
                                    </LayoutHeader>
                                ) : undefined
                            }
                        >
                            {!session ? (
                                <WelcomeView
                                    state={state}
                                    wide={wide}
                                    composer={composerElement}
                                    onPickPrompt={handlePickPrompt}
                                    onReconnect={reconnect}
                                />
                            ) : (
                                <ChatLayout
                                    key={state.selectedId}
                                    ref={scroll}
                                    onWheel={(event) => {
                                        if (hideChat) return;
                                        const el = event.currentTarget;
                                        const top = el.scrollTop;
                                        previousTop.current = top;
                                        savedChatScrollRef.current = top;
                                        wasAtBottomRef.current =
                                            el.scrollHeight -
                                                el.clientHeight -
                                                top <=
                                            16;
                                        if (
                                            event.deltaY < 0 &&
                                            top <= 64 &&
                                            start > 0
                                        )
                                            loadHistory();
                                    }}
                                    onScroll={(event) => {
                                        if (hideChat) return;
                                        const el = event.currentTarget;
                                        const top = el.scrollTop;
                                        if (
                                            top < previousTop.current &&
                                            top <= 64 &&
                                            start > 0
                                        )
                                            loadHistory();
                                        previousTop.current = top;
                                        savedChatScrollRef.current = top;
                                        wasAtBottomRef.current =
                                            el.scrollHeight -
                                                el.clientHeight -
                                                top <=
                                            16;
                                    }}
                                    className="agent-chat"
                                    aria-label="消息记录"
                                    density={
                                        wide && !shortViewport
                                            ? "spacious"
                                            : "compact"
                                    }
                                    scrollButton={
                                        shortViewport ? null : undefined
                                    }
                                    composer={
                                        <VStack
                                            className="agent-question-dock"
                                            gap={2}
                                            width="100%"
                                        >
                                            {currentQuestion && (
                                                <QuestionCard
                                                    key={`${state.selectedId}:${currentQuestion.run_id}:${currentQuestion.call_id}`}
                                                    question={currentQuestion}
                                                    disabled={
                                                        !online ||
                                                        state.syncing ||
                                                        cancellingRun
                                                    }
                                                    submitting={
                                                        answeringQuestion
                                                    }
                                                    onSubmit={(answers) =>
                                                        void send(
                                                            "question.answer",
                                                            {
                                                                target: state.selectedId,
                                                                runId: currentQuestion.run_id,
                                                                callId: currentQuestion.call_id,
                                                                answers:
                                                                    answers.map(
                                                                        ({
                                                                            question_id,
                                                                            selected,
                                                                            other_text,
                                                                        }) => ({
                                                                            question_id,
                                                                            selected,
                                                                            other_text,
                                                                        }),
                                                                    ),
                                                            },
                                                        )
                                                    }
                                                />
                                            )}
                                            {(session?.session.plan?.length ??
                                                0) > 0 ? (
                                                <PlanBar
                                                    steps={
                                                        session?.session.plan
                                                    }
                                                    waitingSummary={
                                                        activeWaitingSummary
                                                    }
                                                />
                                            ) : activeWaitingSummary ? (
                                                <HStack
                                                    data-agent-waiting-bar="true"
                                                    gap={1.5}
                                                    vAlign="center"
                                                    width="100%"
                                                    paddingInline={3}
                                                    paddingBlock={1.5}
                                                    role="status"
                                                    aria-live="polite"
                                                >
                                                    <StatusDot
                                                        variant="accent"
                                                        isPulsing
                                                        label="等待任务"
                                                    />
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        maxLines={1}
                                                        style={{
                                                            minWidth: 0,
                                                        }}
                                                    >
                                                        {activeWaitingSummary}
                                                    </Text>
                                                </HStack>
                                            ) : null}
                                            {inAutomatedWorkflowSession ? (
                                                <Banner
                                                    status="info"
                                                    title="工作台自动编排步骤会话（只读）"
                                                    description="该会话由工作台 24 小时流水线自动驱动，不支持手动发消息、插话、分叉或普通回滚。请点击顶部「返回工作台」执行暂停、确认或恢复操作。"
                                                />
                                            ) : (
                                                composerElement
                                            )}
                                        </VStack>
                                    }
                                >
                                    {!messages.length ? (
                                        loading ? (
                                            <Center
                                                axis="both"
                                                height="100%"
                                                padding={4}
                                                style={{ flex: 1 }}
                                            >
                                                <Spinner label="正在加载历史消息…" />
                                            </Center>
                                        ) : error ? (
                                            <Center
                                                axis="both"
                                                height="100%"
                                                padding={4}
                                                style={{ flex: 1 }}
                                            >
                                                <Button
                                                    label="重新加载历史"
                                                    variant="secondary"
                                                    isDisabled={
                                                        !online || loading
                                                    }
                                                    onClick={loadHistory}
                                                />
                                            </Center>
                                        ) : null
                                    ) : (
                                        <ChatMessageList
                                            isStreaming={last?.status === 1}
                                        >
                                            {start > 0 && (
                                                <Button
                                                    label={
                                                        loading
                                                            ? "正在加载…"
                                                            : "加载更早消息"
                                                    }
                                                    variant="secondary"
                                                    isDisabled={
                                                        !online || loading
                                                    }
                                                    onClick={loadHistory}
                                                />
                                            )}
                                            {messages.map((message, index) => {
                                                const previous =
                                                    index > 0
                                                        ? messages[index - 1]
                                                        : undefined;
                                                const dateLabel =
                                                    shouldShowDateDivider(
                                                        previous,
                                                        message,
                                                    )
                                                        ? messageDateLabel(
                                                              message.created_at,
                                                          )
                                                        : null;
                                                const isRetryableLast =
                                                    canRetryLast &&
                                                    message.id === last?.id;
                                                const isContinuableLast =
                                                    canContinueLast &&
                                                    message.id === last?.id;
                                                const activeStatusNotice =
                                                    message.id === last?.id &&
                                                    message.status === 1 &&
                                                    session?.session.run_id
                                                        ? session.session
                                                              .status_notice
                                                        : undefined;
                                                const canEditThis =
                                                    canOperateMessages &&
                                                    !inWorkbenchSession &&
                                                    currentKernelCapabilities.supports_rewind &&
                                                    message.role === 1 &&
                                                    message.status === 2;
                                                const canRegenerateThis =
                                                    canOperateMessages &&
                                                    !inWorkbenchSession &&
                                                    currentKernelCapabilities.supports_rewind &&
                                                    message.role === 2 &&
                                                    message.status !== 1;
                                                const hasFollowingMessages =
                                                    index < messages.length - 1;
                                                const canForkThis =
                                                    canOperateMessages &&
                                                    !inWorkbenchSession &&
                                                    currentKernelCapabilities.supports_fork &&
                                                    message.role === 2 &&
                                                    (message.status === 2 ||
                                                        message.status === 3 ||
                                                        message.status === 4);
                                                const canRollbackThis =
                                                    canOperateMessages &&
                                                    !inWorkbenchSession &&
                                                    !projectHasRunningSession &&
                                                    message.role === 1 &&
                                                    Boolean(
                                                        message.checkpoint_id,
                                                    );
                                                return (
                                                    <Fragment key={message.id}>
                                                        {dateLabel && (
                                                            <ChatSystemMessage variant="divider">
                                                                {dateLabel}
                                                            </ChatSystemMessage>
                                                        )}
                                                        <MessageRow
                                                            message={message}
                                                            projectId={
                                                                currentProjectId
                                                            }
                                                            online={online}
                                                            reduceMotion={
                                                                reduceMotion
                                                            }
                                                            canRetry={
                                                                isRetryableLast
                                                            }
                                                            onRetry={
                                                                isRetryableLast
                                                                    ? retryLast
                                                                    : undefined
                                                            }
                                                            canContinue={
                                                                isContinuableLast
                                                            }
                                                            onContinue={
                                                                isContinuableLast
                                                                    ? continueLast
                                                                    : undefined
                                                            }
                                                            canEditResend={
                                                                canEditThis
                                                            }
                                                            onEditResend={
                                                                canEditThis
                                                                    ? editResendMessage
                                                                    : undefined
                                                            }
                                                            canRegenerate={
                                                                canRegenerateThis
                                                            }
                                                            onRegenerate={
                                                                canRegenerateThis
                                                                    ? regenerateMessage
                                                                    : undefined
                                                            }
                                                            hasFollowingMessages={
                                                                hasFollowingMessages
                                                            }
                                                            canFork={
                                                                canForkThis
                                                            }
                                                            onFork={
                                                                canForkThis
                                                                    ? forkFromMessage
                                                                    : undefined
                                                            }
                                                            canRollbackCheckpoint={
                                                                canRollbackThis
                                                            }
                                                            onRollbackCheckpoint={
                                                                canRollbackThis
                                                                    ? openRollbackDialog
                                                                    : undefined
                                                            }
                                                            maxMessageBytes={
                                                                maxMessageBytes
                                                            }
                                                            statusNotice={
                                                                activeStatusNotice
                                                            }
                                                            canCancelTasks={Boolean(
                                                                !inAutomatedWorkflowSession &&
                                                                message.id ===
                                                                    last?.id &&
                                                                session?.session
                                                                    .run_id &&
                                                                !cancellingRun,
                                                            )}
                                                            cancellingTaskIds={
                                                                message.id ===
                                                                last?.id
                                                                    ? activeCancellingTasks
                                                                    : undefined
                                                            }
                                                            onPreviewTaskOutput={
                                                                previewTaskOutput
                                                            }
                                                            onCancelTask={
                                                                cancelTask
                                                            }
                                                        />
                                                    </Fragment>
                                                );
                                            })}
                                        </ChatMessageList>
                                    )}
                                </ChatLayout>
                            )}
                        </Layout>
                    </VStack>
                    {showWorkbench && (
                        <WorkbenchView
                            state={state}
                            send={send}
                            online={online}
                            wide={wide}
                            filesRefreshKey={filesRefreshKey}
                            onOpenSession={(sessionId) =>
                                openWorkbenchSession(sessionId)
                            }
                            onOpenProjectFiles={openProjectFiles}
                            onOpenCliAuth={openCliAuthSettings}
                        />
                    )}
                    {settingsOpen && (
                        <VStack
                            gap={0}
                            width="100%"
                            height="100%"
                            style={{ flex: 1, minWidth: 0, minHeight: 0 }}
                        >
                            <AgentSettings
                                state={state}
                                send={send}
                                wide={wide}
                                initialTab={settingsInitialTab}
                                close={closeSettings}
                            />
                        </VStack>
                    )}
                    {!settingsOpen && filesOpen && activeFilesProject && (
                        <VStack
                            gap={0}
                            height="100%"
                            style={
                                wideFilesPanel
                                    ? {
                                          width: "clamp(340px, 38%, 420px)",
                                          flexShrink: 0,
                                          minHeight: 0,
                                          borderInlineStart:
                                              "var(--border-width, 1px) solid var(--color-border)",
                                      }
                                    : {
                                          flex: 1,
                                          width: "100%",
                                          minWidth: 0,
                                          minHeight: 0,
                                      }
                            }
                        >
                            <ProjectFiles
                                projectId={activeFilesProject.id}
                                projectName={
                                    activeFilesProject.display_name ||
                                    (activeFilesProjectId === currentProjectId
                                        ? currentProjectName
                                        : "") ||
                                    "云端项目"
                                }
                                online={online}
                                mode={wideFilesPanel ? "panel" : "page"}
                                onClose={closeProjectFiles}
                                refreshKey={filesRefreshKey}
                            />
                        </VStack>
                    )}
                </HStack>
            </AppShell>
            {!wide && (
                <SessionDrawer
                    state={state}
                    sessions={sessions}
                    appMode={appMode}
                    onAppModeChange={handleAppModeChange}
                    isOpen={drawerOpen}
                    onOpenChange={setDrawerOpen}
                    onSelectSession={selectSession}
                    onCreateSessionInProject={createSessionInProject}
                    onOpenProjectFiles={openProjectFiles}
                    onOpenConnection={() => setConnectionOpen(true)}
                    onReconnect={reconnect}
                    onOpenSettings={openSettings}
                />
            )}
            {connectionOpen && (
                <Connection
                    state={state}
                    send={send}
                    close={() => setConnectionOpen(false)}
                />
            )}
            <FilePreviewDialog
                projectId={currentProjectId || null}
                file={previewTaskFile}
                online={online}
                onClose={() => setPreviewTaskFile(null)}
            />
            <RollbackDialog
                target={rollbackTarget}
                projectId={currentProjectId}
                online={online}
                canRollback={canOperateMessages && !projectHasRunningSession}
                disabledReason={
                    !online
                        ? "当前处于离线状态"
                        : state.syncing
                          ? "正在同步会话状态"
                          : projectHasRunningSession
                            ? "当前项目有任务正在执行，请先停止或等待完成后再回滚"
                            : session?.read_only
                              ? "当前会话仅可阅读"
                              : session?.needs_workspace
                                ? "原项目目录不可用"
                                : undefined
                }
                submitting={isRollingBackWorkspace(state, state.selectedId)}
                lastRollback={state.lastRollback}
                lastRollbackError={state.lastRollbackError}
                onClose={closeRollbackDialog}
                onConfirm={confirmRollbackToCheckpoint}
            />
            {pendingPrompt && (
                <Dialog
                    isOpen
                    width={420}
                    purpose="form"
                    data-draft-prompt-dialog="true"
                    onOpenChange={(open) => {
                        if (!open) keepOriginalDraft();
                    }}
                >
                    <Layout
                        header={
                            <DialogHeader
                                title="已有未发送的草稿"
                                hasDivider
                                onOpenChange={(open) => {
                                    if (!open) keepOriginalDraft();
                                }}
                            />
                        }
                        content={
                            <LayoutContent>
                                <Text>
                                    {`当前输入框已有你编写的内容，选择「${pendingPrompt.item.shortTitle}」示例时希望如何处理？`}
                                </Text>
                            </LayoutContent>
                        }
                        footer={
                            <LayoutFooter hasDivider>
                                <HStack
                                    hAlign="end"
                                    gap={2}
                                    wrap="wrap"
                                    width="100%"
                                >
                                    <Button
                                        label="保留原文"
                                        variant="ghost"
                                        onClick={keepOriginalDraft}
                                    />
                                    <Button
                                        label="替换草稿"
                                        variant="secondary"
                                        onClick={replacePendingPrompt}
                                    />
                                    <Button
                                        label="追加到末尾"
                                        variant="primary"
                                        onClick={appendPendingPrompt}
                                    />
                                </HStack>
                            </LayoutFooter>
                        }
                    />
                </Dialog>
            )}
        </Fragment>
    );
}
createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <LayerProvider toast={{ position: "bottomEnd", maxVisible: 3 }}>
            <Agent />
        </LayerProvider>
    </AppBoundary>,
);
