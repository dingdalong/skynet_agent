import {
    useEffect,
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
    Card,
    ChatComposer,
    ChatComposerInput,
    ChatComposerDrawer,
    ChatSendButton,
    Dialog,
    DialogHeader,
    FileInput,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    Popover,
    Spinner,
    Text,
    TextArea,
    Thumbnail,
    VStack,
    type ChatComposerInputHandle,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    DocumentTextIcon,
    ExclamationTriangleIcon,
    FilmIcon,
    FolderOpenIcon,
    PaperClipIcon,
    PencilIcon,
    XMarkIcon,
} from "@heroicons/react/24/outline";
import { http } from "@skynet/app-sdk";
import { useImeCompositionGuard } from "./AgentSurface";
import { ModelControl } from "./ModelControl";
import { ProjectPicker } from "./ProjectPicker";
import {
    MAX_ATTACHMENT_IMAGE_BYTES,
    MAX_CHAT_ATTACHMENTS,
    MAX_CHAT_IMAGES,
    MAX_CHAT_VIDEOS,
    MAX_MESSAGE_IMAGE_BYTES,
    MAX_PENDING_STEERS,
    MAX_UPLOAD_FILE_BYTES,
    activeKernelCapabilities,
    activeKernelInfo,
    activeKernelModels,
    activeKernelType,
    activeModelId,
    clampUtf8Bytes,
    creatingProject,
    draftProject,
    isCancellingRun,
    isMutatingSteer,
    isSending,
    kernelDisplayName,
    messageBytesWarningThreshold,
    pendingQuestion,
    pendingSteers,
    resolveMaxMessageBytes,
    utf8ByteLength,
} from "@skynet/agent-client/selectors";
import type { AgentState, ChatAttachment } from "@skynet/agent-client/types";
import type { Json } from "@skynet/contracts";
import {
    buildAttachmentUploadUrl,
    buildFileDeleteUrl,
    formatStorageBytes,
} from "./format";
import {
    isChatImageCandidate,
    isChatVideoCandidate,
    prepareChatImageForUpload,
} from "./image-compress";

export type Send = (name: string, payload?: Json) => Promise<void>;
export interface ComposerHandle {
    applyDraft: (text: string) => void;
    getDraft: () => string;
    focus: () => void;
}
type Props = { state: AgentState; projectId: string; send: Send };

interface DraftAttachment {
    localId: string;
    name: string;
    sizeBytes: number;
    isImage: boolean;
    isVideo?: boolean;
    localPreviewUrl?: string;
    status: "uploading" | "ready" | "error";
    uploaded?: ChatAttachment;
    error?: string;
}

