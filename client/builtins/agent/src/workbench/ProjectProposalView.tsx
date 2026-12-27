import { useEffect, useState } from "react";
import {
    AlertDialog,
    Badge,
    Banner,
    Button,
    Card,
    HStack,
    Heading,
    Icon,
    Text,
    TextArea,
    VStack,
} from "@astryxdesign/core";
import {
    ChatBubbleLeftRightIcon,
    CheckCircleIcon,
    Cog6ToothIcon,
    TrashIcon,
} from "@heroicons/react/24/outline";
import type { WorkflowProject } from "@skynet/agent-client/types";
import type { Send } from "../Composer";
import { workflowProjectStatusMeta } from "./workbenchHelpers";

export function ProjectProposalView({
    project,
    online,
    busy,
    onSend,
    onOpenRoleConfig,
    onOpenPlanner,
    onBackToBoard,
}: {
    project: WorkflowProject;
    online: boolean;
    busy: boolean;
    onSend: Send;
    onOpenRoleConfig: () => void;
    onOpenPlanner: () => void;
    onBackToBoard?: () => void;
}) {
    const [proposalDoc, setProposalDoc] = useState(project.proposal_doc || "");
    const [deleteConfirmOpen, setDeleteConfirmOpen] = useState(false);

    useEffect(() => {
        setProposalDoc(project.proposal_doc || "");
    }, [project.id, project.proposal_doc, project.revision]);

    const statusMeta = workflowProjectStatusMeta(project.status);
    const isProposal = project.status === "proposal";
    const isArchived = project.status === "archived";
    const dirty = proposalDoc !== (project.proposal_doc || "");

    const handleSaveDoc = () => {
        if (!online || busy) return;
        void onSend("workflow.project.update", {
            project_id: project.id,
            proposal_doc: proposalDoc,
        });
    };

    const handleApproveProposal = () => {
        if (!online || busy || !isProposal) return;
        void onSend("workflow.project.approveProposal", {
            project_id: project.id,
            proposal_doc: proposalDoc,
        });
    };

    return (
        <VStack
            gap={3}
            width="100%"
            data-workbench-proposal-view="true"
            style={{ maxWidth: "960px" }}
        >
            <Card variant="default" padding={4} width="100%">
                <VStack gap={3} width="100%">
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                        wrap="wrap"
                        width="100%"
                    >
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            <Heading level={2}>{project.name}</Heading>
                            <Badge
                                variant={statusMeta.variant}
                                label={statusMeta.label}
                            />
                            <Badge
                                variant="neutral"
                                label={
                                    project.confirm_before_implement
                                        ? "开工前二次确认"
                                        : "终审通过自动开工"
                                }
                            />
                        </HStack>
                        <HStack gap={1.5} vAlign="center" wrap="wrap">
                            {onBackToBoard && (
                                <Button
                                    label="返回任务看板"
                                    size="sm"
                                    variant="secondary"
                                    onClick={onBackToBoard}
                                />
                            )}
                            <Button
                                data-workbench-open-planner="true"
                                label="打开规划指挥官"
                                size="sm"
                                variant="secondary"
                                icon={
                                    <Icon
                                        icon={ChatBubbleLeftRightIcon}
                                        size="sm"
                                    />
                                }
                                isDisabled={!online || busy || isArchived}
                                onClick={onOpenPlanner}
                            />
                            <Button
                                label="角色与引擎配置"
                                size="sm"
                                variant="secondary"
                                icon={<Icon icon={Cog6ToothIcon} size="sm" />}
                                isDisabled={!online || busy || isArchived}
                                onClick={onOpenRoleConfig}
                            />
                        </HStack>
                    </HStack>

                    {isProposal && (
                        <Banner
                            status="info"
                            title="当前处于立项共创阶段"
                            description="你可以直接编辑下方立项书，或点击「打开规划指挥官」让内置只读指挥官帮你完善立项书并提交里程碑/任务提案。确认无误后点击「批准立项」进入推进状态。"
                        />
                    )}

                    <TextArea
                        label="项目立项书（Markdown）"
                        description="明确项目目标、技术约束、里程碑规划与验收标准。"
                        placeholder="写下项目背景、核心目标、约束条件与里程碑拆分思路…"
                        rows={12}
                        isDisabled={!online || busy || isArchived}
                        value={proposalDoc}
                        onChange={setProposalDoc}
                    />

                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                        wrap="wrap"
                        width="100%"
                    >
                        <HStack gap={1.5} vAlign="center" wrap="wrap">
                            {!isArchived && (
                                <Button
                                    label="归档项目"
                                    size="sm"
                                    variant="ghost"
                                    isDisabled={!online || busy}
                                    onClick={() =>
                                        void onSend(
                                            "workflow.project.archive",
                                            {
                                                project_id: project.id,
                                            },
                                        )
                                    }
                                />
                            )}
                            <Button
                                label="删除项目"
                                size="sm"
                                variant="ghost"
                                icon={<Icon icon={TrashIcon} size="sm" />}
                                isDisabled={!online || busy}
                                onClick={() => setDeleteConfirmOpen(true)}
                            />
                        </HStack>
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            {!isArchived && (
                                <Button
                                    label="保存立项书"
                                    size="sm"
                                    variant="secondary"
                                    isDisabled={!online || busy || !dirty}
                                    onClick={handleSaveDoc}
                                />
                            )}
                            {isProposal && (
                                <Button
                                    data-workbench-approve-proposal="true"
                                    label="批准立项，开始推进"
                                    size="sm"
                                    variant="primary"
                                    icon={
                                        <Icon
                                            icon={CheckCircleIcon}
                                            size="sm"
                                        />
                                    }
                                    isDisabled={!online || busy}
                                    onClick={handleApproveProposal}
                                />
                            )}
                        </HStack>
                    </HStack>
                </VStack>
            </Card>

            <AlertDialog
                isOpen={deleteConfirmOpen}
                onOpenChange={setDeleteConfirmOpen}
                title={`删除工作台项目「${project.name}」？`}
                description="将清理该项目的工作区目录、工作台里程碑、任务、提案与执行记录。若项目内存在进行中、待验收或未确认退出的任务，服务端将拒绝删除。"
                actionLabel="确认删除"
                cancelLabel="取消"
                actionVariant="destructive"
                onAction={() => {
                    setDeleteConfirmOpen(false);
                    void onSend("workflow.project.delete", {
                        project_id: project.id,
                    });
                }}
            />
        </VStack>
    );
}
