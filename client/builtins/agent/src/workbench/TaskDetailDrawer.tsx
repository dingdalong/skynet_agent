import { useEffect, useMemo, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    Divider,
    Drawer,
    DrawerHeader,
    EmptyState,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    SegmentedControl,
    SegmentedControlItem,
    Text,
    TextArea,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowTopRightOnSquareIcon,
    CheckCircleIcon,
    DocumentTextIcon,
    ExclamationTriangleIcon,
    PauseIcon,
    PlayIcon,
    ScissorsIcon,
    TrashIcon,
} from "@heroicons/react/24/outline";
import {
    isWorkflowRequestPending,
    kernelDisplayName,
    workflowTaskRuns,
} from "@skynet/agent-client/selectors";
import type {
    AgentState,
    WorkflowMilestone,
    WorkflowProject,
    WorkflowRecoverAction,
    WorkflowTask,
} from "@skynet/agent-client/types";
import type { Send } from "../Composer";
import { ProjectChanges } from "../ProjectChanges";
import { formatFileMtime } from "../format";
import {
    hasUnconfirmedActiveExec,
    isImplementEntered,
    legalRecoveryOptions,
    workflowBlockedReasonLabel,
    workflowRoleMeta,
    workflowStageLabel,
    workflowTaskStatusMeta,
} from "./workbenchHelpers";

type DetailTab = "overview" | "timeline" | "diff";

