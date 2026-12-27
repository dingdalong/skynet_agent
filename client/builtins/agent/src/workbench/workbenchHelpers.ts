import type {
    WorkflowProposal,
    WorkflowRecoverAction,
    WorkflowRole,
    WorkflowRoleBinding,
    WorkflowTask,
} from "@skynet/agent-client/types";

export type BadgeVariant = "success" | "warning" | "error" | "info" | "neutral";

export interface StatusMeta {
    readonly label: string;
    readonly variant: BadgeVariant;
}

export function workflowProjectStatusMeta(status?: string): StatusMeta {
    switch (status) {
        case "proposal":
            return { label: "立项中", variant: "info" };
        case "active":
            return { label: "推进中", variant: "success" };
        case "archived":
            return { label: "已归档", variant: "neutral" };
        default:
            return { label: status || "未知", variant: "neutral" };
    }
}

export function workflowTaskStatusMeta(status?: string): StatusMeta {
    switch (status) {
        case "draft":
            return { label: "草稿", variant: "neutral" };
        case "pending_approval":
            return { label: "待审批", variant: "warning" };
        case "queued":
            return { label: "排队中", variant: "neutral" };
        case "running":
            return { label: "执行中", variant: "info" };
        case "cooling_down":
            return { label: "冷却等待", variant: "warning" };
        case "pending_start":
            return { label: "待开工确认", variant: "warning" };
        case "needs_human":
            return { label: "需人工处理", variant: "error" };
        case "awaiting_acceptance":
            return { label: "待验收", variant: "success" };
        case "paused":
            return { label: "已暂停", variant: "neutral" };
        case "done":
            return { label: "已完成", variant: "success" };
        case "split":
            return { label: "已拆分", variant: "neutral" };
        case "dropped":
            return { label: "已作废", variant: "neutral" };
        default:
            return { label: status || "未知", variant: "neutral" };
    }
}

export function workflowStageLabel(stage?: string): string {
    switch (stage) {
        case "pending_approval":
            return "待审批";
        case "draft_plan":
            return "只读起草方案";
        case "review_loop":
            return "只读互审收敛";
        case "self_review":
            return "只读方案自查";
        case "final_review":
            return "只读最终审查";
        case "pending_start":
            return "待开工确认";
        case "implement":
            return "独占沙盒编码";
        case "awaiting_acceptance":
            return "待老板验收";
        default:
            return stage || "未开始";
    }
}

export function workflowRoleMeta(role: WorkflowRole | string): {
    label: string;
    description: string;
    lockedNative?: boolean;
    requiresStructuredOutput?: boolean;
} {
    switch (role) {
        case "planner":
            return {
                label: "规划指挥官",
                description:
                    "首版固定使用内置引擎与严格白名单只读工具，负责与你讨论立项书与结构变更提案。",
                lockedNative: true,
            };
        case "drafter":
            return {
                label: "方案起草 / 修订",
                description:
                    "在只读沙盒中研读代码，起草实施方案、响应审稿意见并完成最终自查。",
            };
        case "reviewer":
            return {
                label: "方案审核（互审）",
                description:
                    "在只读沙盒中输出结构化审稿结论（要求内核支持结构化输出）。",
                requiresStructuredOutput: true,
            };
        case "final_reviewer":
            return {
                label: "最终终审",
                description:
                    "在自查通过后做最后一道结构化把关，通过后才允许进入编码阶段。",
                requiresStructuredOutput: true,
            };
        case "developer":
            return {
                label: "编码开发",
                description:
                    "在任务独占可写沙盒中落地终审方案，完成后自动销毁沙盒并交付验收。",
            };
        default:
            return { label: role, description: "" };
    }
}

export function workflowProposalKindLabel(kind?: string): string {
    switch (kind) {
        case "update_proposal":
            return "更新立项书";
        case "add_milestone":
            return "新增里程碑";
        case "add_task":
            return "新增任务";
        case "split_task":
            return "拆分任务";
        case "update_task":
            return "修改任务";
        default:
            return kind || "结构变更";
    }
}

export function workflowBlockedReasonLabel(reason?: string): string {
    switch (reason) {
        case "review_max_rounds":
            return "互审达到最大轮次仍未收敛";
        case "final_review_rejected":
            return "最终终审未通过";
        case "plan_failed":
            return "方案起草/审稿阶段异常失败";
        case "implement_interrupted":
            return "编码阶段发生中断，为避免重复副作用已停止自动重跑";
        case "implement_failed":
            return "编码执行失败";
        case "change_requested":
            return "已收到在途需求变更，等待老板确认后续路径";
        case "unconfirmed_exit":
            return "旧沙盒退出状态尚未确认，需先核查销毁后再继续";
        case "cli_auth_expired":
            return "外部引擎授权已过期，请重新授权后恢复";
        case "cli_locked_unconfirmed":
            return "外部引擎存在未确认旧沙盒锁定，请先核查解锁";
        case "sandbox_failed":
            return "沙盒准备或销毁异常";
        case "rate_limited":
            return "触发限流且超出自动冷却等待";
        default:
            return reason || "需要人工介入处理";
    }
}

