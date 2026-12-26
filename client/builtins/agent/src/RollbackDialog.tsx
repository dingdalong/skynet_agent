import { useCallback, useEffect, useRef, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    Dialog,
    DialogHeader,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    LayoutFooter,
    Spinner,
    Text,
    VStack,
} from "@astryxdesign/core";
import { ArrowPathIcon } from "@heroicons/react/24/outline";
import { http } from "@skynet/app-sdk";
import type { AgentState } from "@skynet/agent-client/types";
import {
    buildProjectChangesUrl,
    type ProjectChangeSkippedPath,
    type ProjectChangesResponse,
} from "./format";

export interface RollbackTarget {
    readonly sessionId: string;
    readonly messageId: string;
    readonly checkpointId: string;
}

export interface RollbackPreviewState {
    readonly loading: boolean;
    readonly error: string;
    readonly restored: number;
    readonly deleted: number;
    readonly treeId: string;
    readonly truncated: boolean;
    readonly skippedPaths: readonly ProjectChangeSkippedPath[];
    readonly skippedTotal: number;
    readonly skippedTruncated: boolean;
}

const VALID_TREE_ID_RE = /^[0-9a-f]{40}$/;

export function formatSkippedReasonLabel(reason: string): string {
    switch (reason) {
        case "nested_repo":
            return "嵌套子仓库";
        case "too_large":
            return "超过 10 MiB";
        case "unreadable":
            return "无读取权限";
        case "special_file":
            return "特殊文件类型";
        default:
            return "不受保护";
    }
}

export function canSubmitRollbackPreview(params: {
    projectId?: string;
    online: boolean;
    canRollback: boolean;
    submitting: boolean;
    localSubmitting: boolean;
    preview: RollbackPreviewState | null;
}): boolean {
    const {
        projectId,
        online,
        canRollback,
        submitting,
        localSubmitting,
        preview,
    } = params;
    if (!projectId || !online || !canRollback || submitting || localSubmitting)
        return false;
    if (!preview || preview.loading || preview.error) return false;
    if (!VALID_TREE_ID_RE.test(preview.treeId)) return false;
    return preview.restored > 0 || preview.deleted > 0;
}