function makeLocalAttachmentId(): string {
    return `att-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
}

function revokePreviewUrls(items: readonly DraftAttachment[]) {
    for (const item of items) {
        if (item.localPreviewUrl) {
            URL.revokeObjectURL(item.localPreviewUrl);
        }
    }
}

export function Composer({
    state,
    projectId,
    send,
    wide = true,
    shortViewport = false,
    onOpenProjectFiles,
    onOpenCliAuth,
    handleRef,
}: Props & {
    wide?: boolean;
    shortViewport?: boolean;
    onOpenProjectFiles?: (projectId: string) => void;
    onOpenCliAuth?: () => void;
    handleRef?: Ref<ComposerHandle>;
}) {
    const saved = state.drafts[state.selectedId] ?? "";
    const previous = useRef({ id: state.selectedId, saved });
    const previousScope = useRef({
        selectedId: state.selectedId,
        projectId,
    });
    const editorRoot = useRef<HTMLDivElement>(null);
    const inputHandle = useRef<ChatComposerInputHandle>(null);
    const imeGuard = useImeCompositionGuard();
    const [draft, setDraft] = useState(saved);
    const [stoppingRun, setStoppingRun] = useState("");
    const [editingSteer, setEditingSteer] = useState<{
        id: string;
        text: string;
        error: string;
    } | null>(null);
    const [projectHint, setProjectHint] = useState(false);
    const [overflowNotice, setOverflowNotice] = useState<
        "paste" | "clipped" | null
    >(null);
    const [attachPopoverOpen, setAttachPopoverOpen] = useState(false);
    const [attachmentNotice, setAttachmentNotice] = useState<{
        type: "warning" | "error";
        message: string;
    } | null>(null);
    const [draftAttachments, setDraftAttachments] = useState<DraftAttachment[]>(
        [],
    );
    const draftRef = useRef(draft);
    const draftAttachmentsRef = useRef(draftAttachments);
    const removedIdsRef = useRef<Set<string>>(new Set());
    const awaitingSendRef = useRef<{
        seq: number;
        ids: Set<string>;
    } | null>(null);
    const wasSendingRef = useRef(false);
    const scopeTokenRef = useRef(0);
    const projectIdRef = useRef(projectId);

    useLayoutEffect(() => {
        draftRef.current = draft;
    }, [draft]);
    useLayoutEffect(() => {
        draftAttachmentsRef.current = draftAttachments;
    }, [draftAttachments]);
    useLayoutEffect(() => {
        projectIdRef.current = projectId;
    }, [projectId]);

    useEffect(() => {
        return () => {
            scopeTokenRef.current += 1;
            revokePreviewUrls(draftAttachmentsRef.current);
        };
    }, []);

    useLayoutEffect(() => {
        const last = previous.current;
        previous.current = { id: state.selectedId, saved };
        if (last.id !== state.selectedId) {
            setProjectHint(false);
            setOverflowNotice(null);
            setAttachmentNotice(null);
            setAttachPopoverOpen(false);
            setDraft(saved);
            return;
        }
        if (draftRef.current === last.saved && saved !== draftRef.current) {
            setOverflowNotice(null);
            setDraft(saved);
        }
    }, [saved, state.selectedId]);

    useLayoutEffect(() => {
        const prev = previousScope.current;
        if (
            prev.selectedId !== state.selectedId ||
            prev.projectId !== projectId
        ) {
            previousScope.current = {
                selectedId: state.selectedId,
                projectId,
            };
            scopeTokenRef.current += 1;
            removedIdsRef.current.clear();
            awaitingSendRef.current = null;
            revokePreviewUrls(draftAttachmentsRef.current);
            setDraftAttachments([]);
            setAttachmentNotice(null);
            setAttachPopoverOpen(false);
        }
    }, [projectId, state.selectedId]);

    const sending = isSending(state, state.selectedId);
    const chatAcceptedSeq = state.chatAcceptedSeq ?? 0;
    useLayoutEffect(() => {
        const awaiting = awaitingSendRef.current;
        if (awaiting && chatAcceptedSeq > awaiting.seq) {
            awaitingSendRef.current = null;
            const submitted = draftAttachmentsRef.current.filter((item) =>
                awaiting.ids.has(item.localId),
            );
            const remaining = draftAttachmentsRef.current.filter(
                (item) => !awaiting.ids.has(item.localId),
            );
            revokePreviewUrls(submitted);
            for (const id of awaiting.ids) {
                removedIdsRef.current.delete(id);
            }
            if (remaining.length === 0) {
                scopeTokenRef.current += 1;
                removedIdsRef.current.clear();
            }
            setDraftAttachments(remaining);
            setAttachmentNotice(null);
        } else if (awaiting && wasSendingRef.current && !sending) {
            awaitingSendRef.current = null;
        }
        wasSendingRef.current = sending;
    }, [chatAcceptedSeq, sending]);

    const session = state.sessions[state.selectedId];
    const project = draftProject(state);
    const creating = creatingProject(state);
    const missingProject = !session && !project;
    useLayoutEffect(() => {
        if (!missingProject) setProjectHint(false);
    }, [missingProject]);
    const active = !!session?.session.run_id;
    const currentQuestion = pendingQuestion(session);
    const waitingQuestion = active && Boolean(currentQuestion);
    const queuedSteers = pendingSteers(session);
    const steerLimitReached = queuedSteers.length >= MAX_PENDING_STEERS;
    const cancelling =
        (active && stoppingRun === session.session.run_id) ||
        isCancellingRun(state, state.selectedId);
    const kernelType = activeKernelType(state, session);
    const kernelInfo = activeKernelInfo(state, session);
    const kernelCapabilities = activeKernelCapabilities(state, session);
    const kernelModels = activeKernelModels(state, session);
    const isExternalKernel = kernelType !== "native";
    const supportsNativeSteer = kernelCapabilities.supports_steer;
    const externalLocked =
        isExternalKernel && kernelInfo?.status === "locked_unconfirmed";
    const externalUnauthorized = isExternalKernel && !kernelInfo?.authorized;

    const changingModel = Object.values(state.connection.pending).find(
        (item) =>
            session
                ? item.name === "AgentSessionModelSetReq" &&
                  item.target === state.selectedId
                : !isExternalKernel && item.name === "AgentPreferenceSetReq",
    );
    const online = state.connection.status === "online";
    const coarsePointer = useMediaQuery("(pointer: coarse)");
    const maxMessageBytes = resolveMaxMessageBytes(state);
    const warningBytesThreshold = messageBytesWarningThreshold(maxMessageBytes);
    const draftBytes = utf8ByteLength(draft);
    const currentModelId = changingModel?.text || activeModelId(state, session);
    const currentModel = kernelModels.find(
        (model) => model.id === currentModelId,
    );
    const modelAvailable = isExternalKernel
        ? !externalLocked &&
          !externalUnauthorized &&
          (kernelModels.length === 0 || Boolean(currentModel))
        : kernelModels.some(
              (model) => model.id === activeModelId(state, session),
          );

    const hasUploadingAttachment = draftAttachments.some(
        (item) => item.status === "uploading",
    );
    const hasErrorAttachment = draftAttachments.some(
        (item) => item.status === "error",
    );
    const readyDraftAttachments = draftAttachments.filter(
        (item): item is DraftAttachment & { uploaded: ChatAttachment } =>
            item.status === "ready" && Boolean(item.uploaded),
    );
    const readyAttachments = readyDraftAttachments.map((item) => item.uploaded);
    const hasImageAttachment = draftAttachments.some(
        (item) => item.uploaded?.kind === "image" || item.isImage,
    );
    const hasVideoAttachment = draftAttachments.some(
        (item) => item.uploaded?.kind === "video" || item.isVideo,
    );
    const totalReadyImageBytes = readyAttachments.reduce(
        (sum, item) => sum + (item.kind === "image" ? item.size_bytes : 0),
        0,
    );
    const imageBytesExceeded = totalReadyImageBytes > MAX_MESSAGE_IMAGE_BYTES;
    const imageUnsupportedByModel =
        !active &&
        hasImageAttachment &&
        Boolean(currentModel) &&
        !currentModel?.image_input;
    const videoUnsupportedByModel =
        !active &&
        hasVideoAttachment &&
        Boolean(currentModel) &&
        !currentModel?.image_input;
    const hasAttachments = draftAttachments.length > 0;
    const hasSendablePayload =
        Boolean(draft.trim()) ||
        (!active &&
            readyAttachments.length > 0 &&
            !hasUploadingAttachment &&
            !hasErrorAttachment);

    const attachDisabledReason = active
        ? "任务运行中插话暂不支持携带附件"
        : sending
          ? "正在发送消息，请稍候…"
          : !online
            ? "未连接服务器，暂不可上传附件"
            : session?.read_only
              ? "只读会话不可上传附件"
              : session?.needs_workspace
                ? "原项目目录不可用，请先重建项目目录"
                : missingProject || !projectId
                  ? "请先选择或新建云端项目后再添加附件"
                  : draftAttachments.length >= MAX_CHAT_ATTACHMENTS
                    ? `单条消息最多附带 ${MAX_CHAT_ATTACHMENTS} 个附件`
                    : undefined;
    const attachDisabled = Boolean(attachDisabledReason);

    useLayoutEffect(() => {
        if (attachDisabled && attachPopoverOpen) {
            setAttachPopoverOpen(false);
        }
    }, [attachDisabled, attachPopoverOpen]);

    const canSteer =
        active &&
        !cancelling &&
        !currentQuestion &&
        !steerLimitReached &&
        !hasAttachments;
    const canSend =
        online &&
        !session?.read_only &&
        !session?.needs_workspace &&
        !state.syncing &&
        !sending &&
        hasSendablePayload &&
        draftBytes <= maxMessageBytes &&
        !hasUploadingAttachment &&
        !hasErrorAttachment &&
        !imageBytesExceeded &&
        !imageUnsupportedByModel &&
        (active
            ? canSteer
            : modelAvailable && (!!session || (!!project && !creating)));

    const composerStatus = waitingQuestion
        ? undefined
        : online && externalLocked && !active
          ? {
                type: "error" as const,
                message:
                    "Codex 旧沙盒未确认，请前往「Agent 设置 → 外部引擎」检查并销毁",
            }
          : online && externalUnauthorized && !active
            ? {
                  type: "warning" as const,
                  message: `请先在「Agent 设置 → 外部引擎」完成 ${kernelDisplayName(kernelType, state.kernels)} 授权`,
              }
            : online && !isExternalKernel && !kernelModels.length && !active
              ? {
                    type: "warning" as const,
                    message: "Agent 管理员尚未配置模型服务",
                }
              : session?.read_only
                ? {
                      type: "warning" as const,
                      message: "当前会话只读，请新建会话继续",
                  }
                : session?.needs_workspace
                  ? {
                        type: "warning" as const,
                        message: "原项目目录不可用，请重建目录或新建会话",
                    }
                  : active && steerLimitReached
                    ? {
                          type: "warning" as const,
                          message: `排队插话已满（${MAX_PENDING_STEERS} 条），请稍候`,
                      }
                    : active && hasAttachments
                      ? {
                            type: "warning" as const,
                            message: "运行中插话暂不支持附件，请先移除",
                        }
                      : imageUnsupportedByModel
                        ? {
                              type: "warning" as const,
                              message:
                                  "当前模型不支持识图，请切换模型或移除图片",
                          }
                        : imageBytesExceeded
                          ? {
                                type: "error" as const,
                                message: "图片总大小不能超过 4 MiB",
                            }
                          : hasErrorAttachment
                            ? {
                                  type: "error" as const,
                                  message: "请先移除上传失败的附件",
                              }
                            : hasUploadingAttachment
                              ? {
                                    type: "warning" as const,
                                    message: "正在上传附件，请稍候…",
                                }
                              : attachmentNotice
                                ? attachmentNotice
                                : videoUnsupportedByModel
                                  ? {
                                        type: "warning" as const,
                                        message:
                                            "当前模型不支持识图，仅可读取视频元信息",
                                    }
                                  : missingProject && projectHint
                                    ? {
                                          type: "warning" as const,
                                          message: creating
                                              ? "正在创建云端项目，请稍候…"
                                              : "请先选择或新建云端项目",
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

    async function removeDraftAttachment(localId: string) {
        removedIdsRef.current.add(localId);
        const existing = draftAttachmentsRef.current.find(
            (item) => item.localId === localId,
        );
        if (existing?.localPreviewUrl) {
            URL.revokeObjectURL(existing.localPreviewUrl);
        }
        setDraftAttachments((current) =>
            current.filter((item) => item.localId !== localId),
        );
        setAttachmentNotice(null);
        const activeProj = projectIdRef.current;
        if (existing?.uploaded?.path && activeProj) {
            try {
                await http.request({
                    method: "DELETE",
                    path: buildFileDeleteUrl(
                        activeProj,
                        existing.uploaded.path,
                    ),
                });
            } catch {
                // 尽力清理草稿附件；即使已被删或断网也不阻断界面移除。
            }
        }
    }

    async function uploadSingleFile(
        file: File,
        localId: string,
        targetProjectId: string,
        scopeToken: number,
    ) {
        try {
            const prepared = await prepareChatImageForUpload(file);
            if (
                scopeTokenRef.current !== scopeToken ||
                removedIdsRef.current.has(localId)
            ) {
                return;
            }
            const isImageCandidate = isChatImageCandidate({
                name: prepared.filename,
                type: prepared.blob.type || file.type,
                size: prepared.blob.size,
            });
            if (prepared.blob.size > MAX_UPLOAD_FILE_BYTES) {
                throw new Error("单个文件不能超过 50 MiB");
            }
            if (
                isImageCandidate &&
                prepared.blob.size > MAX_ATTACHMENT_IMAGE_BYTES
            ) {
                throw new Error("单张图片压缩后仍超过 2 MiB 上限");
            }
            const uploaded = await http.upload<ChatAttachment>({
                path: buildAttachmentUploadUrl(
                    targetProjectId,
                    prepared.filename,
                ),
                file: prepared.blob,
                headers: {
                    "Content-Type":
                        prepared.blob.type || "application/octet-stream",
                },
            });
            if (
                scopeTokenRef.current !== scopeToken ||
                removedIdsRef.current.has(localId)
            ) {
                if (uploaded?.path) {
                    void http
                        .request({
                            method: "DELETE",
                            path: buildFileDeleteUrl(
                                targetProjectId,
                                uploaded.path,
                            ),
                        })
                        .catch(() => {});
                }
                return;
            }
            setDraftAttachments((current) =>
                current.map((item) => {
                    if (item.localId !== localId) return item;
                    const isImage = uploaded.kind === "image";
                    const isVideo = uploaded.kind === "video";
                    let previewUrl = item.localPreviewUrl;
                    if (!isImage && previewUrl) {
                        URL.revokeObjectURL(previewUrl);
                        previewUrl = undefined;
                    }
                    return {
                        ...item,
                        name: uploaded.name || prepared.filename,
                        sizeBytes: uploaded.size_bytes ?? prepared.blob.size,
                        isImage,
                        isVideo,
                        localPreviewUrl: previewUrl,
                        status: "ready",
                        uploaded,
                        error: undefined,
                    };
                }),
            );
        } catch (error) {
            if (
                scopeTokenRef.current !== scopeToken ||
                removedIdsRef.current.has(localId)
            ) {
                return;
            }
            const message =
                error instanceof Error ? error.message : String(error);
            setDraftAttachments((current) =>
                current.map((item) =>
                    item.localId === localId
                        ? {
                              ...item,
                              status: "error",
                              error: message || "上传失败",
                          }
                        : item,
                ),
            );
        }
    }

    function enqueueFiles(files: File[]) {
        if (!files.length) return;
        if (active) {
            setAttachmentNotice({
                type: "warning",
                message:
                    "任务运行中插话暂不支持携带附件，请等待任务完成后再发。",
            });
            return;
        }
        if (attachDisabledReason || !projectId) {
            setAttachmentNotice({
                type: "warning",
                message:
                    attachDisabledReason ?? "请先选择云端项目后再添加附件。",
            });
            if (missingProject) setProjectHint(true);
            return;
        }
        setAttachmentNotice(null);
        const existing = draftAttachmentsRef.current;
        const remainingSlots = MAX_CHAT_ATTACHMENTS - existing.length;
        if (remainingSlots <= 0) {
            setAttachmentNotice({
                type: "warning",
                message: `单条消息最多附带 ${MAX_CHAT_ATTACHMENTS} 个附件。`,
            });
            return;
        }
        let imageCount = existing.filter(
            (item) => item.uploaded?.kind === "image" || item.isImage,
        ).length;
        let videoCount = existing.filter(
            (item) => item.uploaded?.kind === "video" || item.isVideo,
        ).length;
        const accepted: { file: File; entry: DraftAttachment }[] = [];
        let skippedReason = "";
        for (const file of files) {
            if (accepted.length >= remainingSlots) {
                skippedReason = `单条消息最多附带 ${MAX_CHAT_ATTACHMENTS} 个附件，多余文件已忽略。`;
                break;
            }
            if (file.size > MAX_UPLOAD_FILE_BYTES) {
                skippedReason = `文件「${file.name}」超过 50 MiB 上限，已跳过。`;
                continue;
            }
            const isImage = isChatImageCandidate(file);
            const isVideo = !isImage && isChatVideoCandidate(file);
            if (isImage) {
                if (imageCount >= MAX_CHAT_IMAGES) {
                    skippedReason = `单条消息最多附带 ${MAX_CHAT_IMAGES} 张图片，多余图片已忽略。`;
                    continue;
                }
                imageCount += 1;
            } else if (isVideo) {
                if (videoCount >= MAX_CHAT_VIDEOS) {
                    skippedReason = `单条消息最多附带 ${MAX_CHAT_VIDEOS} 个视频，多余视频已忽略。`;
                    continue;
                }
                videoCount += 1;
            }
            const localId = makeLocalAttachmentId();
            const localPreviewUrl = isImage
                ? URL.createObjectURL(file)
                : undefined;
            accepted.push({
                file,
                entry: {
                    localId,
                    name: file.name || "attachment",
                    sizeBytes: file.size,
                    isImage,
                    isVideo,
                    localPreviewUrl,
                    status: "uploading",
                },
            });
        }
        if (skippedReason) {
            setAttachmentNotice({ type: "warning", message: skippedReason });
        }
        if (!accepted.length) return;
        const token = scopeTokenRef.current;
        const targetProjectId = projectId;
        setDraftAttachments((current) => [
            ...current,
            ...accepted.map((item) => item.entry),
        ]);
        for (const item of accepted) {
            void uploadSingleFile(
                item.file,
                item.entry.localId,
                targetProjectId,
                token,
            );
        }
    }

    function handleFileInputChange(value: File | File[] | null) {
        if (!value) return;
        const list = Array.isArray(value) ? value : [value];
        setAttachPopoverOpen(false);
        enqueueFiles(list);
    }

    function submit() {
        if (canSend) {
            setProjectHint(false);
            setOverflowNotice(null);
            setAttachmentNotice(null);
            if (!active && readyDraftAttachments.length > 0) {
                awaitingSendRef.current = {
                    seq: chatAcceptedSeq,
                    ids: new Set(
                        readyDraftAttachments.map((item) => item.localId),
                    ),
                };
                void send("chat.send", {
                    target: state.selectedId,
                    text: draft,
                    attachments: readyAttachments.map((item) => ({
                        name: item.name,
                        mime_type: item.mime_type,
                        size_bytes: item.size_bytes,
                        kind: item.kind,
                        path: item.path,
                    })),
                    attachment_paths: readyAttachments.map((item) => item.path),
                });
                return;
            }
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
        setProjectHint(false);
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
            getDraft: () => draftRef.current,
            applyDraft: (text: string) => {
                const clipped = clampUtf8Bytes(text, maxMessageBytes);
                setProjectHint(false);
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

    const attachmentTray =
        draftAttachments.length > 0 ? (
            <HStack
                gap={2}
                vAlign="center"
                wrap="wrap"
                width="100%"
                data-draft-attachments="true"
            >
                {draftAttachments.map((item) => {
                    if (item.isImage && item.status !== "error") {
                        return (
                            <Thumbnail
                                key={item.localId}
                                src={item.localPreviewUrl}
                                alt={item.name}
                                label={item.name}
                                isLoading={item.status === "uploading"}
                                showRemoveOn="always"
                                onRemove={() =>
                                    void removeDraftAttachment(item.localId)
                                }
                            />
                        );
                    }
                    return (
                        <Card
                            key={item.localId}
                            variant="muted"
                            padding={1.5}
                            data-draft-attachment-file={item.name}
                        >
                            <HStack gap={1.5} vAlign="center">
                                {item.status === "uploading" ? (
                                    <Spinner size="sm" aria-label="上传中" />
                                ) : item.status === "error" ? (
                                    <Icon
                                        icon={ExclamationTriangleIcon}
                                        size="sm"
                                        color="error"
                                    />
                                ) : item.isVideo ? (
                                    <Icon
                                        icon={FilmIcon}
                                        size="sm"
                                        color="secondary"
                                    />
                                ) : (
                                    <Icon
                                        icon={DocumentTextIcon}
                                        size="sm"
                                        color="secondary"
                                    />
                                )}
                                <VStack gap={0}>
                                    <Text
                                        type="supporting"
                                        color="primary"
                                        maxLines={1}
                                    >
                                        {item.name}
                                    </Text>
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={1}
                                    >
                                        {item.status === "uploading"
                                            ? "上传中…"
                                            : item.status === "error"
                                              ? item.error || "上传失败"
                                              : item.isVideo
                                                ? `视频 · ${formatStorageBytes(item.sizeBytes)}`
                                                : formatStorageBytes(
                                                      item.sizeBytes,
                                                  )}
                                    </Text>
                                </VStack>
                                <IconButton
                                    label={`移除附件 ${item.name}`}
                                    tooltip="移除附件"
                                    size="sm"
                                    variant="ghost"
                                    icon={<Icon icon={XMarkIcon} size="sm" />}
                                    onClick={() =>
                                        void removeDraftAttachment(item.localId)
                                    }
                                />
                            </HStack>
                        </Card>
                    );
                })}
            </HStack>
        ) : null;

    const showDrawer =
        !waitingQuestion &&
        (!session || queuedSteers.length > 0 || Boolean(attachmentTray));
    const waitingPreservedParts = [
        draft.trim() ? "已保留草稿" : "",
        draftAttachments.length > 0
            ? `已保留 ${draftAttachments.length} 个附件`
            : "",
        queuedSteers.length > 0 ? `待注入插话 ${queuedSteers.length} 条` : "",
    ].filter(Boolean);
    const waitingSummary = `${cancelling ? "正在停止当前任务…" : "等待回答上方问题"}${
        waitingPreservedParts.length > 0
            ? ` · ${waitingPreservedParts.join("、")}`
            : ""
    }`;

    const steerMutating = isMutatingSteer(state, state.selectedId);

    const submitSteerEdit = () => {
        if (!editingSteer || !session?.session.run_id) return;
        if (!editingSteer.text.trim()) {
            setEditingSteer((prev) =>
                prev ? { ...prev, error: "插话内容不能为空" } : null,
            );
            return;
        }
        if (utf8ByteLength(editingSteer.text) > maxMessageBytes) {
            setEditingSteer((prev) =>
                prev
                    ? {
                          ...prev,
                          error: `插话内容不能超过 ${maxMessageBytes} 字节`,
                      }
                    : null,
            );
            return;
        }
        const { id, text } = editingSteer;
        setEditingSteer(null);
        void send("steer.edit", {
            session_id: state.selectedId,
            run_id: session.session.run_id,
            steer_id: id,
            text,
        });
    };

    return (
        <>
            <ChatComposer
                className="agent-composer"
                data-waiting-question={waitingQuestion ? "true" : undefined}
                density={wide && !shortViewport ? "balanced" : "compact"}
                drawer={
                    showDrawer ? (
                        <ChatComposerDrawer
                            className="composer-drawer"
                            data-project-selected={
                                !session
                                    ? project
                                        ? "true"
                                        : "false"
                                    : undefined
                            }
                            data-pending-steers={
                                queuedSteers.length > 0 ? "true" : undefined
                            }
                        >
                            <VStack gap={2} width="100%">
                                {!session && (
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={2}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <ProjectPicker
                                            state={state}
                                            send={send}
                                            disabled={
                                                !online ||
                                                sending ||
                                                state.syncing ||
                                                creating
                                            }
                                        />
                                        {projectId && onOpenProjectFiles ? (
                                            <Button
                                                label="项目文件"
                                                size="sm"
                                                variant="ghost"
                                                icon={
                                                    <Icon
                                                        icon={FolderOpenIcon}
                                                        size="sm"
                                                    />
                                                }
                                                isDisabled={!online}
                                                onClick={() =>
                                                    onOpenProjectFiles(
                                                        projectId,
                                                    )
                                                }
                                            />
                                        ) : (
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                {creating
                                                    ? "正在创建项目…"
                                                    : "请先选择项目"}
                                            </Text>
                                        )}
                                    </HStack>
                                )}
                                {queuedSteers.length > 0 && (
                                    <VStack
                                        gap={1.5}
                                        width="100%"
                                        role="status"
                                        aria-live="polite"
                                    >
                                        <HStack
                                            gap={1.5}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            <Badge
                                                variant="info"
                                                label={
                                                    supportsNativeSteer
                                                        ? `待注入插话 ${queuedSteers.length}/${MAX_PENDING_STEERS}`
                                                        : `待续发提示 ${queuedSteers.length}/${MAX_PENDING_STEERS}`
                                                }
                                            />
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                {supportsNativeSteer
                                                    ? "当前步骤完成后自动并入任务"
                                                    : "本轮完成后自动续发"}
                                            </Text>
                                        </HStack>
                                        <VStack gap={0.5} width="100%">
                                            {queuedSteers.map((item, index) => (
                                                <HStack
                                                    key={
                                                        item.id ||
                                                        `${index}-${item.created_at}`
                                                    }
                                                    data-pending-steer-id={
                                                        item.id
                                                    }
                                                    hAlign="between"
                                                    vAlign="center"
                                                    gap={1.5}
                                                    width="100%"
                                                    style={{ minWidth: 0 }}
                                                >
                                                    <Text
                                                        type="supporting"
                                                        color="primary"
                                                        maxLines={1}
                                                        style={{
                                                            flex: 1,
                                                            minWidth: 0,
                                                        }}
                                                    >
                                                        {`${index + 1}. ${item.text.replace(/\s+/g, " ").trim()}`}
                                                    </Text>
                                                    <HStack
                                                        gap={0.5}
                                                        vAlign="center"
                                                        style={{
                                                            flexShrink: 0,
                                                        }}
                                                    >
                                                        <IconButton
                                                            data-steer-action="edit"
                                                            label={`编辑排队插话 ${index + 1}`}
                                                            tooltip="编辑插话"
                                                            size="sm"
                                                            variant="ghost"
                                                            isDisabled={
                                                                !online ||
                                                                cancelling ||
                                                                steerMutating ||
                                                                !session
                                                                    ?.session
                                                                    .run_id
                                                            }
                                                            icon={
                                                                <Icon
                                                                    icon={
                                                                        PencilIcon
                                                                    }
                                                                    size="sm"
                                                                />
                                                            }
                                                            onClick={() =>
                                                                setEditingSteer(
                                                                    {
                                                                        id: item.id,
                                                                        text: item.text,
                                                                        error: "",
                                                                    },
                                                                )
                                                            }
                                                        />
                                                        <IconButton
                                                            data-steer-action="cancel"
                                                            label={`撤回排队插话 ${index + 1}`}
                                                            tooltip="撤回插话"
                                                            size="sm"
                                                            variant="ghost"
                                                            isDisabled={
                                                                !online ||
                                                                cancelling ||
                                                                steerMutating ||
                                                                !session
                                                                    ?.session
                                                                    .run_id
                                                            }
                                                            icon={
                                                                <Icon
                                                                    icon={
                                                                        XMarkIcon
                                                                    }
                                                                    size="sm"
                                                                />
                                                            }
                                                            onClick={() => {
                                                                if (
                                                                    !session
                                                                        ?.session
                                                                        .run_id
                                                                )
                                                                    return;
                                                                void send(
                                                                    "steer.cancel",
                                                                    {
                                                                        session_id:
                                                                            state.selectedId,
                                                                        run_id: session
                                                                            .session
                                                                            .run_id,
                                                                        steer_id:
                                                                            item.id,
                                                                    },
                                                                );
                                                            }}
                                                        />
                                                    </HStack>
                                                </HStack>
                                            ))}
                                        </VStack>
                                    </VStack>
                                )}
                                {attachmentTray}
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
                                ? "当前会话只读，请新建会话继续…"
                                : session?.needs_workspace
                                  ? "请重建原项目目录或新建会话…"
                                  : active && cancelling
                                    ? "正在停止当前任务…"
                                    : active && currentQuestion
                                      ? "请先回答上方问题，或停止任务…"
                                      : active && steerLimitReached
                                        ? "插话队列已满，请稍候…"
                                        : active
                                          ? supportsNativeSteer
                                              ? "输入中途插话，当前步骤完成后注入…"
                                              : "输入排队提示词，本轮完成后自动续发…"
                                          : "描述任务，或粘贴/拖入图片与文件…"
                        }
                        onChange={changeDraft}
                        onPaste={handlePaste}
                        onFiles={enqueueFiles}
                        onCompositionStartCapture={
                            imeGuard.onCompositionStartCapture
                        }
                        onCompositionEndCapture={
                            imeGuard.onCompositionEndCapture
                        }
                        onKeyDownCapture={(event) => {
                            if (event.key !== "Enter" || event.shiftKey) return;
                            event.stopPropagation();
                            if (imeGuard.isImeComposingEvent(event)) return;
                            if (
                                coarsePointer &&
                                !event.metaKey &&
                                !event.ctrlKey
                            )
                                return;
                            event.preventDefault();
                            submit();
                        }}
                    />
                }
                footerActions={
                    waitingQuestion ? (
                        <Text
                            data-agent-waiting-summary="true"
                            type="supporting"
                            color="secondary"
                            role="status"
                            maxLines={1}
                            style={{ minWidth: 0 }}
                        >
                            {waitingSummary}
                        </Text>
                    ) : (
                        <HStack
                            className="composer-options"
                            gap={1}
                            wrap="wrap"
                            vAlign="center"
                            style={{ minWidth: 0, maxWidth: "100%" }}
                        >
                            <Popover
                                presentation="adaptive"
                                placement="above"
                                alignment="start"
                                label="添加聊天附件"
                                width={320}
                                isEnabled={!attachDisabled}
                                isOpen={attachPopoverOpen && !attachDisabled}
                                onOpenChange={setAttachPopoverOpen}
                                content={
                                    <VStack gap={2} width="100%">
                                        <FileInput
                                            label="添加聊天图片、视频或文件"
                                            description={`图片 ≤ ${MAX_CHAT_IMAGES} 张、视频 ≤ ${MAX_CHAT_VIDEOS} 个，共 ≤ ${MAX_CHAT_ATTACHMENTS} 个（大图自动压缩）`}
                                            mode="dropzone"
                                            isMultiple
                                            maxFiles={MAX_CHAT_ATTACHMENTS}
                                            maxSize={MAX_UPLOAD_FILE_BYTES}
                                            placeholder="点击选择或拖入图片、视频或文件"
                                            value={null}
                                            onChange={handleFileInputChange}
                                            width="100%"
                                        />
                                    </VStack>
                                }
                            >
                                <IconButton
                                    label="添加附件"
                                    tooltip={
                                        attachDisabledReason ??
                                        "添加附件（支持粘贴或拖入）"
                                    }
                                    icon={
                                        <Icon
                                            icon={PaperClipIcon}
                                            size="sm"
                                            color="secondary"
                                        />
                                    }
                                    size="sm"
                                    variant="ghost"
                                    isDisabled={attachDisabled}
                                />
                            </Popover>
                            {active && cancelling ? (
                                <Text
                                    type="supporting"
                                    color="secondary"
                                    role="status"
                                >
                                    正在停止…
                                </Text>
                            ) : active ? (
                                <Button
                                    label={
                                        supportsNativeSteer
                                            ? "发送插话"
                                            : "排队发送"
                                    }
                                    tooltip={
                                        steerLimitReached
                                            ? "排队提示已达上限"
                                            : supportsNativeSteer
                                              ? "当前步骤完成后注入任务（Enter 发送）"
                                              : "当前引擎将在本轮完成后自动续发（Enter 发送）"
                                    }
                                    size="sm"
                                    variant={canSend ? "primary" : "secondary"}
                                    isLoading={sending}
                                    isDisabled={!canSend}
                                    onClick={submit}
                                />
                            ) : null}
                        </HStack>
                    )
                }
                sendActions={
                    waitingQuestion ? undefined : (
                        <ModelControl
                            state={state}
                            session={session}
                            send={send}
                            onOpenCliAuth={onOpenCliAuth}
                        />
                    )
                }
                sendButton={
                    <ChatSendButton
                        isStopShown={active}
                        isDisabled={!canSend}
                        aria-disabled={
                            active ? !!cancelling || !online : !canSend
                        }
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
            {editingSteer && (
                <Dialog
                    isOpen
                    width={460}
                    purpose="form"
                    data-steer-edit-dialog="true"
                    onOpenChange={(open) => {
                        if (!open) setEditingSteer(null);
                    }}
                >
                    <Layout
                        header={
                            <DialogHeader
                                title="编辑待注入插话"
                                hasDivider
                                onOpenChange={(open) => {
                                    if (!open) setEditingSteer(null);
                                }}
                            />
                        }
                        content={
                            <LayoutContent>
                                <TextArea
                                    label="插话内容"
                                    rows={4}
                                    value={editingSteer.text}
                                    onChange={(value) =>
                                        setEditingSteer((prev) =>
                                            prev
                                                ? {
                                                      ...prev,
                                                      text: value,
                                                      error: "",
                                                  }
                                                : null,
                                        )
                                    }
                                    status={
                                        editingSteer.error
                                            ? {
                                                  type: "error",
                                                  message: editingSteer.error,
                                              }
                                            : undefined
                                    }
                                />
                            </LayoutContent>
                        }
                        footer={
                            <LayoutFooter hasDivider>
                                <HStack hAlign="end" gap={2} width="100%">
                                    <Button
                                        label="取消"
                                        variant="secondary"
                                        onClick={() => setEditingSteer(null)}
                                    />
                                    <Button
                                        label="保存"
                                        variant="primary"
                                        isDisabled={!editingSteer.text.trim()}
                                        onClick={submitSteerEdit}
                                    />
                                </HStack>
                            </LayoutFooter>
                        }
                    />
                </Dialog>
            )}
        </>
    );
}