export interface RecoveryOption {
    readonly action: WorkflowRecoverAction;
    readonly label: string;
    readonly variant: "primary" | "secondary" | "destructive";
    readonly needsRollbackConfirm?: boolean;
}

export function hasUnconfirmedActiveExec(task: WorkflowTask): boolean {
    if (!task.active_exec?.exec_id) return false;
    return (
        task.status !== "running" || task.active_exec.state === "unconfirmed"
    );
}

export function isImplementEntered(task: WorkflowTask): boolean {
    return (
        task.stage === "implement" ||
        task.stage === "awaiting_acceptance" ||
        Boolean(task.implement_dispatched) ||
        Boolean(task.base_checkpoint_id)
    );
}

const PLAN_BLOCKED_REASONS = new Set([
    "review_max_rounds",
    "review_rejected",
    "final_review_rejected",
    "plan_failed",
    "step_failed_max_retries",
]);

export function legalRecoveryOptions(task: WorkflowTask): RecoveryOption[] {
    if (task.status !== "needs_human") return [];
    if (task.stage === "pending_approval") return [];
    if (hasUnconfirmedActiveExec(task)) return [];
    const reason = task.blocked_reason || "";
    const inImplement = isImplementEntered(task);
    if (reason === "cli_auth_expired" || reason === "cli_locked_unconfirmed") {
        if (inImplement) {
            return [
                {
                    action: "continue_implement",
                    label: "确认继续编码",
                    variant: "primary",
                },
                ...(task.base_checkpoint_id
                    ? [
                          {
                              action: "rollback_and_redo" as const,
                              label: "撤回起点并重做",
                              variant: "destructive" as const,
                              needsRollbackConfirm: true,
                          },
                      ]
                    : []),
            ];
        }
        return [
            {
                action: "resume_stage",
                label: "重登后恢复原阶段",
                variant: "primary",
            },
        ];
    }
    if (PLAN_BLOCKED_REASONS.has(reason) || !inImplement) {
        return [
            {
                action: "redraft",
                label: "带意见重回起草",
                variant: "secondary",
            },
            {
                action: "rereview",
                label: "重回互审",
                variant: "secondary",
            },
            {
                action: "approve_plan",
                label: "人工拍板通过方案",
                variant: "primary",
            },
        ];
    }
    return [
        {
            action: "continue_implement",
            label: "继续编码（保留原基线）",
            variant: "primary",
        },
        ...(task.base_checkpoint_id
            ? [
                  {
                      action: "rollback_and_redo" as const,
                      label: "撤回起点并重做",
                      variant: "destructive" as const,
                      needsRollbackConfirm: true,
                  },
              ]
            : []),
        {
            action: "redraft",
            label: "转回方案重审",
            variant: "secondary",
        },
    ];
}

export interface KanbanColumnSpec {
    readonly id: string;
    readonly title: string;
    readonly badgeVariant: BadgeVariant;
}

export const WORKBENCH_KANBAN_COLUMNS: readonly KanbanColumnSpec[] = [
    { id: "pending_approval", title: "待审批", badgeVariant: "warning" },
    { id: "queued", title: "排队中", badgeVariant: "neutral" },
    { id: "planning", title: "方案与审稿", badgeVariant: "info" },
    { id: "pending_start", title: "待开工确认", badgeVariant: "warning" },
    { id: "implement", title: "编码中", badgeVariant: "info" },
    { id: "awaiting_acceptance", title: "待验收", badgeVariant: "success" },
    { id: "attention", title: "需人工 / 暂停", badgeVariant: "error" },
    { id: "completed", title: "已完结", badgeVariant: "neutral" },
];

export function taskKanbanColumnId(task: WorkflowTask): string {
    if (
        task.status === "done" ||
        task.status === "split" ||
        task.status === "dropped"
    ) {
        return "completed";
    }
    if (
        task.status === "needs_human" ||
        task.status === "paused" ||
        task.status === "cooling_down"
    ) {
        return "attention";
    }
    if (task.status === "awaiting_acceptance") return "awaiting_acceptance";
    if (task.status === "pending_start" || task.stage === "pending_start") {
        return "pending_start";
    }
    if (task.status === "draft" || task.status === "pending_approval") {
        return "pending_approval";
    }
    if (task.status === "queued") return "queued";
    if (task.stage === "implement") return "implement";
    return "planning";
}

export function parseProposalPayload(
    proposal: WorkflowProposal,
): Record<string, unknown> {
    if (!proposal.payload_json) return {};
    try {
        const parsed: unknown = JSON.parse(proposal.payload_json);
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
            return parsed as Record<string, unknown>;
        }
    } catch {
        // Fallback to empty object when payload_json is malformed.
    }
    return {};
}

export function findRoleBinding(
    bindings: readonly WorkflowRoleBinding[] | undefined,
    role: WorkflowRole | string,
): WorkflowRoleBinding | undefined {
    return bindings?.find((item) => item.role === role);
}
