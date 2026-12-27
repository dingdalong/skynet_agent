import { useMemo } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    HStack,
    Text,
    VStack,
} from "@astryxdesign/core";
import type {
    WorkflowProposal,
    WorkflowTask,
} from "@skynet/agent-client/types";
import {
    parseProposalPayload,
    workflowProposalKindLabel,
} from "./workbenchHelpers";

function formatProposalSummary(proposal: WorkflowProposal): string {
    const payload = parseProposalPayload(proposal);
    switch (proposal.kind) {
        case "update_proposal": {
            const doc =
                typeof payload.proposal_doc === "string"
                    ? payload.proposal_doc.trim()
                    : "";
            return doc
                ? `立项书更新预览：${doc.slice(0, 140)}${doc.length > 140 ? "…" : ""}`
                : "更新项目立项书正文";
        }
        case "add_milestone": {
            const title = String(payload.title ?? "").trim();
            const goal = String(payload.goal ?? "").trim();
            return goal ? `里程碑「${title}」— ${goal}` : `里程碑「${title}」`;
        }
        case "add_task": {
            const title = String(payload.title ?? "").trim();
            const mode =
                payload.flow_mode === "fast_track" ? "快车道" : "标准流";
            return `新任务「${title}」（${mode}）`;
        }
        case "split_task": {
            const subs = Array.isArray(payload.sub_tasks)
                ? payload.sub_tasks
                : [];
            const names = subs
                .map((s) =>
                    s && typeof s === "object"
                        ? String((s as Record<string, unknown>).title ?? "")
                        : "",
                )
                .filter(Boolean);
            return `拆分为 ${subs.length} 条子任务：${names.join(" / ")}`;
        }
        case "update_task": {
            const changedKeys = Object.keys(payload).filter(
                (k) => k !== "task_id",
            );
            return `修改任务字段：${changedKeys.join("、") || "任务描述"}`;
        }
        default:
            return proposal.rationale || "结构变更提案";
    }
}

export function ChangeProposalsBanner({
    proposals,
    tasks,
    busy,
    online,
    onApprove,
    onReject,
}: {
    proposals: readonly WorkflowProposal[];
    tasks: readonly WorkflowTask[];
    busy: boolean;
    online: boolean;
    onApprove: (proposal: WorkflowProposal, targetTask?: WorkflowTask) => void;
    onReject: (proposal: WorkflowProposal) => void;
}) {
    const taskById = useMemo(
        () => new Map(tasks.map((task) => [task.id, task])),
        [tasks],
    );

    if (proposals.length === 0) return null;

    return (
        <VStack
            gap={2}
            width="100%"
            data-workbench-proposals-banner="true"
            role="region"
            aria-label="待审批的指挥官变更提案"
        >
            <Banner
                status="info"
                title={`待审批变更提案（${proposals.length} 条）`}
                description="规划指挥官提交的所有立项、里程碑与任务变更必须经你明确批准后才会生效。"
            />
            {proposals.map((proposal) => {
                const targetTask = proposal.source_task_id
                    ? taskById.get(proposal.source_task_id)
                    : undefined;
                const staleRevision = Boolean(
                    targetTask &&
                    proposal.target_task_revision > 0 &&
                    targetTask.revision !== proposal.target_task_revision,
                );
                const needsCloseConfirm = Boolean(
                    proposal.kind === "split_task" &&
                    targetTask?.base_checkpoint_id,
                );
                return (
                    <Card
                        key={proposal.id}
                        variant="default"
                        padding={3}
                        width="100%"
                        data-workbench-proposal-id={proposal.id}
                    >
                        <VStack gap={2} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={2}
                                wrap="wrap"
                                width="100%"
                            >
                                <HStack gap={1.5} vAlign="center" wrap="wrap">
                                    <Badge
                                        variant="info"
                                        label={workflowProposalKindLabel(
                                            proposal.kind,
                                        )}
                                    />
                                    {targetTask && (
                                        <Text weight="semibold">
                                            {`目标任务：${targetTask.title}`}
                                        </Text>
                                    )}
                                    {needsCloseConfirm && (
                                        <Badge
                                            variant="warning"
                                            label="已开工：批准时需决定保留或回滚代码"
                                        />
                                    )}
                                    {staleRevision && (
                                        <Badge
                                            variant="error"
                                            label={`目标版本已变更（提案 r${proposal.target_task_revision} ≠ 当前 r${targetTask?.revision}）`}
                                        />
                                    )}
                                </HStack>
                                <HStack gap={1.5} vAlign="center">
                                    <Button
                                        label="拒绝"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={!online || busy}
                                        onClick={() => onReject(proposal)}
                                    />
                                    <Button
                                        label={
                                            needsCloseConfirm
                                                ? "批准并选择代码处理…"
                                                : "批准生效"
                                        }
                                        size="sm"
                                        variant="primary"
                                        isDisabled={!online || busy}
                                        onClick={() =>
                                            onApprove(proposal, targetTask)
                                        }
                                    />
                                </HStack>
                            </HStack>
                            <Text>{formatProposalSummary(proposal)}</Text>
                            {proposal.rationale && (
                                <Text type="supporting" color="secondary">
                                    {`理由：${proposal.rationale}`}
                                </Text>
                            )}
                        </VStack>
                    </Card>
                );
            })}
        </VStack>
    );
}
