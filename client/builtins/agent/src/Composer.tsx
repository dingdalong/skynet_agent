import {
    useImperativeHandle,
    useLayoutEffect,
    useRef,
    useState,
    type ClipboardEvent,
    type Ref,
} from "react";
import {
    Badge,
    Button,
    ChatComposer,
    ChatComposerInput,
    ChatComposerDrawer,
    ChatSendButton,
    DropdownMenu,
    HStack,
    Icon,
    IconButton,
    Text,
    VStack,
    type ChatComposerInputHandle,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import { ArrowPathIcon, CpuChipIcon } from "@heroicons/react/24/outline";
import { ProjectPicker } from "./ProjectPicker";
import {
    MAX_PENDING_STEERS,
    clampUtf8Bytes,
    creatingProject,
    draftProject,
    isCancellingRun,
    isSending,
    messageBytesWarningThreshold,
    pendingQuestion,
    pendingSteers,
    resolveMaxMessageBytes,
    utf8ByteLength,
} from "@skynet/agent-client/selectors";
import type { AgentState } from "@skynet/agent-client/types";
import type { Json } from "@skynet/contracts";

export type Send = (name: string, payload?: Json) => Promise<void>;
export interface ComposerHandle {
    applyDraft: (text: string) => void;
    focus: () => void;
}
type Props = { state: AgentState; send: Send };

export function Composer({
    state,
    send,
    wide = true,
    shortViewport = false,
    handleRef,
}: Props & {
    wide?: boolean;
    shortViewport?: boolean;
    handleRef?: Ref<ComposerHandle>;
}) {
    const saved = state.drafts[state.selectedId] ?? "";
    const previous = useRef({ id: state.selectedId, saved });
    const editorRoot = useRef<HTMLDivElement>(null);
    const inputHandle = useRef<ChatComposerInputHandle>(null);
    const [draft, setDraft] = useState(saved);
    const [stoppingRun, setStoppingRun] = useState("");
    const [projectHint, setProjectHint] = useState(false);
    const [overflowNotice, setOverflowNotice] = useState<
        "paste" | "clipped" | null
    >(null);
    const draftRef = useRef(draft);
    useLayoutEffect(() => {
        draftRef.current = draft;
    }, [draft]);
    useLayoutEffect(() => {
        const last = previous.current;
        previous.current = { id: state.selectedId, saved };
        if (last.id !== state.selectedId) {
            setProjectHint(false);
            setOverflowNotice(null);
            setDraft(saved);
            return;
        }
        if (draftRef.current === last.saved && saved !== draftRef.current) {
            setOverflowNotice(null);
            setDraft(saved);
        }
    }, [saved, state.selectedId]);
    const session = state.sessions[state.selectedId];
    const project = draftProject(state);
    const creating = creatingProject(state);
    const missingProject = !session && !project;
    useLayoutEffect(() => {
        if (!missingProject) setProjectHint(false);
    }, [missingProject]);
    const sending = isSending(state, state.selectedId);
    const active = !!session?.session.run_id;
    const currentQuestion = pendingQuestion(session);
    const queuedSteers = pendingSteers(session);
    const steerLimitReached = queuedSteers.length >= MAX_PENDING_STEERS;
    const pending = Object.values(state.connection.pending).filter(
        (item) => item.target === state.selectedId,
    );
    const cancelling =
        (active && stoppingRun === session.session.run_id) ||
        isCancellingRun(state, state.selectedId);
    const changingModel = pending.find(
        (item) => item.name === "AgentSessionModelSetReq",
    );
    const online = state.connection.status === "online";
    const coarsePointer = useMediaQuery("(pointer: coarse)");
    const maxMessageBytes = resolveMaxMessageBytes(state);
    const warningBytesThreshold = messageBytesWarningThreshold(maxMessageBytes);
    const draftBytes = utf8ByteLength(draft);
    const modelAvailable = state.models.some(
        (model) => model.id === (session?.model_id || state.defaultModelId),
    );
    const canSteer =
        active && !cancelling && !currentQuestion && !steerLimitReached;
    const canSend =
        online &&
        !session?.read_only &&
        !session?.needs_workspace &&
        !state.syncing &&
        !sending &&
        !!draft.trim() &&
        draftBytes <= maxMessageBytes &&
        (active
            ? canSteer
            : modelAvailable && (!!session || (!!project && !creating)));
    const composerStatus =
        online && !state.models.length && !active
            ? {
                  type: "warning" as const,
                  message: "Agent 管理员尚未配置模型服务",
              }
            : session?.read_only
              ? {
                    type: "warning" as const,
                    message: "当前会话为只读模式，可浏览历史或新建会话继续。",
                }
              : session?.needs_workspace
                ? {
                      type: "warning" as const,
                      message:
                          "原项目目录不可用，可在上方重建项目目录或新建会话。",
                  }
                : active && currentQuestion && !!draft.trim()
                  ? {
                        type: "warning" as const,
                        message: "请先在上方问题卡片提交回答，或停止当前任务。",
                    }
                  : active && steerLimitReached
                    ? {
                          type: "warning" as const,
                          message: `排队插话已达上限（${MAX_PENDING_STEERS} 条），请等待当前步骤完成后继续发送。`,
                      }
                    : missingProject && (projectHint || !!draft.trim())
                      ? {
                            type: "warning" as const,
                            message: creating
                                ? "正在创建云端项目，请稍候…"
                                : "请先在上方选择或新建云端项目，再发送消息。",
                        }
                      : draftBytes > maxMessageBytes
                        ? {
                              type: "error" as const,
                              message: `输入内容已超出上限（${draftBytes.toLocaleString("zh-CN")} / ${maxMessageBytes.toLocaleString("zh-CN")} 字节）`,
                          }
                        : overflowNotice === "paste"
                          ? {
                                type: "warning" as const,
                                message: `内容超出上限（${maxMessageBytes.toLocaleString("zh-CN")} 字节），未粘贴`,
                            }
                          : overflowNotice === "clipped"
                            ? {
                                  type: "warning" as const,
                                  message: `输入内容超出上限，已自动截断至 ${maxMessageBytes.toLocaleString("zh-CN")} 字节`,
                              }
                            : draftBytes >= warningBytesThreshold
                              ? {
                                    type: "warning" as const,
                                    message: `输入内容已接近上限（${draftBytes.toLocaleString("zh-CN")} / ${maxMessageBytes.toLocaleString("zh-CN")} 字节）`,
                                }
                              : undefined;
    const currentModelId =
        changingModel?.text || session?.model_id || state.defaultModelId;
    const currentModel = state.models.find(
        (model) => model.id === currentModelId,
    );
    const modelDisabledMessage = session?.read_only
        ? "只读会话不可切换模型"
        : !online
          ? "未连接时无法切换模型"
          : changingModel
            ? "正在切换模型…"
            : undefined;
    function submit() {
        if (canSend) {
            setProjectHint(false);
            setOverflowNotice(null);
            void send("chat.send", { target: state.selectedId, text: draft });
            return;
        }
        if (
            missingProject &&
            online &&
            !state.syncing &&
            !sending &&
            !creating
        ) {
            setProjectHint(true);
        }
    }
    function handlePaste(
        _event: ClipboardEvent<HTMLDivElement>,
        text: string,
    ): boolean {
        if (!text) return false;
        const editable = editorRoot.current?.querySelector("[contenteditable]");
        let selectedBytes = 0;
        const selection = window.getSelection();
        if (
            editable &&
            selection &&
            selection.rangeCount > 0 &&
            !selection.isCollapsed
        ) {
            const range = selection.getRangeAt(0);
            if (editable.contains(range.commonAncestorContainer)) {
                selectedBytes = utf8ByteLength(range.toString());
            }
        }
        const nextBytes =
            utf8ByteLength(draft) - selectedBytes + utf8ByteLength(text);
        if (nextBytes > maxMessageBytes) {
            setOverflowNotice("paste");
            return true;
        }
        setOverflowNotice(null);
        return false;
    }
    function changeDraft(value: string) {
        if (value === draft) return;
        setOverflowNotice(null);
        setDraft(value);
        if (utf8ByteLength(value) <= maxMessageBytes) {
            void send("draft.set", { target: state.selectedId, text: value });
        }
    }
    useImperativeHandle(
        handleRef,
        () => ({
            focus: () => {
                inputHandle.current?.focus();
            },
            applyDraft: (text: string) => {
                const clipped = clampUtf8Bytes(text, maxMessageBytes);
                setOverflowNotice(clipped !== text ? "clipped" : null);
                setDraft(clipped);
                void send("draft.set", {
                    target: state.selectedId,
                    text: clipped,
                });
                requestAnimationFrame(() => {
                    inputHandle.current?.focus();
                    const editable =
                        editorRoot.current?.querySelector("[contenteditable]");
                    if (editable) {
                        const selection = window.getSelection();
                        selection?.selectAllChildren(editable);
                        selection?.collapseToEnd();
                    }
                });
            },
        }),
        [maxMessageBytes, send, state.selectedId],
    );
    return (
        <ChatComposer
            density={wide && !shortViewport ? "balanced" : "compact"}
            drawer={
                !session ? (
                    <ChatComposerDrawer
                        className="composer-drawer"
                        data-project-selected={project ? "true" : "false"}
                    >
                        <ProjectPicker
                            state={state}
                            send={send}
                            disabled={
                                !online || sending || state.syncing || creating
                            }
                        />
                    </ChatComposerDrawer>
                ) : queuedSteers.length > 0 ? (
                    <ChatComposerDrawer
                        className="composer-drawer"
                        data-pending-steers="true"
                    >
                        <VStack
                            gap={1.5}
                            width="100%"
                            role="status"
                            aria-live="polite"
                        >
                            <HStack gap={1.5} vAlign="center" wrap="wrap">
                                <Badge
                                    variant="info"
                                    label={`待注入插话 ${queuedSteers.length}/${MAX_PENDING_STEERS}`}
                                />
                                <Text type="supporting" color="secondary">
                                    当前步骤完成后自动并入任务
                                </Text>
                            </HStack>
                            <VStack gap={0.5} width="100%">
                                {queuedSteers.map((item, index) => (
                                    <Text
                                        key={
                                            item.id ||
                                            `${index}-${item.created_at}`
                                        }
                                        type="supporting"
                                        color="primary"
                                        maxLines={1}
                                    >
                                        {`${index + 1}. ${item.text.replace(/\s+/g, " ").trim()}`}
                                    </Text>
                                ))}
                            </VStack>
                        </VStack>
                    </ChatComposerDrawer>
                ) : undefined
            }
            onSubmit={submit}
            value={draft}
            status={composerStatus}
            statusPosition="bottom"
            input={
                <ChatComposerInput
                    id="agent-message"
                    ref={editorRoot}
                    handleRef={inputHandle}
                    label="发送给 Agent"
                    hasHistory={false}
                    pasteAsToken={false}
                    enterKeyHint={coarsePointer ? "enter" : "send"}
                    value={draft}
                    placeholder={
                        session?.read_only
                            ? "当前会话为只读模式，请新建会话继续…"
                            : session?.needs_workspace
                              ? "请重建原项目目录或新建会话…"
                              : active && cancelling
                                ? "正在停止当前任务…"
                                : active && currentQuestion
                                  ? "请先在上方问题卡片回答，或点击右侧停止任务…"
                                  : active && steerLimitReached
                                    ? "排队插话已达上限，请等待当前步骤消化…"
                                    : active
                                      ? "任务进行中，可直接输入中途插话，当前步骤完成后注入…"
                                      : "描述你的任务…"
                    }
                    onChange={changeDraft}
                    onPaste={handlePaste}
                    onKeyDownCapture={(event) => {
                        if (event.key !== "Enter" || event.shiftKey) return;
                        event.stopPropagation();
                        if (
                            event.nativeEvent.isComposing ||
                            event.keyCode === 229
                        )
                            return;
                        if (coarsePointer && !event.metaKey && !event.ctrlKey)
                            return;
                        event.preventDefault();
                        submit();
                    }}
                />
            }
            footerActions={
                <HStack
                    className="composer-options"
                    gap={1}
                    wrap="wrap"
                    style={{ minWidth: 0, maxWidth: "100%" }}
                >
                    <DropdownMenu
                        presentation="adaptive"
                        placement="above"
                        button={{
                            // 手机底部面板以此为标题；当前模型由按钮文字和菜单勾选标出。
                            label: "选择模型",
                            children:
                                currentModel?.name ??
                                (state.models.length
                                    ? "请选择模型"
                                    : "等待模型"),
                            icon: (
                                <Icon
                                    icon={CpuChipIcon}
                                    size="sm"
                                    color="secondary"
                                />
                            ),
                            endContent: (
                                <Icon
                                    icon="chevronDown"
                                    size="sm"
                                    color="secondary"
                                />
                            ),
                            size: "sm",
                            variant: "ghost",
                            tooltip: modelDisabledMessage ?? currentModel?.name,
                            isLoading: !!changingModel,
                            isDisabled:
                                !!session?.read_only ||
                                !!changingModel ||
                                !online,
                        }}
                        header={
                            <HStack
                                gap={2}
                                hAlign="between"
                                vAlign="center"
                                paddingInline={3}
                                paddingBlock={1}
                            >
                                <Text type="supporting" color="secondary">
                                    模型
                                </Text>
                                <IconButton
                                    label="刷新模型"
                                    tooltip="刷新模型"
                                    icon={
                                        <Icon
                                            icon={ArrowPathIcon}
                                            size="sm"
                                            className={
                                                state.syncing
                                                    ? "skynet-spin"
                                                    : undefined
                                            }
                                        />
                                    }
                                    size="sm"
                                    variant="ghost"
                                    isDisabled={state.syncing}
                                    onClick={() => void send("models.refresh")}
                                />
                            </HStack>
                        }
                        items={
                            state.models.length
                                ? state.models.map((model) => ({
                                      id: model.id,
                                      label: model.name,
                                      description:
                                          model.id !== model.name
                                              ? model.id
                                              : undefined,
                                      endContent:
                                          model.id === currentModelId ? (
                                              <Icon
                                                  icon="check"
                                                  size="sm"
                                                  color="accent"
                                                  label="当前模型"
                                              />
                                          ) : undefined,
                                      onClick: () => {
                                          if (model.id !== currentModelId)
                                              void send("model.select", {
                                                  id: model.id,
                                              });
                                      },
                                  }))
                                : [{ label: "暂无可用模型", isDisabled: true }]
                        }
                    />
                </HStack>
            }
            sendActions={
                active && cancelling ? (
                    <Text type="supporting" color="secondary" role="status">
                        正在停止…
                    </Text>
                ) : active && currentQuestion ? (
                    <Text type="supporting" color="secondary" role="status">
                        等待回答问题
                    </Text>
                ) : active ? (
                    <Button
                        label="发送插话"
                        tooltip={
                            steerLimitReached
                                ? "排队插话已达上限"
                                : "当前步骤完成后注入任务（Enter 发送）"
                        }
                        size="sm"
                        variant={canSend ? "primary" : "secondary"}
                        isLoading={sending}
                        isDisabled={!canSend}
                        onClick={submit}
                    />
                ) : wide &&
                  !coarsePointer &&
                  !session?.read_only &&
                  !session?.needs_workspace ? (
                    <Text type="supporting" color="secondary">
                        {missingProject
                            ? creating
                                ? "正在创建项目…"
                                : "请先选择项目"
                            : "Enter 发送"}
                    </Text>
                ) : undefined
            }
            sendButton={
                <ChatSendButton
                    isStopShown={active}
                    isDisabled={!canSend}
                    aria-disabled={active ? !!cancelling || !online : !canSend}
                    onSend={submit}
                    onStop={() => {
                        if (!active || cancelling || !online) return;
                        const runId = session.session.run_id;
                        setStoppingRun(runId);
                        void send("chat.cancel", {
                            target: state.selectedId,
                            runId,
                        }).finally(() =>
                            setStoppingRun((current) =>
                                current === runId ? "" : current,
                            ),
                        );
                    }}
                />
            }
        />
    );
}