export function RollbackDialog({
    target,
    projectId,
    online,
    canRollback,
    disabledReason,
    submitting,
    lastRollback,
    lastRollbackError,
    onClose,
    onConfirm,
}: {
    target: RollbackTarget | null;
    projectId?: string;
    online: boolean;
    canRollback: boolean;
    disabledReason?: string;
    submitting: boolean;
    lastRollback?: AgentState["lastRollback"];
    lastRollbackError?: AgentState["lastRollbackError"];
    onClose: () => void;
    onConfirm: (
        checkpointId: string,
        expectedTreeId: string,
    ) => void | Promise<void>;
}) {
    const [preview, setPreview] = useState<RollbackPreviewState | null>(null);
    const [localSubmitting, setLocalSubmitting] = useState(false);
    const [submitError, setSubmitError] = useState<{
        message: string;
        backupCheckpointId: string;
    } | null>(null);
    const reqSeqRef = useRef(0);
    const submitLockRef = useRef(false);
    const baseSuccessSeqRef = useRef(lastRollback?.seq ?? 0);
    const baseErrorSeqRef = useRef(lastRollbackError?.seq ?? 0);
    const prevTargetKeyRef = useRef("");

    const loadPreview = useCallback(
        (currentTarget: RollbackTarget) => {
            const seq = ++reqSeqRef.current;
            setSubmitError(null);
            if (!projectId) {
                setPreview({
                    loading: false,
                    error: "当前会话未关联可用项目目录，无法预览回滚影响",
                    restored: 0,
                    deleted: 0,
                    treeId: "",
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                });
                return;
            }
            if (!online) {
                setPreview({
                    loading: false,
                    error: "当前处于离线状态，恢复连接后可刷新预览",
                    restored: 0,
                    deleted: 0,
                    treeId: "",
                    truncated: false,
                    skippedPaths: [],
                    skippedTotal: 0,
                    skippedTruncated: false,
                });
                return;
            }
            setPreview({
                loading: true,
                error: "",
                restored: 0,
                deleted: 0,
                treeId: "",
                truncated: false,
                skippedPaths: [],
                skippedTotal: 0,
                skippedTruncated: false,
            });
            void http
                .request<ProjectChangesResponse>({
                    method: "GET",
                    path: buildProjectChangesUrl(
                        projectId,
                        currentTarget.checkpointId,
                    ),
                })
                .then((payload) => {
                    if (reqSeqRef.current !== seq) return;
                    const treeId =
                        typeof payload.tree_id === "string"
                            ? payload.tree_id.trim()
                            : "";
                    if (!VALID_TREE_ID_RE.test(treeId)) {
                        setPreview({
                            loading: false,
                            error: "服务端未返回有效的预览树凭据，请刷新重试",
                            restored: 0,
                            deleted: 0,
                            treeId: "",
                            truncated: false,
                            skippedPaths: [],
                            skippedTotal: 0,
                            skippedTruncated: false,
                        });
                        return;
                    }
                    const restored = Math.max(
                        0,
                        Number(payload.restored_count ?? 0),
                    );
                    const deleted = Math.max(
                        0,
                        Number(payload.deleted_count ?? 0),
                    );
                    const skippedPaths = Array.isArray(payload.skipped_paths)
                        ? payload.skipped_paths
                        : [];
                    setPreview({
                        loading: false,
                        error: "",
                        restored,
                        deleted,
                        treeId,
                        truncated: payload.truncated === true,
                        skippedPaths,
                        skippedTotal: Math.max(
                            skippedPaths.length,
                            Number(
                                payload.skipped_total ?? skippedPaths.length,
                            ),
                        ),
                        skippedTruncated: payload.skipped_truncated === true,
                    });
                })
                .catch((err) => {
                    if (reqSeqRef.current !== seq) return;
                    setPreview({
                        loading: false,
                        error:
                            err instanceof Error
                                ? err.message
                                : "无法获取回滚预览，请刷新重试",
                        restored: 0,
                        deleted: 0,
                        treeId: "",
                        truncated: false,
                        skippedPaths: [],
                        skippedTotal: 0,
                        skippedTruncated: false,
                    });
                });
        },
        [online, projectId],
    );

    const targetKey = target
        ? `${target.sessionId}:${target.messageId}:${target.checkpointId}`
        : "";

    useEffect(() => {
        if (!target) {
            reqSeqRef.current += 1;
            submitLockRef.current = false;
            prevTargetKeyRef.current = "";
            setLocalSubmitting(false);
            setSubmitError(null);
            setPreview(null);
            return;
        }
        if (prevTargetKeyRef.current !== targetKey) {
            prevTargetKeyRef.current = targetKey;
            submitLockRef.current = false;
            setLocalSubmitting(false);
            setSubmitError(null);
            baseSuccessSeqRef.current = lastRollback?.seq ?? 0;
            baseErrorSeqRef.current = lastRollbackError?.seq ?? 0;
        }
        loadPreview(target);
        return () => {
            reqSeqRef.current += 1;
        };
    }, [target, targetKey, loadPreview]);

    useEffect(() => {
        if (!target || !lastRollback) return;
        if (lastRollback.seq <= baseSuccessSeqRef.current) return;
        if (
            lastRollback.sessionId === target.sessionId &&
            lastRollback.checkpointId === target.checkpointId
        ) {
            baseSuccessSeqRef.current = lastRollback.seq;
            submitLockRef.current = false;
            setLocalSubmitting(false);
            setSubmitError(null);
            onClose();
        }
    }, [lastRollback, onClose, target]);

    useEffect(() => {
        if (!target || !lastRollbackError) return;
        if (lastRollbackError.seq <= baseErrorSeqRef.current) return;
        if (
            lastRollbackError.sessionId === target.sessionId &&
            lastRollbackError.checkpointId === target.checkpointId
        ) {
            baseErrorSeqRef.current = lastRollbackError.seq;
            submitLockRef.current = false;
            setLocalSubmitting(false);
            setSubmitError({
                message: lastRollbackError.message,
                backupCheckpointId: lastRollbackError.backupCheckpointId,
            });
        }
    }, [lastRollbackError, target]);

    useEffect(() => {
        if (!submitting && !online && submitLockRef.current) {
            submitLockRef.current = false;
            setLocalSubmitting(false);
        }
    }, [online, submitting]);

    if (!target) return null;

    const busy = submitting || localSubmitting;
    const confirmEnabled = canSubmitRollbackPreview({
        projectId,
        online,
        canRollback,
        submitting,
        localSubmitting,
        preview,
    });
    const noChanges = Boolean(
        preview &&
        !preview.loading &&
        !preview.error &&
        VALID_TREE_ID_RE.test(preview.treeId) &&
        preview.restored === 0 &&
        preview.deleted === 0,
    );

    const handleClose = () => {
        if (busy) return;
        reqSeqRef.current += 1;
        submitLockRef.current = false;
        setLocalSubmitting(false);
        onClose();
    };

    const handleConfirm = async () => {
        if (!confirmEnabled || submitLockRef.current || !preview) return;
        submitLockRef.current = true;
        setLocalSubmitting(true);
        setSubmitError(null);
        try {
            await onConfirm(target.checkpointId, preview.treeId);
        } catch (err) {
            submitLockRef.current = false;
            setLocalSubmitting(false);
            setSubmitError({
                message: err instanceof Error ? err.message : String(err),
                backupCheckpointId: "",
            });
        }
    };

    return (
        <Dialog
            isOpen
            width={540}
            purpose="form"
            data-rollback-confirm-dialog="true"
            onOpenChange={(open) => {
                if (!open) handleClose();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title="回滚代码到此步前"
                        hasDivider
                        onOpenChange={(open) => {
                            if (!open) handleClose();
                        }}
                    />
                }
                content={
                    <LayoutContent>
                        <VStack gap={3} width="100%">
                            <Text>
                                将把当前项目代码还原到检查点（
                                {target.checkpointId}
                                ）对应的状态，回滚前会自动保存一份备份快照，对话记录保持不变。
                            </Text>
                            {!canRollback && disabledReason && !busy && (
                                <Banner
                                    status="warning"
                                    title="当前暂不可回滚"
                                    description={disabledReason}
                                />
                            )}
                            {submitError && (
                                <Banner
                                    status="error"
                                    title="回滚未完成"
                                    description={
                                        submitError.backupCheckpointId &&
                                        !submitError.message.includes(
                                            submitError.backupCheckpointId,
                                        )
                                            ? `${submitError.message}（备份检查点：${submitError.backupCheckpointId}）`
                                            : submitError.message
                                    }
                                    endContent={
                                        <Button
                                            label="刷新预览"
                                            size="sm"
                                            variant="secondary"
                                            icon={
                                                <Icon
                                                    icon={ArrowPathIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={busy || !online}
                                            onClick={() => loadPreview(target)}
                                        />
                                    }
                                />
                            )}
                            {preview?.loading ? (
                                <HStack gap={2} vAlign="center">
                                    <Spinner
                                        size="sm"
                                        aria-label="正在统计受影响文件"
                                    />
                                    <Text type="supporting" color="secondary">
                                        正在计算受控文件变更数量…
                                    </Text>
                                </HStack>
                            ) : preview?.error ? (
                                <Banner
                                    status="warning"
                                    title="未能获取回滚预览"
                                    description={preview.error}
                                    endContent={
                                        <Button
                                            label="刷新预览"
                                            size="sm"
                                            variant="secondary"
                                            icon={
                                                <Icon
                                                    icon={ArrowPathIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={busy || !online}
                                            onClick={() => loadPreview(target)}
                                        />
                                    }
                                />
                            ) : noChanges ? (
                                <Banner
                                    status="info"
                                    title="当前代码已与该检查点一致"
                                    description="没有需要还原或清理的受控文件变更。"
                                    endContent={
                                        <Button
                                            label="刷新预览"
                                            size="sm"
                                            variant="secondary"
                                            icon={
                                                <Icon
                                                    icon={ArrowPathIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={busy || !online}
                                            onClick={() => loadPreview(target)}
                                        />
                                    }
                                />
                            ) : preview ? (
                                <VStack gap={1.5} width="100%">
                                    <HStack
                                        gap={1.5}
                                        wrap="wrap"
                                        vAlign="center"
                                    >
                                        <Badge
                                            variant="info"
                                            label={`还原 ${preview.restored} 个受控文件`}
                                        />
                                        <Badge
                                            variant="error"
                                            label={`移除 ${preview.deleted} 个新增受控文件`}
                                        />
                                        <Button
                                            label="刷新预览"
                                            size="sm"
                                            variant="ghost"
                                            icon={
                                                <Icon
                                                    icon={ArrowPathIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={busy || !online}
                                            onClick={() => loadPreview(target)}
                                        />
                                    </HStack>
                                    {preview.truncated && (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            改动文件超过 500
                                            个，上方统计为完整数量。
                                        </Text>
                                    )}
                                </VStack>
                            ) : null}
                            {preview &&
                                !preview.loading &&
                                preview.skippedPaths.length > 0 && (
                                    <Card
                                        variant="muted"
                                        padding={3}
                                        width="100%"
                                        data-rollback-skipped-paths="true"
                                    >
                                        <VStack gap={1} width="100%">
                                            <Text
                                                type="supporting"
                                                weight="semibold"
                                            >
                                                {`以下 ${preview.skippedTotal} 处路径未还原（将保持当前原样）：`}
                                            </Text>
                                            {preview.skippedPaths
                                                .slice(0, 12)
                                                .map((item) => (
                                                    <Text
                                                        key={item.path}
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        {`• ${item.path}（${formatSkippedReasonLabel(item.reason)}）`}
                                                    </Text>
                                                ))}
                                            {(preview.skippedTruncated ||
                                                preview.skippedPaths.length >
                                                    12) && (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    {`… 其余 ${Math.max(0, preview.skippedTotal - Math.min(12, preview.skippedPaths.length))} 处已省略`}
                                                </Text>
                                            )}
                                        </VStack>
                                    </Card>
                                )}
                            <Card variant="muted" padding={3} width="100%">
                                <VStack gap={1} width="100%">
                                    <Text type="supporting" weight="semibold">
                                        以下内容未纳入快照，回滚时不会被还原或删除：
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • .gitignore 忽略的文件（如
                                        .env、构建产物与缓存）
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • node_modules/ 依赖目录
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • 超过 10 MiB 的大文件
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • .skynet-attachments/ 会话附件目录
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • .skynet-tasks/ 异步任务报告与日志目录
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • 嵌套子 Git 仓库内部的改动
                                    </Text>
                                    <Text type="supporting" color="secondary">
                                        • 无读取权限的文件/目录与特殊文件类型
                                    </Text>
                                </VStack>
                            </Card>
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter hasDivider>
                        <HStack hAlign="end" gap={2} width="100%">
                            <Button
                                label="取消"
                                variant="secondary"
                                isDisabled={busy}
                                onClick={handleClose}
                            />
                            <Button
                                label={busy ? "正在回滚…" : "确认回滚代码"}
                                variant="destructive"
                                isDisabled={!confirmEnabled}
                                onClick={() => {
                                    void handleConfirm();
                                }}
                            />
                        </HStack>
                    </LayoutFooter>
                }
            />
        </Dialog>
    );
}
