import { useEffect, useMemo, useState, type FormEvent } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    Center,
    CheckboxInput,
    Dialog,
    DialogHeader,
    EmptyState,
    HStack,
    Heading,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    LayoutHeader,
    ScrollableArea,
    Selector,
    Spinner,
    Text,
    TextArea,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowDownIcon,
    ArrowPathIcon,
    ArrowUpIcon,
    ChatBubbleLeftRightIcon,
    Cog6ToothIcon,
    DocumentTextIcon,
    FolderIcon,
    PlusIcon,
    RectangleStackIcon,
} from "@heroicons/react/24/outline";
import {
    isWorkflowProjectOccupied,
    isWorkflowRequestPending,
    selectedWorkflowProject,
    workflowProjectMilestones,
    workflowProjectPendingProposals,
    workflowProjectTasks,
} from "@skynet/agent-client/selectors";
import type {
    AgentState,
    WorkflowProposal,
    WorkflowTask,
    WorkflowWorkspaceAction,
} from "@skynet/agent-client/types";
import type { Send } from "../Composer";
import { ChangeProposalsBanner } from "./ChangeProposalsBanner";
import { ProjectProposalView } from "./ProjectProposalView";
import { RoleConfigDialog } from "./RoleConfigDialog";
import {
    TaskCloseConfirmDialog,
    type TaskCloseConfirmTarget,
} from "./TaskCloseConfirmDialog";
import { TaskDetailDrawer } from "./TaskDetailDrawer";
import {
    WORKBENCH_KANBAN_COLUMNS,
    taskKanbanColumnId,
    workflowProjectStatusMeta,
    workflowStageLabel,
    workflowTaskStatusMeta,
} from "./workbenchHelpers";

interface PendingCloseOperation {
    readonly confirmTarget: TaskCloseConfirmTarget;
    readonly execute: (
        workspaceAction: WorkflowWorkspaceAction,
        expectedTreeId: string,
    ) => void | Promise<void>;
}

