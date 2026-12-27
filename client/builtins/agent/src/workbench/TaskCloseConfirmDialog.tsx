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
    SegmentedControl,
    SegmentedControlItem,
    Spinner,
    Text,
    VStack,
} from "@astryxdesign/core";
import { ArrowPathIcon } from "@heroicons/react/24/outline";
import { http } from "@skynet/app-sdk";
import type {
    AgentState,
    WorkflowWorkspaceAction,
} from "@skynet/agent-client/types";
import {
    buildProjectChangesUrl,
    type ProjectChangeSkippedPath,
    type ProjectChangesResponse,
} from "../format";
import { formatSkippedReasonLabel } from "../RollbackDialog";

const VALID_TREE_ID_RE = /^[0-9a-f]{40}$/;

export interface TaskCloseConfirmTarget {
    readonly kind:
        | "drop_task"
        | "split_task"
        | "approve_split_proposal"
        | "rollback_and_redo";
    readonly title: string;
    readonly description: string;
    readonly cloudProjectId: string;
    readonly baseCheckpointId: string;
    readonly forceRollbackOnly?: boolean;
}

interface PreviewState {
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

export function TaskCloseConfirmDialog({
    target,
    online,
    submitting,
    lastTaskAction,
    onClose,
    onConfirm,
}: {
    target: TaskCloseConfirmTarget | null;
    online: boolean;
    submitting: boolean;
    lastTaskAction?: NonNullable<AgentState["workflow"]>["lastTaskAction"];
    onClose: () => void;
    onConfirm: (
        workspaceAction: WorkflowWorkspaceAction,
        expectedTreeId: string,
    ) => void | Promise<void>;
}) {
    const [workspaceAction, setWorkspaceAction] =
        useState<WorkflowWorkspaceAction>("keep");
    const [preview, setPreview] = useState<PreviewState | null>(null);
    const [submitError, setSubmitError] = useState("");
    const [localSubmitting, setLocalSubmitting] = useState(false);
    const reqSeqRef = useRef(0);
    const baseActionSeqRef = useRef(lastTaskAction?.seq ?? 0);

    const loadPreview = useCallback(
        (current: TaskCloseConfirmTarget) => {
            if (!current.baseCheckpointId) {
                setPreview(null);
                return;
            }
            const seq = ++reqSeqRef.current;
            setSubmitError("");
            if (!current.cloudProjectId) {
                setPreview({
                    loading: false,
                    error: "当前项目缺少关联目录，无法预览回滚影响",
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
                    error: "当前处于离线状态，恢复连接后请刷新预览",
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
                        current.cloudProjectId,
                        current.baseCheckpointId,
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
                    const skippedPaths = Array.isArray(payload.skipped_paths)
                        ? payload.skipped_paths
                        : [];
                    setPreview({
                        loading: false,
                        error: "",
                        restored: Math.max(
                            0,
                            Number(payload.restored_count ?? 0),
                        ),
                        deleted: Math.max(
                            0,
                            Number(payload.deleted_count ?? 0),
                        ),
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
                                : "读取回滚预览失败，请刷新重试",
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
        [online],
    );

    useEffect(() => {
        if (!target) {
            reqSeqRef.current += 1;
            setPreview(null);
            setSubmitError("");
            setLocalSubmitting(false);
            return;
        }
        baseActionSeqRef.current = lastTaskAction?.seq ?? 0;
        setWorkspaceAction(target.forceRollbackOnly ? "rollback" : "keep");
        setSubmitError("");
        setLocalSubmitting(false);
        loadPreview(target);
        return () => {
            reqSeqRef.current += 1;
        };
    }, [target, loadPreview]);

    useEffect(() => {
        if (!target || !localSubmitting || !lastTaskAction) return;
        if (lastTaskAction.seq <= baseActionSeqRef.current) return;
        baseActionSeqRef.current = lastTaskAction.seq;
        setLocalSubmitting(false);
        if (lastTaskAction.ok) {
            setSubmitError("");
            onClose();
        } else {
            setSubmitError(lastTaskAction.message || "操作失败，请刷新后重试");
        }
    }, [lastTaskAction, localSubmitting, onClose, target]);

    if (!target) return null;

    const busy = submitting || localSubmitting;
    const hasBase = Boolean(target.baseCheckpointId);
    const effectiveAction: WorkflowWorkspaceAction = target.forceRollbackOnly
        ? "rollback"
        : workspaceAction;
    const rollbackReady =
        effectiveAction === "keep" ||
        Boolean(
            preview &&
            !preview.loading &&
            !preview.error &&
            VALID_TREE_ID_RE.test(preview.treeId),
        );
    const canConfirm = online && !busy && (!hasBase || rollbackReady);

    const handleConfirm = async () => {
        if (!canConfirm) return;
        setLocalSubmitting(true);
        setSubmitError("");
        try {
            await onConfirm(
                effectiveAction,
                effectiveAction === "rollback" ? (preview?.treeId ?? "") : "",
            );
        } catch (err) {
            setLocalSubmitting(false);
            setSubmitError(err instanceof Error ? err.message : String(err));
        }
    };

    return (
        <Dialog
            isOpen
            width={560}
            purpose="form"
            data-workbench-close-confirm="true"
            onOpenChange={(open) => {
                if (!open && !busy) onClose();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title={target.title}
                        hasDivider
                        onOpenChange={(open) => {
                            if (!open && !busy) onClose();
                        }}
                    />
                }
                content={
                    <LayoutContent style={{ overscrollBehavior: "contain" }}>
                        <VStack gap={3} width="100%">
                            <Text>{target.description}</Text>

                            {submitError && (
                                <Banner
                                    status="error"
                                    title="操作未能完成"
                                    description={submitError}
                                    endContent={
                                        hasBase ? (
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
                                                onClick={() =>
                                                    loadPreview(target)
                                                }
                                            />
                                        ) : undefined
                                    }
                                />
                            )}

                            {hasBase && !target.forceRollbackOnly && (
                                <VStack gap={1.5} width="100%">
                                    <Text type="label" weight="semibold">
                                        工作区半成品代码处理方式（必选）
                                    </Text>
                                    <SegmentedControl
                                        label="工作区处理方式"
                                        value={workspaceAction}
                                        onChange={(val) => {
                                            if (
                                                val === "keep" ||
                                                val === "rollback"
                                            ) {
                                                setWorkspaceAction(val);
                                            }
                                        }}
                                    >
                                        <SegmentedControlItem
                                            value="keep"
                                            label="保留当前改动"
                                        />
                                        <SegmentedControlItem
                                            value="rollback"
                                            label="撤回到任务开始前"
                                        />
                                    </SegmentedControl>
                                    <Text type="supporting" color="secondary">
                                        {workspaceAction === "keep"
                                            ? "保留工作区中的现有文件修改，仅更新任务状态并清理基准快照引用。"
                                            : `把受控文件精确还原到基准快照（${target.baseCheckpointId}），回滚前服务端会自动校验当前工作区树一致。`}
                                    </Text>
                                </VStack>
                            )}

                            {hasBase && (
                                <VStack gap={2} width="100%">
                                    {preview?.loading ? (
                                        <HStack gap={2} vAlign="center">
                                            <Spinner
                                                size="sm"
                                                aria-label="正在计算受控文件预览"
                                            />
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                正在获取当前工作区树凭据与变更统计…
                                            </Text>
                                        </HStack>
                                    ) : preview?.error ? (
                                        <Banner
                                            status="warning"
                                            title="未能获取工作区预览"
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
                                                    onClick={() =>
                                                        loadPreview(target)
                                                    }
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
                                                    label={`将还原 ${preview.restored} 个受控文件`}
                                                />
                                                <Badge
                                                    variant="error"
                                                    label={`将移除 ${preview.deleted} 个新增受控文件`}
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
                                                    onClick={() =>
                                                        loadPreview(target)
                                                    }
                                                />
                                            </HStack>
                                            {preview.truncated && (
                                                <Banner
                                                    status="warning"
                                                    title="变更文件列表已截断"
                                                    description="受控改动文件超过 500 项，上方统计为完整文件数量。"
                                                />
                                            )}
                                            {(preview.skippedTotal > 0 ||
                                                preview.skippedPaths.length >
                                                    0) && (
                                                <Card
                                                    variant="muted"
                                                    padding={3}
                                                    width="100%"
                                                >
                                                    <VStack
                                                        gap={1}
                                                        width="100%"
                                                    >
                                                        <Text
                                                            type="supporting"
                                                            weight="semibold"
                                                        >
                                                            {`以下 ${preview.skippedTotal} 处路径未纳入快照（回滚将保持原样）：`}
                                                        </Text>
                                                        {preview.skippedPaths
                                                            .slice(0, 8)
                                                            .map((item) => (
                                                                <Text
                                                                    key={
                                                                        item.path
                                                                    }
                                                                    type="supporting"
                                                                    color="secondary"
                                                                >
                                                                    {`• ${item.path}（${formatSkippedReasonLabel(item.reason)}）`}
                                                                </Text>
                                                            ))}
                                                        {(preview.skippedTruncated ||
                                                            preview.skippedPaths
                                                                .length >
                                                                8) && (
                                                            <Text
                                                                type="supporting"
                                                                color="secondary"
                                                            >
                                                                {`… 其余 ${Math.max(0, preview.skippedTotal - Math.min(8, preview.skippedPaths.length))} 处已省略`}
                                                            </Text>
                                                        )}
                                                    </VStack>
                                                </Card>
                                            )}
                                        </VStack>
                                    ) : null}
                                </VStack>
                            )}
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
                                onClick={onClose}
                            />
                            <Button
                                label={
                                    busy
                                        ? "正在提交…"
                                        : effectiveAction === "rollback"
                                          ? "确认并回滚代码"
                                          : "确认执行"
                                }
                                variant={
                                    effectiveAction === "rollback"
                                        ? "destructive"
                                        : "primary"
                                }
                                isLoading={busy}
                                isDisabled={!canConfirm}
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