export function TaskDetailDrawer({
    isOpen,
    state,
    project,
    task,
    milestones,
    online,
    filesRefreshKey,
    onSend,
    onClose,
    onOpenSession,
    onRequestSplit,
    onRequestDrop,
    onRequestRollbackRedo,
}: {
    isOpen: boolean;
    state: AgentState;
    project: WorkflowProject | null;
    task: WorkflowTask | null;
    milestones: readonly WorkflowMilestone[];
    online: boolean;
    filesRefreshKey: number;
    onSend: Send;
    onClose: () => void;
    onOpenSession: (sessionId: string) => void;
    onRequestSplit: (task: WorkflowTask) => void;
    onRequestDrop: (task: WorkflowTask) => void;
    onRequestRollbackRedo: (task: WorkflowTask, note: string) => void;
}) {
    const [tab, setTab] = useState<DetailTab>("overview");
    const [actionNote, setActionNote] = useState("");
    const [editingPlan, setEditingPlan] = useState(false);
    const [planDraft, setPlanDraft] = useState("");

    useEffect(() => {
        if (!task) return;
        setPlanDraft(task.plan_content || "");
        setEditingPlan(false);
        setActionNote("");
        if (task.status === "awaiting_acceptance" && task.base_checkpoint_id) {
            setTab("diff");
        } else {
            setTab("overview");
        }
    }, [task?.id]);

    useEffect(() => {
        if (!editingPlan && task) {
            setPlanDraft(task.plan_content || "");
        }
    }, [task?.plan_content, editingPlan]);

    const runs = useMemo(
        () => workflowTaskRuns(state, task?.id),
        [state, task?.id],
    );

    const milestoneTitle = useMemo(() => {
        if (!task?.milestone_id) return "";
        return (
            milestones.find((m) => m.id === task.milestone_id)?.title ??
            task.milestone_id
        );
    }, [milestones, task?.milestone_id]);

    if (!isOpen || !task || !project) return null;

    const statusMeta = workflowTaskStatusMeta(task.status);
    const busy = isWorkflowRequestPending(state, "AgentWorkflowTask", task.id);
    const isTerminal =
        task.status === "done" ||
        task.status === "split" ||
        task.status === "dropped";
    const isArchived = project.status === "archived";
    const hasActiveExec = Boolean(task.active_exec?.exec_id);
    const unconfirmedActiveExec = hasUnconfirmedActiveExec(task);
    const recoveryOptions = legalRecoveryOptions(task);

    const canRequestChange =
        !isTerminal &&
        !isArchived &&
        (task.status === "running" ||
            task.status === "cooling_down" ||
            task.status === "pending_start" ||
            (task.status === "paused" && isImplementEntered(task)));

    const handleRecover = (
        action: WorkflowRecoverAction,
        needsConfirm?: boolean,
    ) => {
        if (needsConfirm) {
            onRequestRollbackRedo(task, actionNote.trim());
            return;
        }
        void onSend("workflow.task.recoverNeedsHuman", {
            task_id: task.id,
            action,
            note: actionNote.trim(),
        });
        setActionNote("");
    };

    return (
        <Drawer
            isOpen
            onOpenChange={(open) => {
                if (!open) onClose();
            }}
            side="end"
            width={680}
            label={`任务详情：${task.title}`}
            data-workbench-task-drawer="true"
        >
            <Layout
                header={
                    <DrawerHeader
                        title={task.title}
                        subtitle={`${workflowStageLabel(task.stage)} · 第 ${task.round || 1} 轮 · 方案 v${task.plan_version || 1} · r${task.revision || 1}`}
                        hasDivider
                        onOpenChange={(open) => {
                            if (!open) onClose();
                        }}
                    />
                }
                content={
                    <LayoutContent style={{ overscrollBehavior: "contain" }}>
                        <VStack gap={3} width="100%">
                            <HStack
                                gap={1.5}
                                wrap="wrap"
                                vAlign="center"
                                width="100%"
                            >
                                <Badge
                                    variant={statusMeta.variant}
                                    label={statusMeta.label}
                                />
                                <Badge
                                    variant="neutral"
                                    label={
                                        task.flow_mode === "fast_track"
                                            ? "快车道"
                                            : "标准流"
                                    }
                                />
                                {milestoneTitle && (
                                    <Badge
                                        variant="info"
                                        label={`里程碑：${milestoneTitle}`}
                                    />
                                )}
                                {task.base_checkpoint_id && (
                                    <Badge
                                        variant="neutral"
                                        label={`基线：${task.base_checkpoint_id}`}
                                    />
                                )}
                                {hasActiveExec && !unconfirmedActiveExec && (
                                    <Badge
                                        variant="info"
                                        label="独占编码沙盒运行中"
                                    />
                                )}
                            </HStack>

                            {unconfirmedActiveExec && task.active_exec && (
                                <Banner
                                    status="error"
                                    title="存在未确认退出的独占沙盒"
                                    description={`执行 ${task.active_exec.exec_id}（状态：${task.active_exec.state}，Pod：${task.active_exec.pod_name || "未记录"}）尚未确认彻底销毁。必须先核查并确认销毁，方可继续编码、回滚或删除项目。`}
                                    endContent={
                                        <Button
                                            label="核查并销毁旧沙盒"
                                            size="sm"
                                            variant="destructive"
                                            isDisabled={!online || busy}
                                            onClick={() =>
                                                void onSend(
                                                    "workflow.task.retryDestroy",
                                                    { task_id: task.id },
                                                )
                                            }
                                        />
                                    }
                                />
                            )}

                            {task.status === "paused" &&
                                Boolean(task.base_checkpoint_id) && (
                                    <Banner
                                        status="warning"
                                        title="已开工任务暂停中（保持项目串行占用）"
                                        description="该任务已经修改过工作区并记录了起始基线，系统不会在此时自动拉起下一条任务。你可以恢复继续、拆分或作废（显式选择保留或回滚代码）。"
                                    />
                                )}

                            {task.status === "needs_human" && (
                                <Card
                                    variant="muted"
                                    padding={3}
                                    width="100%"
                                    data-workbench-needs-human="true"
                                >
                                    <VStack gap={2} width="100%">
                                        <HStack gap={1.5} vAlign="center">
                                            <Icon
                                                icon={ExclamationTriangleIcon}
                                                size="sm"
                                                color="error"
                                            />
                                            <Text weight="semibold">
                                                {workflowBlockedReasonLabel(
                                                    task.blocked_reason,
                                                )}
                                            </Text>
                                        </HStack>
                                        {!unconfirmedActiveExec &&
                                            recoveryOptions.length > 0 && (
                                                <>
                                                    <TextArea
                                                        label="处理意见 / 返工说明（可选）"
                                                        placeholder="填写给下一轮的补充要求或原因说明…"
                                                        rows={2}
                                                        isDisabled={
                                                            !online ||
                                                            busy ||
                                                            isArchived
                                                        }
                                                        value={actionNote}
                                                        onChange={setActionNote}
                                                    />
                                                    <HStack
                                                        gap={1.5}
                                                        wrap="wrap"
                                                        vAlign="center"
                                                    >
                                                        {recoveryOptions.map(
                                                            (opt) => (
                                                                <Button
                                                                    key={
                                                                        opt.action
                                                                    }
                                                                    label={
                                                                        opt.label
                                                                    }
                                                                    size="sm"
                                                                    variant={
                                                                        opt.variant
                                                                    }
                                                                    isDisabled={
                                                                        !online ||
                                                                        busy ||
                                                                        isArchived
                                                                    }
                                                                    onClick={() =>
                                                                        handleRecover(
                                                                            opt.action,
                                                                            opt.needsRollbackConfirm,
                                                                        )
                                                                    }
                                                                />
                                                            ),
                                                        )}
                                                    </HStack>
                                                </>
                                            )}
                                    </VStack>
                                </Card>
                            )}

                            {!isTerminal && !isArchived && (
                                <HStack
                                    gap={1.5}
                                    wrap="wrap"
                                    vAlign="center"
                                    width="100%"
                                >
                                    {(task.status === "draft" ||
                                        task.status === "pending_approval") && (
                                        <>
                                            <Button
                                                data-workbench-approve-standard="true"
                                                label="批准（标准流）"
                                                size="sm"
                                                variant="primary"
                                                isDisabled={
                                                    !online ||
                                                    busy ||
                                                    project.status !== "active"
                                                }
                                                onClick={() =>
                                                    void onSend(
                                                        "workflow.task.approve",
                                                        {
                                                            task_id: task.id,
                                                            flow_mode:
                                                                "standard",
                                                        },
                                                    )
                                                }
                                            />
                                            <Button
                                                data-workbench-approve-fast="true"
                                                label="批准（快车道）"
                                                size="sm"
                                                variant="secondary"
                                                isDisabled={
                                                    !online ||
                                                    busy ||
                                                    project.status !== "active"
                                                }
                                                onClick={() =>
                                                    void onSend(
                                                        "workflow.task.approve",
                                                        {
                                                            task_id: task.id,
                                                            flow_mode:
                                                                "fast_track",
                                                        },
                                                    )
                                                }
                                            />
                                        </>
                                    )}
                                    {task.status === "pending_start" && (
                                        <Button
                                            data-workbench-confirm-start="true"
                                            label="确认开工"
                                            size="sm"
                                            variant="primary"
                                            icon={
                                                <Icon
                                                    icon={PlayIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={!online || busy}
                                            onClick={() =>
                                                void onSend(
                                                    "workflow.task.confirmStart",
                                                    { task_id: task.id },
                                                )
                                            }
                                        />
                                    )}
                                    {(task.status === "queued" ||
                                        task.status === "running" ||
                                        task.status === "cooling_down" ||
                                        task.status === "pending_start") && (
                                        <Button
                                            data-workbench-pause-task="true"
                                            label="暂停"
                                            size="sm"
                                            variant="secondary"
                                            icon={
                                                <Icon
                                                    icon={PauseIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={!online || busy}
                                            onClick={() =>
                                                void onSend(
                                                    "workflow.task.pause",
                                                    { task_id: task.id },
                                                )
                                            }
                                        />
                                    )}
                                    {task.status === "paused" && (
                                        <Button
                                            data-workbench-resume-task="true"
                                            label="恢复"
                                            size="sm"
                                            variant="primary"
                                            icon={
                                                <Icon
                                                    icon={PlayIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={
                                                !online || busy || hasActiveExec
                                            }
                                            onClick={() =>
                                                void onSend(
                                                    "workflow.task.resume",
                                                    { task_id: task.id },
                                                )
                                            }
                                        />
                                    )}
                                    {task.status === "awaiting_acceptance" && (
                                        <Button
                                            data-workbench-accept-task="true"
                                            label="验收通过"
                                            size="sm"
                                            variant="primary"
                                            icon={
                                                <Icon
                                                    icon={CheckCircleIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={!online || busy}
                                            onClick={() =>
                                                void onSend(
                                                    "workflow.task.accept",
                                                    { task_id: task.id },
                                                )
                                            }
                                        />
                                    )}
                                    <Button
                                        data-workbench-split-task="true"
                                        label="拆分任务"
                                        size="sm"
                                        variant="secondary"
                                        icon={
                                            <Icon
                                                icon={ScissorsIcon}
                                                size="sm"
                                            />
                                        }
                                        isDisabled={
                                            !online ||
                                            busy ||
                                            hasActiveExec ||
                                            task.status === "running" ||
                                            task.status === "cooling_down"
                                        }
                                        onClick={() => onRequestSplit(task)}
                                    />
                                    <Button
                                        data-workbench-drop-task="true"
                                        label="作废任务"
                                        size="sm"
                                        variant="ghost"
                                        icon={
                                            <Icon icon={TrashIcon} size="sm" />
                                        }
                                        isDisabled={
                                            !online ||
                                            busy ||
                                            hasActiveExec ||
                                            task.status === "running" ||
                                            task.status === "cooling_down"
                                        }
                                        onClick={() => onRequestDrop(task)}
                                    />
                                </HStack>
                            )}

                            {(task.status === "awaiting_acceptance" ||
                                canRequestChange) &&
                                task.status !== "needs_human" && (
                                    <Card
                                        variant="muted"
                                        padding={3}
                                        width="100%"
                                    >
                                        <VStack gap={2} width="100%">
                                            <TextArea
                                                label={
                                                    task.status ===
                                                    "awaiting_acceptance"
                                                        ? "验收打回返工说明"
                                                        : "在途需求变更说明"
                                                }
                                                placeholder={
                                                    task.status ===
                                                    "awaiting_acceptance"
                                                        ? "写明哪里未达预期；打回后会保留原基线重入编码…"
                                                        : "提交后将停止当前编码并转入需人工处理，保留原基线…"
                                                }
                                                rows={2}
                                                isDisabled={!online || busy}
                                                value={actionNote}
                                                onChange={setActionNote}
                                            />
                                            <HStack hAlign="end" width="100%">
                                                {task.status ===
                                                "awaiting_acceptance" ? (
                                                    <Button
                                                        data-workbench-reject-acceptance="true"
                                                        label="打回返工（保留原基线）"
                                                        size="sm"
                                                        variant="destructive"
                                                        isDisabled={
                                                            !online ||
                                                            busy ||
                                                            !actionNote.trim()
                                                        }
                                                        onClick={() => {
                                                            void onSend(
                                                                "workflow.task.rejectAcceptance",
                                                                {
                                                                    task_id:
                                                                        task.id,
                                                                    note: actionNote.trim(),
                                                                },
                                                            );
                                                            setActionNote("");
                                                        }}
                                                    />
                                                ) : (
                                                    <Button
                                                        data-workbench-request-change="true"
                                                        label="提交在途变更"
                                                        size="sm"
                                                        variant="secondary"
                                                        isDisabled={
                                                            !online ||
                                                            busy ||
                                                            !actionNote.trim()
                                                        }
                                                        onClick={() => {
                                                            void onSend(
                                                                "workflow.task.requestChange",
                                                                {
                                                                    task_id:
                                                                        task.id,
                                                                    note: actionNote.trim(),
                                                                },
                                                            );
                                                            setActionNote("");
                                                        }}
                                                    />
                                                )}
                                            </HStack>
                                        </VStack>
                                    </Card>
                                )}

                            <Divider />

                            <SegmentedControl
                                label="任务详情视图"
                                value={tab}
                                onChange={(val) => {
                                    if (
                                        val === "overview" ||
                                        val === "timeline" ||
                                        val === "diff"
                                    ) {
                                        setTab(val);
                                    }
                                }}
                            >
                                <SegmentedControlItem
                                    value="overview"
                                    label="概览与方案"
                                />
                                <SegmentedControlItem
                                    value="timeline"
                                    label={`审稿与执行 (${runs.length})`}
                                />
                                <SegmentedControlItem
                                    value="diff"
                                    label="验收 Diff"
                                />
                            </SegmentedControl>

                            {tab === "overview" && (
                                <VStack gap={3} width="100%">
                                    {task.description && (
                                        <Card
                                            variant="default"
                                            padding={3}
                                            width="100%"
                                        >
                                            <VStack gap={1} width="100%">
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    weight="semibold"
                                                >
                                                    任务描述
                                                </Text>
                                                <Text>{task.description}</Text>
                                            </VStack>
                                        </Card>
                                    )}

                                    {task.acceptance_criteria && (
                                        <Card
                                            variant="default"
                                            padding={3}
                                            width="100%"
                                        >
                                            <VStack gap={1} width="100%">
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    weight="semibold"
                                                >
                                                    验收标准
                                                </Text>
                                                <Text>
                                                    {task.acceptance_criteria}
                                                </Text>
                                            </VStack>
                                        </Card>
                                    )}

                                    <Card
                                        variant="default"
                                        padding={3}
                                        width="100%"
                                    >
                                        <VStack gap={2} width="100%">
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                width="100%"
                                            >
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    weight="semibold"
                                                >
                                                    {`实施方案正文（DB 真源 · v${task.plan_version || 1}）`}
                                                </Text>
                                                {!isTerminal &&
                                                    !isArchived &&
                                                    !editingPlan && (
                                                        <Button
                                                            label="编辑方案"
                                                            size="sm"
                                                            variant="ghost"
                                                            isDisabled={
                                                                !online ||
                                                                busy ||
                                                                hasActiveExec ||
                                                                task.status ===
                                                                    "running" ||
                                                                task.status ===
                                                                    "cooling_down"
                                                            }
                                                            onClick={() =>
                                                                setEditingPlan(
                                                                    true,
                                                                )
                                                            }
                                                        />
                                                    )}
                                            </HStack>
                                            {editingPlan ? (
                                                <VStack gap={2} width="100%">
                                                    <TextArea
                                                        label="编辑实施方案"
                                                        isLabelHidden
                                                        rows={10}
                                                        value={planDraft}
                                                        onChange={setPlanDraft}
                                                    />
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        保存修改后的方案将递增方案版本号（plan_version），旧版审稿结论会自动失效。
                                                    </Text>
                                                    <HStack
                                                        hAlign="end"
                                                        gap={1.5}
                                                        width="100%"
                                                    >
                                                        <Button
                                                            label="取消"
                                                            size="sm"
                                                            variant="secondary"
                                                            onClick={() => {
                                                                setPlanDraft(
                                                                    task.plan_content ||
                                                                        "",
                                                                );
                                                                setEditingPlan(
                                                                    false,
                                                                );
                                                            }}
                                                        />
                                                        <Button
                                                            label="保存方案"
                                                            size="sm"
                                                            variant="primary"
                                                            isDisabled={
                                                                !online || busy
                                                            }
                                                            onClick={() => {
                                                                void onSend(
                                                                    "workflow.task.update",
                                                                    {
                                                                        task_id:
                                                                            task.id,
                                                                        plan_content:
                                                                            planDraft,
                                                                        expected_revision:
                                                                            task.revision,
                                                                    },
                                                                );
                                                                setEditingPlan(
                                                                    false,
                                                                );
                                                            }}
                                                        />
                                                    </HStack>
                                                </VStack>
                                            ) : task.plan_content ? (
                                                <Text
                                                    data-selectable="true"
                                                    style={{
                                                        whiteSpace: "pre-wrap",
                                                        overflowWrap:
                                                            "anywhere",
                                                    }}
                                                >
                                                    {task.plan_content}
                                                </Text>
                                            ) : (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    尚未生成实施方案正文。
                                                </Text>
                                            )}
                                        </VStack>
                                    </Card>

                                    {task.review_summary && (
                                        <Card
                                            variant="muted"
                                            padding={3}
                                            width="100%"
                                        >
                                            <VStack gap={1} width="100%">
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    weight="semibold"
                                                >
                                                    最新审稿摘要
                                                </Text>
                                                <Text>
                                                    {task.review_summary}
                                                </Text>
                                            </VStack>
                                        </Card>
                                    )}

                                    {task.change_notes &&
                                        task.change_notes.length > 0 && (
                                            <Card
                                                variant="default"
                                                padding={3}
                                                width="100%"
                                            >
                                                <VStack gap={1.5} width="100%">
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        weight="semibold"
                                                    >
                                                        变更与返工记录
                                                    </Text>
                                                    {task.change_notes.map(
                                                        (entry, idx) => (
                                                            <Text
                                                                key={`${entry.created_at}-${idx}`}
                                                                type="supporting"
                                                            >
                                                                {`• [${entry.source || "user"}] ${entry.note}`}
                                                            </Text>
                                                        ),
                                                    )}
                                                </VStack>
                                            </Card>
                                        )}

                                    {task.stage_sessions &&
                                        task.stage_sessions.length > 0 && (
                                            <Card
                                                variant="default"
                                                padding={3}
                                                width="100%"
                                            >
                                                <VStack gap={2} width="100%">
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        weight="semibold"
                                                    >
                                                        阶段实时会话穿透
                                                    </Text>
                                                    <HStack
                                                        gap={1.5}
                                                        wrap="wrap"
                                                        vAlign="center"
                                                    >
                                                        {task.stage_sessions.map(
                                                            (entry) => (
                                                                <Button
                                                                    key={`${entry.stage}:${entry.session_id}`}
                                                                    label={`查看 ${workflowStageLabel(entry.stage)}`}
                                                                    size="sm"
                                                                    variant="secondary"
                                                                    icon={
                                                                        <Icon
                                                                            icon={
                                                                                ArrowTopRightOnSquareIcon
                                                                            }
                                                                            size="sm"
                                                                        />
                                                                    }
                                                                    onClick={() =>
                                                                        onOpenSession(
                                                                            entry.session_id,
                                                                        )
                                                                    }
                                                                />
                                                            ),
                                                        )}
                                                    </HStack>
                                                </VStack>
                                            </Card>
                                        )}
                                </VStack>
                            )}

                            {tab === "timeline" && (
                                <VStack gap={2} width="100%">
                                    {runs.length === 0 ? (
                                        <EmptyState
                                            isCompact
                                            icon={
                                                <Icon
                                                    icon={DocumentTextIcon}
                                                    size="lg"
                                                />
                                            }
                                            title="暂无审稿与执行记录"
                                            description="任务进入编排流水线后，每一步起草、互审、终审与编码记录将实时展示在此。"
                                        />
                                    ) : (
                                        runs.map((run) => (
                                            <Card
                                                key={run.id}
                                                variant="default"
                                                padding={3}
                                                width="100%"
                                                data-workbench-run-id={run.id}
                                            >
                                                <VStack gap={1.5} width="100%">
                                                    <HStack
                                                        hAlign="between"
                                                        vAlign="center"
                                                        gap={2}
                                                        wrap="wrap"
                                                        width="100%"
                                                    >
                                                        <HStack
                                                            gap={1}
                                                            vAlign="center"
                                                            wrap="wrap"
                                                        >
                                                            <Text weight="semibold">
                                                                {`${workflowStageLabel(run.stage)} · ${workflowRoleMeta(run.role).label}`}
                                                            </Text>
                                                            <Badge
                                                                variant="neutral"
                                                                label={`${kernelDisplayName(run.kernel_type, state.kernels)}${run.model_id ? ` / ${run.model_id}` : ""}`}
                                                            />
                                                            <Badge
                                                                variant={
                                                                    run.status ===
                                                                    "completed"
                                                                        ? "success"
                                                                        : run.status ===
                                                                            "running"
                                                                          ? "info"
                                                                          : "error"
                                                                }
                                                                label={
                                                                    run.verdict
                                                                        ? `${run.status} · ${run.verdict}`
                                                                        : run.status
                                                                }
                                                            />
                                                            <Badge
                                                                variant="neutral"
                                                                label={`v${run.plan_version || 1} R${run.round || 1}`}
                                                            />
                                                        </HStack>
                                                        {run.session_id && (
                                                            <Button
                                                                label="穿透会话"
                                                                size="sm"
                                                                variant="ghost"
                                                                icon={
                                                                    <Icon
                                                                        icon={
                                                                            ArrowTopRightOnSquareIcon
                                                                        }
                                                                        size="sm"
                                                                    />
                                                                }
                                                                onClick={() =>
                                                                    onOpenSession(
                                                                        run.session_id,
                                                                    )
                                                                }
                                                            />
                                                        )}
                                                    </HStack>
                                                    {run.summary && (
                                                        <Text>
                                                            {run.summary}
                                                        </Text>
                                                    )}
                                                    {run.blocking_issues &&
                                                        run.blocking_issues
                                                            .length > 0 && (
                                                            <VStack
                                                                gap={0.5}
                                                                width="100%"
                                                            >
                                                                <Text
                                                                    type="supporting"
                                                                    weight="semibold"
                                                                    color="primary"
                                                                >
                                                                    阻断问题：
                                                                </Text>
                                                                {run.blocking_issues.map(
                                                                    (
                                                                        issue,
                                                                        idx,
                                                                    ) => (
                                                                        <Text
                                                                            key={
                                                                                idx
                                                                            }
                                                                            type="supporting"
                                                                            color="secondary"
                                                                        >
                                                                            {`• ${issue}`}
                                                                        </Text>
                                                                    ),
                                                                )}
                                                            </VStack>
                                                        )}
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        {`开始：${formatFileMtime(Math.floor((run.started_at || 0) / 1000))}${run.finished_at ? ` · 结束：${formatFileMtime(Math.floor(run.finished_at / 1000))}` : ""}${run.result_committed ? " · 已提交确认" : ""}`}
                                                    </Text>
                                                </VStack>
                                            </Card>
                                        ))
                                    )}
                                </VStack>
                            )}

                            {tab === "diff" && (
                                <VStack gap={2} width="100%">
                                    {task.base_checkpoint_id ? (
                                        <ProjectChanges
                                            projectId={project.cloud_project_id}
                                            online={online}
                                            fixedBaseCheckpointId={
                                                task.base_checkpoint_id
                                            }
                                            refreshKey={filesRefreshKey}
                                        />
                                    ) : (
                                        <EmptyState
                                            isCompact
                                            icon={
                                                <Icon
                                                    icon={DocumentTextIcon}
                                                    size="lg"
                                                />
                                            }
                                            title="尚未产生代码改动基线"
                                            description="任务进入编码阶段后会自动锁定专属基准快照（wf-*-base），届时可在此逐文件核对本任务的全部受控代码 Diff。"
                                        />
                                    )}
                                </VStack>
                            )}
                        </VStack>
                    </LayoutContent>
                }
            />
        </Drawer>
    );
}