export function WorkbenchView({
    state,
    send,
    online,
    wide,
    filesRefreshKey,
    onOpenSession,
    onOpenProjectFiles,
    onOpenCliAuth,
}: {
    state: AgentState;
    send: Send;
    online: boolean;
    wide: boolean;
    filesRefreshKey: number;
    onOpenSession: (sessionId: string, projectId: string) => void;
    onOpenProjectFiles: (projectId: string, projectName: string) => void;
    onOpenCliAuth: () => void;
}) {
    const wf = state.workflow;
    const projects = wf?.projects ?? [];
    const currentProject = selectedWorkflowProject(state);
    const milestones = useMemo(
        () => workflowProjectMilestones(state, currentProject?.id),
        [state, currentProject?.id],
    );
    const tasks = useMemo(
        () => workflowProjectTasks(state, currentProject?.id),
        [state, currentProject?.id],
    );
    const pendingProposals = useMemo(
        () => workflowProjectPendingProposals(state, currentProject?.id),
        [state, currentProject?.id],
    );
    const occupied = isWorkflowProjectOccupied(state, currentProject?.id);

    const [selectedMilestoneId, setSelectedMilestoneId] = useState("all");
    const [showProposalView, setShowProposalView] = useState(false);
    const [roleDialogOpen, setRoleDialogOpen] = useState(false);
    const [selectedTaskId, setSelectedTaskId] = useState<string | null>(null);

    // 新建工作台项目对话框
    const [createProjectOpen, setCreateProjectOpen] = useState(false);
    const [newProjectName, setNewProjectName] = useState("");
    const [newProjectDoc, setNewProjectDoc] = useState("");
    const [newProjectConfirmImpl, setNewProjectConfirmImpl] = useState(true);
    const [newProjectErr, setNewProjectErr] = useState("");

    // 新建里程碑对话框
    const [createMilestoneOpen, setCreateMilestoneOpen] = useState(false);
    const [newMsTitle, setNewMsTitle] = useState("");
    const [newMsGoal, setNewMsGoal] = useState("");

    // 新建任务对话框
    const [createTaskOpen, setCreateTaskOpen] = useState(false);
    const [newTaskTitle, setNewTaskTitle] = useState("");
    const [newTaskDesc, setNewTaskDesc] = useState("");
    const [newTaskCriteria, setNewTaskCriteria] = useState("");
    const [newTaskMilestoneId, setNewTaskMilestoneId] = useState("");
    const [newTaskFlowMode, setNewTaskFlowMode] = useState<
        "standard" | "fast_track"
    >("standard");

    // 拆分任务草稿对话框
    const [splitDraftTask, setSplitDraftTask] = useState<WorkflowTask | null>(
        null,
    );
    const [splitSubTitles, setSplitSubTitles] = useState<string[]>(["", ""]);
    const [splitDraftErr, setSplitDraftErr] = useState("");

    // 统一代码处理确认框（已开工拆分 / 作废 / 批准拆分提案 / 回滚重做）
    const [pendingCloseOp, setPendingCloseOp] =
        useState<PendingCloseOperation | null>(null);

    useEffect(() => {
        if (!online) return;
        if (!wf || wf.status === "idle") {
            void send("workflow.projects.load");
        }
    }, [online, wf?.status, send]);

    useEffect(() => {
        setSelectedMilestoneId("all");
        setShowProposalView(false);
        setSelectedTaskId(null);
    }, [currentProject?.id]);

    const selectedTask = useMemo(
        () =>
            selectedTaskId
                ? (tasks.find((item) => item.id === selectedTaskId) ?? null)
                : null,
        [tasks, selectedTaskId],
    );

    const visibleTasks = useMemo(() => {
        if (selectedMilestoneId === "all") return tasks;
        if (selectedMilestoneId === "unassigned") {
            return tasks.filter((t) => !t.milestone_id);
        }
        return tasks.filter((t) => t.milestone_id === selectedMilestoneId);
    }, [tasks, selectedMilestoneId]);

    const tasksByColumn = useMemo(() => {
        const grouped = new Map<string, WorkflowTask[]>();
        for (const col of WORKBENCH_KANBAN_COLUMNS) {
            grouped.set(col.id, []);
        }
        for (const task of visibleTasks) {
            const colId = taskKanbanColumnId(task);
            grouped.get(colId)?.push(task);
        }
        return grouped;
    }, [visibleTasks]);

    const milestoneMap = useMemo(
        () => new Map(milestones.map((m) => [m.id, m])),
        [milestones],
    );

    const loadingList = wf?.status === "loading";
    const loadingDetail = Boolean(
        currentProject && wf?.loadingProjectId === currentProject.id,
    );
    const workflowBusy = isWorkflowRequestPending(state, "AgentWorkflow");

    const handleCreateProjectSubmit = (event: FormEvent) => {
        event.preventDefault();
        const trimmed = newProjectName.trim();
        if (!trimmed) {
            setNewProjectErr("请输入工作台项目名称");
            return;
        }
        setNewProjectErr("");
        setCreateProjectOpen(false);
        void send("workflow.project.create", {
            name: trimmed,
            proposal_doc: newProjectDoc,
            confirm_before_implement: newProjectConfirmImpl,
        });
        setNewProjectName("");
        setNewProjectDoc("");
    };

    const handleCreateMilestoneSubmit = (event: FormEvent) => {
        event.preventDefault();
        if (!currentProject) return;
        const trimmed = newMsTitle.trim();
        if (!trimmed) return;
        setCreateMilestoneOpen(false);
        void send("workflow.milestone.create", {
            project_id: currentProject.id,
            title: trimmed,
            goal: newMsGoal.trim(),
            order: milestones.length + 1,
        });
        setNewMsTitle("");
        setNewMsGoal("");
    };

    const handleCreateTaskSubmit = (event: FormEvent) => {
        event.preventDefault();
        if (!currentProject) return;
        const trimmed = newTaskTitle.trim();
        if (!trimmed) return;
        setCreateTaskOpen(false);
        void send("workflow.task.create", {
            project_id: currentProject.id,
            milestone_id: newTaskMilestoneId,
            title: trimmed,
            description: newTaskDesc.trim(),
            acceptance_criteria: newTaskCriteria.trim(),
            flow_mode: newTaskFlowMode,
            order: tasks.length + 1,
        });
        setNewTaskTitle("");
        setNewTaskDesc("");
        setNewTaskCriteria("");
    };

    const handleApproveProposal = (
        proposal: WorkflowProposal,
        targetTask?: WorkflowTask,
    ) => {
        if (!currentProject) return;
        if (proposal.kind === "split_task" && targetTask?.base_checkpoint_id) {
            setPendingCloseOp({
                confirmTarget: {
                    kind: "approve_split_proposal",
                    title: `批准拆分提案：${targetTask.title}`,
                    description:
                        "该任务已开工并修改过工作区代码。请选择如何处理现有半成品代码，再批准拆分提案。",
                    cloudProjectId: currentProject.cloud_project_id,
                    baseCheckpointId: targetTask.base_checkpoint_id,
                },
                execute: (workspaceAction, expectedTreeId) =>
                    send("workflow.proposal.approve", {
                        proposal_id: proposal.id,
                        workspace_action: workspaceAction,
                        expected_tree_id: expectedTreeId,
                    }),
            });
            return;
        }
        void send("workflow.proposal.approve", { proposal_id: proposal.id });
    };

    const handleRequestDrop = (task: WorkflowTask) => {
        if (!currentProject) return;
        if (task.base_checkpoint_id) {
            setPendingCloseOp({
                confirmTarget: {
                    kind: "drop_task",
                    title: `作废已开工任务：${task.title}`,
                    description:
                        "该任务已产生工作区代码改动，请选择保留当前改动或撤回到任务开始前。",
                    cloudProjectId: currentProject.cloud_project_id,
                    baseCheckpointId: task.base_checkpoint_id,
                },
                execute: (workspaceAction, expectedTreeId) =>
                    send("workflow.task.drop", {
                        task_id: task.id,
                        workspace_action: workspaceAction,
                        expected_tree_id: expectedTreeId,
                    }),
            });
            return;
        }
        void send("workflow.task.drop", { task_id: task.id });
    };

    const handleRequestSplit = (task: WorkflowTask) => {
        setSplitDraftTask(task);
        setSplitSubTitles([
            `${task.title} - 子任务 1`,
            `${task.title} - 子任务 2`,
        ]);
        setSplitDraftErr("");
    };

    const handleConfirmSplitDraft = () => {
        if (!splitDraftTask || !currentProject) return;
        const subTasks = splitSubTitles
            .map((t) => t.trim())
            .filter(Boolean)
            .map((title, idx) => ({
                title,
                flow_mode:
                    splitDraftTask.flow_mode === "fast_track"
                        ? "fast_track"
                        : "standard",
                milestone_id: splitDraftTask.milestone_id,
                order: idx + 1,
            }));
        if (subTasks.length < 2) {
            setSplitDraftErr("至少需要填写 2 条非空子任务标题");
            return;
        }
        const target = splitDraftTask;
        setSplitDraftTask(null);
        setSplitDraftErr("");
        if (target.base_checkpoint_id) {
            setPendingCloseOp({
                confirmTarget: {
                    kind: "split_task",
                    title: `拆分已开工任务：${target.title}`,
                    description: `即将拆分为 ${subTasks.length} 条子任务。该任务已修改工作区代码，请明确选择保留改动还是撤回到任务开始前。`,
                    cloudProjectId: currentProject.cloud_project_id,
                    baseCheckpointId: target.base_checkpoint_id,
                },
                execute: (workspaceAction, expectedTreeId) =>
                    send("workflow.task.split", {
                        task_id: target.id,
                        sub_tasks: subTasks,
                        workspace_action: workspaceAction,
                        expected_tree_id: expectedTreeId,
                        expected_revision: target.revision,
                    }),
            });
            return;
        }
        void send("workflow.task.split", {
            task_id: target.id,
            sub_tasks: subTasks,
            expected_revision: target.revision,
        });
    };

    const handleRequestRollbackRedo = (task: WorkflowTask, note: string) => {
        if (!currentProject || !task.base_checkpoint_id) return;
        setPendingCloseOp({
            confirmTarget: {
                kind: "rollback_and_redo",
                title: `撤回起点并重做：${task.title}`,
                description:
                    "将把工作区受控文件撤回到该任务的起始基准快照，并清零派发标记后重新启动编码。",
                cloudProjectId: currentProject.cloud_project_id,
                baseCheckpointId: task.base_checkpoint_id,
                forceRollbackOnly: true,
            },
            execute: (_action, expectedTreeId) =>
                send("workflow.task.recoverNeedsHuman", {
                    task_id: task.id,
                    action: "rollback_and_redo",
                    note,
                    expected_tree_id: expectedTreeId,
                }),
        });
    };

    const moveTaskOrder = (task: WorkflowTask, delta: -1 | 1) => {
        const nextOrder = Math.max(0, (task.order || 0) + delta);
        void send("workflow.task.update", {
            task_id: task.id,
            order: nextOrder,
            expected_revision: task.revision,
        });
    };

    return (
        <VStack
            gap={0}
            width="100%"
            height="100%"
            data-workbench-root="true"
            style={{ flex: 1, minWidth: 0, minHeight: 0 }}
        >
            <Layout
                height="fill"
                padding={0}
                header={
                    <LayoutHeader padding={0}>
                        <VStack gap={0} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={2}
                                wrap="wrap"
                                width="100%"
                                paddingInline={wide ? 5 : 3}
                                paddingBlock={2}
                            >
                                <HStack gap={2} vAlign="center" wrap="wrap">
                                    <HStack gap={1.5} vAlign="center">
                                        <Icon
                                            icon={RectangleStackIcon}
                                            size="sm"
                                            color="accent"
                                        />
                                        <Heading level={1}>工作台</Heading>
                                    </HStack>
                                    {projects.length > 0 && (
                                        <Selector
                                            label="选择工作台项目"
                                            isLabelHidden
                                            value={currentProject?.id || ""}
                                            options={projects.map((p) => ({
                                                value: p.id,
                                                label: `${p.name}（${workflowProjectStatusMeta(p.status).label}）`,
                                            }))}
                                            onChange={(val) => {
                                                if (val) {
                                                    void send(
                                                        "workflow.project.select",
                                                        { project_id: val },
                                                    );
                                                }
                                            }}
                                        />
                                    )}
                                    <Button
                                        data-workbench-new-project="true"
                                        label="新建工作台项目"
                                        size="sm"
                                        variant="primary"
                                        icon={
                                            <Icon icon={PlusIcon} size="sm" />
                                        }
                                        isDisabled={!online}
                                        onClick={() => {
                                            setNewProjectErr("");
                                            setCreateProjectOpen(true);
                                        }}
                                    />
                                </HStack>

                                <HStack gap={1.5} vAlign="center" wrap="wrap">
                                    {currentProject && (
                                        <>
                                            <Button
                                                data-workbench-topbar-planner="true"
                                                label="规划指挥官"
                                                size="sm"
                                                variant="secondary"
                                                icon={
                                                    <Icon
                                                        icon={
                                                            ChatBubbleLeftRightIcon
                                                        }
                                                        size="sm"
                                                    />
                                                }
                                                isDisabled={
                                                    !online ||
                                                    currentProject.status ===
                                                        "archived"
                                                }
                                                onClick={() =>
                                                    void send(
                                                        "workflow.planner.open",
                                                        {
                                                            project_id:
                                                                currentProject.id,
                                                        },
                                                    )
                                                }
                                            />
                                            <Button
                                                data-workbench-role-btn="true"
                                                label="角色配置"
                                                size="sm"
                                                variant="secondary"
                                                icon={
                                                    <Icon
                                                        icon={Cog6ToothIcon}
                                                        size="sm"
                                                    />
                                                }
                                                isDisabled={
                                                    !online ||
                                                    currentProject.status ===
                                                        "archived"
                                                }
                                                onClick={() =>
                                                    setRoleDialogOpen(true)
                                                }
                                            />
                                            {currentProject.cloud_project_id && (
                                                <Button
                                                    label="项目文件"
                                                    size="sm"
                                                    variant="ghost"
                                                    icon={
                                                        <Icon
                                                            icon={FolderIcon}
                                                            size="sm"
                                                        />
                                                    }
                                                    isDisabled={!online}
                                                    onClick={() =>
                                                        onOpenProjectFiles(
                                                            currentProject.cloud_project_id,
                                                            currentProject.name,
                                                        )
                                                    }
                                                />
                                            )}
                                        </>
                                    )}
                                    <IconButton
                                        label="刷新工作台"
                                        tooltip="刷新工作台"
                                        size="sm"
                                        variant="ghost"
                                        isDisabled={!online || loadingList}
                                        icon={
                                            <Icon
                                                icon={ArrowPathIcon}
                                                size="sm"
                                                className={
                                                    loadingList || loadingDetail
                                                        ? "skynet-spin"
                                                        : undefined
                                                }
                                            />
                                        }
                                        onClick={() => {
                                            void send("workflow.projects.load");
                                            if (currentProject) {
                                                void send(
                                                    "workflow.project.detail",
                                                    {
                                                        project_id:
                                                            currentProject.id,
                                                    },
                                                );
                                            }
                                        }}
                                    />
                                </HStack>
                            </HStack>

                            {(wf?.error || wf?.notice) && (
                                <Banner
                                    status={wf.error ? "error" : "info"}
                                    title={
                                        wf.error
                                            ? "工作台操作提示"
                                            : "工作台状态"
                                    }
                                    description={wf.error || wf.notice}
                                    isDismissable
                                    dismissLabel="关闭提示"
                                    onDismiss={() =>
                                        void send("workflow.notice.dismiss")
                                    }
                                />
                            )}
                        </VStack>
                    </LayoutHeader>
                }
                content={
                    <LayoutContent padding={0}>
                        <ScrollableArea
                            label="工作台内容"
                            height="100%"
                            width="100%"
                            padding={wide ? 5 : 3}
                        >
                            {loadingList && projects.length === 0 ? (
                                <Center axis="both" padding={8}>
                                    <Spinner label="正在加载工作台项目…" />
                                </Center>
                            ) : !currentProject ? (
                                <Center axis="both" padding={8}>
                                    <EmptyState
                                        icon={
                                            <Icon
                                                icon={RectangleStackIcon}
                                                size="lg"
                                            />
                                        }
                                        title="还没有工作台项目"
                                        description="工作台项目与普通对话项目完全隔离，支持 24 小时固定多引擎流水线（起草 → 互审 → 自查 → 终审 → 独占沙盒编码 → 验收）。"
                                        actions={
                                            <Button
                                                label="新建首个工作台项目"
                                                variant="primary"
                                                isDisabled={!online}
                                                onClick={() =>
                                                    setCreateProjectOpen(true)
                                                }
                                            />
                                        }
                                    />
                                </Center>
                            ) : (
                                <VStack gap={4} width="100%">
                                    <ChangeProposalsBanner
                                        proposals={pendingProposals}
                                        tasks={tasks}
                                        busy={workflowBusy}
                                        online={online}
                                        onApprove={handleApproveProposal}
                                        onReject={(proposal) =>
                                            void send(
                                                "workflow.proposal.reject",
                                                { proposal_id: proposal.id },
                                            )
                                        }
                                    />

                                    {currentProject.status === "proposal" ||
                                    showProposalView ? (
                                        <ProjectProposalView
                                            project={currentProject}
                                            online={online}
                                            busy={workflowBusy}
                                            onSend={send}
                                            onOpenRoleConfig={() =>
                                                setRoleDialogOpen(true)
                                            }
                                            onOpenPlanner={() =>
                                                void send(
                                                    "workflow.planner.open",
                                                    {
                                                        project_id:
                                                            currentProject.id,
                                                    },
                                                )
                                            }
                                            onBackToBoard={
                                                currentProject.status !==
                                                "proposal"
                                                    ? () =>
                                                          setShowProposalView(
                                                              false,
                                                          )
                                                    : undefined
                                            }
                                        />
                                    ) : (
                                        <VStack gap={3} width="100%">
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                    wrap="wrap"
                                                >
                                                    <Badge
                                                        variant={
                                                            workflowProjectStatusMeta(
                                                                currentProject.status,
                                                            ).variant
                                                        }
                                                        label={
                                                            workflowProjectStatusMeta(
                                                                currentProject.status,
                                                            ).label
                                                        }
                                                    />
                                                    <Badge
                                                        variant={
                                                            occupied
                                                                ? "info"
                                                                : "neutral"
                                                        }
                                                        label={
                                                            occupied
                                                                ? "串行占用中"
                                                                : "空闲可调度"
                                                        }
                                                    />
                                                    <Selector
                                                        label="按里程碑筛选"
                                                        isLabelHidden
                                                        value={
                                                            selectedMilestoneId
                                                        }
                                                        options={[
                                                            {
                                                                value: "all",
                                                                label: `全部里程碑 (${tasks.length})`,
                                                            },
                                                            ...milestones.map(
                                                                (m) => ({
                                                                    value: m.id,
                                                                    label: m.title,
                                                                }),
                                                            ),
                                                            {
                                                                value: "unassigned",
                                                                label: "未归属里程碑",
                                                            },
                                                        ]}
                                                        onChange={(val) => {
                                                            if (val)
                                                                setSelectedMilestoneId(
                                                                    val,
                                                                );
                                                        }}
                                                    />
                                                </HStack>

                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                    wrap="wrap"
                                                >
                                                    <Button
                                                        label="立项书"
                                                        size="sm"
                                                        variant="ghost"
                                                        icon={
                                                            <Icon
                                                                icon={
                                                                    DocumentTextIcon
                                                                }
                                                                size="sm"
                                                            />
                                                        }
                                                        onClick={() =>
                                                            setShowProposalView(
                                                                true,
                                                            )
                                                        }
                                                    />
                                                    {currentProject.status ===
                                                        "active" && (
                                                        <>
                                                            <Button
                                                                data-workbench-new-milestone="true"
                                                                label="新建里程碑"
                                                                size="sm"
                                                                variant="secondary"
                                                                icon={
                                                                    <Icon
                                                                        icon={
                                                                            PlusIcon
                                                                        }
                                                                        size="sm"
                                                                    />
                                                                }
                                                                isDisabled={
                                                                    !online
                                                                }
                                                                onClick={() =>
                                                                    setCreateMilestoneOpen(
                                                                        true,
                                                                    )
                                                                }
                                                            />
                                                            <Button
                                                                data-workbench-new-task="true"
                                                                label="新建任务"
                                                                size="sm"
                                                                variant="primary"
                                                                icon={
                                                                    <Icon
                                                                        icon={
                                                                            PlusIcon
                                                                        }
                                                                        size="sm"
                                                                    />
                                                                }
                                                                isDisabled={
                                                                    !online
                                                                }
                                                                onClick={() => {
                                                                    setNewTaskMilestoneId(
                                                                        selectedMilestoneId !==
                                                                            "all" &&
                                                                            selectedMilestoneId !==
                                                                                "unassigned"
                                                                            ? selectedMilestoneId
                                                                            : milestones[0]
                                                                                  ?.id ||
                                                                                  "",
                                                                    );
                                                                    setCreateTaskOpen(
                                                                        true,
                                                                    );
                                                                }}
                                                            />
                                                        </>
                                                    )}
                                                </HStack>
                                            </HStack>

                                            {visibleTasks.length === 0 ? (
                                                <EmptyState
                                                    isCompact
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                DocumentTextIcon
                                                            }
                                                            size="lg"
                                                        />
                                                    }
                                                    title="当前筛选下暂无任务"
                                                    description="点击「新建任务」直接录入，或打开「规划指挥官」让 AI 帮你拆解里程碑与任务提案。"
                                                />
                                            ) : (
                                                <VStack gap={3} width="100%">
                                                    {WORKBENCH_KANBAN_COLUMNS.map(
                                                        (col) => {
                                                            const colTasks =
                                                                tasksByColumn.get(
                                                                    col.id,
                                                                ) ?? [];
                                                            if (
                                                                colTasks.length ===
                                                                0
                                                            ) {
                                                                return null;
                                                            }
                                                            return (
                                                                <VStack
                                                                    key={col.id}
                                                                    gap={2}
                                                                    width="100%"
                                                                    data-workbench-column={
                                                                        col.id
                                                                    }
                                                                >
                                                                    <HStack
                                                                        gap={
                                                                            1.5
                                                                        }
                                                                        vAlign="center"
                                                                    >
                                                                        <Text weight="semibold">
                                                                            {
                                                                                col.title
                                                                            }
                                                                        </Text>
                                                                        <Badge
                                                                            variant={
                                                                                col.badgeVariant
                                                                            }
                                                                            label={String(
                                                                                colTasks.length,
                                                                            )}
                                                                        />
                                                                    </HStack>
                                                                    <VStack
                                                                        gap={2}
                                                                        width="100%"
                                                                    >
                                                                        {colTasks.map(
                                                                            (
                                                                                task,
                                                                            ) => {
                                                                                const st =
                                                                                    workflowTaskStatusMeta(
                                                                                        task.status,
                                                                                    );
                                                                                const ms =
                                                                                    task.milestone_id
                                                                                        ? milestoneMap.get(
                                                                                              task.milestone_id,
                                                                                          )
                                                                                        : undefined;
                                                                                return (
                                                                                    <Card
                                                                                        key={
                                                                                            task.id
                                                                                        }
                                                                                        variant="default"
                                                                                        padding={
                                                                                            3
                                                                                        }
                                                                                        width="100%"
                                                                                        data-workbench-task-card={
                                                                                            task.id
                                                                                        }
                                                                                    >
                                                                                        <HStack
                                                                                            hAlign="between"
                                                                                            vAlign="center"
                                                                                            gap={
                                                                                                2
                                                                                            }
                                                                                            wrap="wrap"
                                                                                            width="100%"
                                                                                        >
                                                                                            <VStack
                                                                                                gap={
                                                                                                    1
                                                                                                }
                                                                                                style={{
                                                                                                    flex: 1,
                                                                                                    minWidth: 0,
                                                                                                }}
                                                                                            >
                                                                                                <HStack
                                                                                                    gap={
                                                                                                        1.5
                                                                                                    }
                                                                                                    vAlign="center"
                                                                                                    wrap="wrap"
                                                                                                >
                                                                                                    <Text weight="semibold">
                                                                                                        {
                                                                                                            task.title
                                                                                                        }
                                                                                                    </Text>
                                                                                                    <Badge
                                                                                                        variant={
                                                                                                            st.variant
                                                                                                        }
                                                                                                        label={
                                                                                                            st.label
                                                                                                        }
                                                                                                    />
                                                                                                    <Badge
                                                                                                        variant="neutral"
                                                                                                        label={
                                                                                                            task.flow_mode ===
                                                                                                            "fast_track"
                                                                                                                ? "快车道"
                                                                                                                : "标准流"
                                                                                                        }
                                                                                                    />
                                                                                                    {ms && (
                                                                                                        <Badge
                                                                                                            variant="info"
                                                                                                            label={
                                                                                                                ms.title
                                                                                                            }
                                                                                                        />
                                                                                                    )}
                                                                                                </HStack>
                                                                                                <Text
                                                                                                    type="supporting"
                                                                                                    color="secondary"
                                                                                                >
                                                                                                    {`${workflowStageLabel(task.stage)} · 第 ${task.round || 1} 轮 · 排序 #${task.order ?? 0}${task.blocked_reason ? ` · 阻断：${task.blocked_reason}` : ""}`}
                                                                                                </Text>
                                                                                            </VStack>

                                                                                            <HStack
                                                                                                gap={
                                                                                                    1
                                                                                                }
                                                                                                vAlign="center"
                                                                                                wrap="wrap"
                                                                                            >
                                                                                                {(task.status ===
                                                                                                    "draft" ||
                                                                                                    task.status ===
                                                                                                        "pending_approval" ||
                                                                                                    task.status ===
                                                                                                        "queued") && (
                                                                                                    <>
                                                                                                        <IconButton
                                                                                                            label={`上移任务 ${task.title}`}
                                                                                                            tooltip="提高排序优先级"
                                                                                                            size="sm"
                                                                                                            variant="ghost"
                                                                                                            isDisabled={
                                                                                                                !online ||
                                                                                                                workflowBusy
                                                                                                            }
                                                                                                            icon={
                                                                                                                <Icon
                                                                                                                    icon={
                                                                                                                        ArrowUpIcon
                                                                                                                    }
                                                                                                                    size="sm"
                                                                                                                />
                                                                                                            }
                                                                                                            onClick={() =>
                                                                                                                moveTaskOrder(
                                                                                                                    task,
                                                                                                                    -1,
                                                                                                                )
                                                                                                            }
                                                                                                        />
                                                                                                        <IconButton
                                                                                                            label={`下移任务 ${task.title}`}
                                                                                                            tooltip="降低排序优先级"
                                                                                                            size="sm"
                                                                                                            variant="ghost"
                                                                                                            isDisabled={
                                                                                                                !online ||
                                                                                                                workflowBusy
                                                                                                            }
                                                                                                            icon={
                                                                                                                <Icon
                                                                                                                    icon={
                                                                                                                        ArrowDownIcon
                                                                                                                    }
                                                                                                                    size="sm"
                                                                                                                />
                                                                                                            }
                                                                                                            onClick={() =>
                                                                                                                moveTaskOrder(
                                                                                                                    task,
                                                                                                                    1,
                                                                                                                )
                                                                                                            }
                                                                                                        />
                                                                                                    </>
                                                                                                )}
                                                                                                {(task.status ===
                                                                                                    "draft" ||
                                                                                                    task.status ===
                                                                                                        "pending_approval") && (
                                                                                                    <Button
                                                                                                        label="批准"
                                                                                                        size="sm"
                                                                                                        variant="primary"
                                                                                                        isDisabled={
                                                                                                            !online ||
                                                                                                            workflowBusy
                                                                                                        }
                                                                                                        onClick={() =>
                                                                                                            void send(
                                                                                                                "workflow.task.approve",
                                                                                                                {
                                                                                                                    task_id:
                                                                                                                        task.id,
                                                                                                                    flow_mode:
                                                                                                                        task.flow_mode ||
                                                                                                                        "standard",
                                                                                                                },
                                                                                                            )
                                                                                                        }
                                                                                                    />
                                                                                                )}
                                                                                                {task.status ===
                                                                                                    "pending_start" && (
                                                                                                    <Button
                                                                                                        label="确认开工"
                                                                                                        size="sm"
                                                                                                        variant="primary"
                                                                                                        isDisabled={
                                                                                                            !online ||
                                                                                                            workflowBusy
                                                                                                        }
                                                                                                        onClick={() =>
                                                                                                            void send(
                                                                                                                "workflow.task.confirmStart",
                                                                                                                {
                                                                                                                    task_id:
                                                                                                                        task.id,
                                                                                                                },
                                                                                                            )
                                                                                                        }
                                                                                                    />
                                                                                                )}
                                                                                                <Button
                                                                                                    label="详情"
                                                                                                    size="sm"
                                                                                                    variant="secondary"
                                                                                                    onClick={() =>
                                                                                                        setSelectedTaskId(
                                                                                                            task.id,
                                                                                                        )
                                                                                                    }
                                                                                                />
                                                                                            </HStack>
                                                                                        </HStack>
                                                                                    </Card>
                                                                                );
                                                                            },
                                                                        )}
                                                                    </VStack>
                                                                </VStack>
                                                            );
                                                        },
                                                    )}
                                                </VStack>
                                            )}
                                        </VStack>
                                    )}
                                </VStack>
                            )}
                        </ScrollableArea>
                    </LayoutContent>
                }
            />

            <RoleConfigDialog
                isOpen={roleDialogOpen}
                state={state}
                project={currentProject ?? null}
                send={send}
                onOpenCliAuth={onOpenCliAuth}
                onClose={() => setRoleDialogOpen(false)}
            />

            <TaskDetailDrawer
                isOpen={Boolean(selectedTask)}
                state={state}
                project={currentProject ?? null}
                task={selectedTask}
                milestones={milestones}
                online={online}
                filesRefreshKey={filesRefreshKey}
                onSend={send}
                onClose={() => setSelectedTaskId(null)}
                onOpenSession={(sessionId) => {
                    if (currentProject) {
                        setSelectedTaskId(null);
                        onOpenSession(sessionId, currentProject.id);
                    }
                }}
                onRequestSplit={handleRequestSplit}
                onRequestDrop={handleRequestDrop}
                onRequestRollbackRedo={handleRequestRollbackRedo}
            />

            <TaskCloseConfirmDialog
                target={pendingCloseOp?.confirmTarget ?? null}
                online={online}
                submitting={workflowBusy}
                lastTaskAction={wf?.lastTaskAction}
                onClose={() => setPendingCloseOp(null)}
                onConfirm={(workspaceAction, expectedTreeId) =>
                    pendingCloseOp
                        ? pendingCloseOp.execute(
                              workspaceAction,
                              expectedTreeId,
                          )
                        : undefined
                }
            />

            <Dialog
                isOpen={createProjectOpen}
                width={480}
                purpose="form"
                data-workbench-create-project-dialog="true"
                onOpenChange={setCreateProjectOpen}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="新建工作台项目"
                            subtitle="创建独立隔离的工作台项目目录并进入立项阶段"
                            hasDivider
                            onOpenChange={setCreateProjectOpen}
                        />
                    }
                    content={
                        <LayoutContent>
                            <VStack
                                as="form"
                                id="workbench-create-project-form"
                                gap={3}
                                width="100%"
                                onSubmit={handleCreateProjectSubmit}
                            >
                                <TextInput
                                    label="项目名称"
                                    placeholder="例如：地牢回合制游戏"
                                    hasAutoFocus
                                    value={newProjectName}
                                    onChange={(val) => {
                                        setNewProjectName(val);
                                        if (newProjectErr) setNewProjectErr("");
                                    }}
                                    status={
                                        newProjectErr
                                            ? {
                                                  type: "error",
                                                  message: newProjectErr,
                                              }
                                            : undefined
                                    }
                                />
                                <TextArea
                                    label="初始立项说明（可选）"
                                    placeholder="简要描述目标与约束，也可建好后与规划指挥官一起完善…"
                                    rows={5}
                                    value={newProjectDoc}
                                    onChange={setNewProjectDoc}
                                />
                                <CheckboxInput
                                    label="编码开工前需要老板二次确认"
                                    value={newProjectConfirmImpl}
                                    onChange={setNewProjectConfirmImpl}
                                />
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack hAlign="end" gap={2} width="100%">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={() => setCreateProjectOpen(false)}
                                />
                                <Button
                                    label="创建工作台项目"
                                    type="submit"
                                    form="workbench-create-project-form"
                                    variant="primary"
                                    isDisabled={!online}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>

            <Dialog
                isOpen={createMilestoneOpen}
                width={440}
                purpose="form"
                onOpenChange={setCreateMilestoneOpen}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="新建里程碑"
                            hasDivider
                            onOpenChange={setCreateMilestoneOpen}
                        />
                    }
                    content={
                        <LayoutContent>
                            <VStack
                                as="form"
                                id="workbench-create-milestone-form"
                                gap={3}
                                width="100%"
                                onSubmit={handleCreateMilestoneSubmit}
                            >
                                <TextInput
                                    label="里程碑标题"
                                    placeholder="例如：M1 核心原型"
                                    hasAutoFocus
                                    value={newMsTitle}
                                    onChange={setNewMsTitle}
                                />
                                <TextArea
                                    label="目标说明（可选）"
                                    rows={3}
                                    value={newMsGoal}
                                    onChange={setNewMsGoal}
                                />
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack hAlign="end" gap={2} width="100%">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={() =>
                                        setCreateMilestoneOpen(false)
                                    }
                                />
                                <Button
                                    label="创建里程碑"
                                    type="submit"
                                    form="workbench-create-milestone-form"
                                    variant="primary"
                                    isDisabled={!online || !newMsTitle.trim()}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>

            <Dialog
                isOpen={createTaskOpen}
                width={520}
                purpose="form"
                data-workbench-create-task-dialog="true"
                onOpenChange={setCreateTaskOpen}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="新建工作台任务"
                            hasDivider
                            onOpenChange={setCreateTaskOpen}
                        />
                    }
                    content={
                        <LayoutContent>
                            <VStack
                                as="form"
                                id="workbench-create-task-form"
                                gap={3}
                                width="100%"
                                onSubmit={handleCreateTaskSubmit}
                            >
                                <TextInput
                                    label="任务标题"
                                    placeholder="例如：实现存档读写模块"
                                    hasAutoFocus
                                    value={newTaskTitle}
                                    onChange={setNewTaskTitle}
                                />
                                <HStack gap={2} wrap="wrap" width="100%">
                                    <Selector
                                        label="所属里程碑"
                                        value={newTaskMilestoneId}
                                        options={[
                                            {
                                                value: "",
                                                label: "不绑定里程碑",
                                            },
                                            ...milestones.map((m) => ({
                                                value: m.id,
                                                label: m.title,
                                            })),
                                        ]}
                                        onChange={setNewTaskMilestoneId}
                                    />
                                    <Selector
                                        label="执行模式"
                                        value={newTaskFlowMode}
                                        options={[
                                            {
                                                value: "standard",
                                                label: "标准流（起草→互审→自查→终审→编码）",
                                            },
                                            {
                                                value: "fast_track",
                                                label: "快车道（跳过方案审稿直达开工）",
                                            },
                                        ]}
                                        onChange={(val) => {
                                            if (
                                                val === "standard" ||
                                                val === "fast_track"
                                            ) {
                                                setNewTaskFlowMode(val);
                                            }
                                        }}
                                    />
                                </HStack>
                                <TextArea
                                    label="任务描述"
                                    rows={4}
                                    value={newTaskDesc}
                                    onChange={setNewTaskDesc}
                                />
                                <TextArea
                                    label="验收标准"
                                    rows={3}
                                    value={newTaskCriteria}
                                    onChange={setNewTaskCriteria}
                                />
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack hAlign="end" gap={2} width="100%">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={() => setCreateTaskOpen(false)}
                                />
                                <Button
                                    label="创建任务"
                                    type="submit"
                                    form="workbench-create-task-form"
                                    variant="primary"
                                    isDisabled={!online || !newTaskTitle.trim()}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>

            <Dialog
                isOpen={Boolean(splitDraftTask)}
                width={500}
                purpose="form"
                onOpenChange={(open) => {
                    if (!open) setSplitDraftTask(null);
                }}
            >
                <Layout
                    header={
                        <DialogHeader
                            title={
                                splitDraftTask
                                    ? `拆分任务：${splitDraftTask.title}`
                                    : "拆分任务"
                            }
                            subtitle="填写 2 条及以上子任务标题"
                            hasDivider
                            onOpenChange={(open) => {
                                if (!open) setSplitDraftTask(null);
                            }}
                        />
                    }
                    content={
                        <LayoutContent>
                            <VStack gap={2} width="100%">
                                {splitDraftErr && (
                                    <Banner
                                        status="error"
                                        title="拆分参数有误"
                                        description={splitDraftErr}
                                    />
                                )}
                                {splitSubTitles.map((val, idx) => (
                                    <TextInput
                                        key={idx}
                                        label={`子任务 ${idx + 1}`}
                                        value={val}
                                        onChange={(next) => {
                                            setSplitDraftErr("");
                                            setSplitSubTitles((prev) =>
                                                prev.map((item, i) =>
                                                    i === idx ? next : item,
                                                ),
                                            );
                                        }}
                                    />
                                ))}
                                <HStack gap={1.5}>
                                    <Button
                                        label="增加子任务"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={splitSubTitles.length >= 20}
                                        onClick={() =>
                                            setSplitSubTitles((prev) => [
                                                ...prev,
                                                "",
                                            ])
                                        }
                                    />
                                    {splitSubTitles.length > 2 && (
                                        <Button
                                            label="移除末项"
                                            size="sm"
                                            variant="ghost"
                                            onClick={() =>
                                                setSplitSubTitles((prev) =>
                                                    prev.slice(0, -1),
                                                )
                                            }
                                        />
                                    )}
                                </HStack>
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack hAlign="end" gap={2} width="100%">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={() => setSplitDraftTask(null)}
                                />
                                <Button
                                    label={
                                        splitDraftTask?.base_checkpoint_id
                                            ? "下一步：选择代码处理…"
                                            : "确认拆分"
                                    }
                                    variant="primary"
                                    onClick={handleConfirmSplitDraft}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>
        </VStack>
    );
}
