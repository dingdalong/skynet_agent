import { useEffect, useMemo, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    CheckboxInput,
    Dialog,
    DialogHeader,
    HStack,
    Layout,
    LayoutContent,
    LayoutFooter,
    Selector,
    Text,
    VStack,
} from "@astryxdesign/core";
import {
    WORKFLOW_ROLES,
    activeKernelModels,
    isWorkflowRequestPending,
    kernelDisplayName,
    modelReasoningEfforts,
    resolveReasoningEffort,
    structuredOutputKernels,
} from "@skynet/agent-client/selectors";
import type {
    AgentState,
    KernelInfo,
    WorkflowProject,
    WorkflowRole,
} from "@skynet/agent-client/types";
import type { Send } from "../Composer";
import { REASONING_EFFORT_LABELS } from "../format";
import { findRoleBinding, workflowRoleMeta } from "./workbenchHelpers";

interface DraftBinding {
    kernel_type: string;
    model_id: string;
    reasoning_effort: string;
    fast_mode: boolean;
}

function buildInitialDrafts(
    state: AgentState,
    project: WorkflowProject,
): Record<WorkflowRole, DraftBinding> {
    const result = {} as Record<WorkflowRole, DraftBinding>;
    for (const role of WORKFLOW_ROLES) {
        const existing = findRoleBinding(project.role_bindings, role);
        const kernelType =
            role === "planner" ? "native" : existing?.kernel_type || "native";
        const models = activeKernelModels(state, { kernel_type: kernelType });
        const modelId =
            existing?.model_id ||
            (kernelType === "native"
                ? state.defaultModelId
                : state.kernels?.find((k) => k.type === kernelType)
                      ?.default_model_id) ||
            models[0]?.id ||
            "";
        const matchedModel = models.find((m) => m.id === modelId);
        const effort = resolveReasoningEffort(
            matchedModel,
            existing?.reasoning_effort || "",
        );
        result[role] = {
            kernel_type: kernelType,
            model_id: modelId,
            reasoning_effort: effort,
            fast_mode: Boolean(
                matchedModel?.fast_mode_supported && existing?.fast_mode,
            ),
        };
    }
    return result;
}

export function RoleConfigDialog({
    isOpen,
    state,
    project,
    send,
    onOpenCliAuth,
    onClose,
}: {
    isOpen: boolean;
    state: AgentState;
    project: WorkflowProject | null;
    send: Send;
    onOpenCliAuth: () => void;
    onClose: () => void;
}) {
    const [drafts, setDrafts] = useState<Record<WorkflowRole, DraftBinding>>(
        () =>
            project
                ? buildInitialDrafts(state, project)
                : ({} as Record<WorkflowRole, DraftBinding>),
    );
    const [confirmBeforeImplement, setConfirmBeforeImplement] = useState(
        Boolean(project?.confirm_before_implement),
    );
    const [error, setError] = useState("");
    const [submitted, setSubmitted] = useState(false);

    useEffect(() => {
        if (!isOpen || !project) return;
        setDrafts(buildInitialDrafts(state, project));
        setConfirmBeforeImplement(Boolean(project.confirm_before_implement));
        setError("");
        setSubmitted(false);
    }, [isOpen, project?.id, project?.revision]);

    const saving = isWorkflowRequestPending(
        state,
        "AgentWorkflowProjectUpdateReq",
        project?.id,
    );

    const allKernels = useMemo<KernelInfo[]>(() => {
        if (state.kernels && state.kernels.length > 0) return state.kernels;
        return [
            {
                type: "native",
                display_name: "内置引擎",
                authorized: state.models.length > 0,
                auth_mode: "provider",
                account_label: "平台模型服务",
                status: state.models.length > 0 ? "authorized" : "unauthorized",
                message: "",
                models: state.models,
                default_model_id: state.defaultModelId,
                busy: false,
                quota_summary: "",
            },
        ];
    }, [state.kernels, state.models, state.defaultModelId]);

    const reviewerKernels = useMemo(() => {
        const filtered = structuredOutputKernels({ kernels: allKernels });
        return filtered.length > 0 ? filtered : allKernels;
    }, [allKernels]);

    useEffect(() => {
        if (!submitted || saving) return;
        if (state.workflow?.error) {
            setError(state.workflow.error);
            setSubmitted(false);
        } else {
            setSubmitted(false);
            onClose();
        }
    }, [submitted, saving, state.workflow?.error, onClose]);

    if (!isOpen || !project) return null;

    const updateRole = (role: WorkflowRole, patch: Partial<DraftBinding>) => {
        setError("");
        setDrafts((prev) => {
            const current = prev[role] ?? {
                kernel_type: "native",
                model_id: "",
                reasoning_effort: "",
                fast_mode: false,
            };
            const nextKernel =
                role === "planner"
                    ? "native"
                    : (patch.kernel_type ?? current.kernel_type);
            const models = activeKernelModels(state, {
                kernel_type: nextKernel,
            });
            let nextModelId =
                patch.model_id !== undefined
                    ? patch.model_id
                    : patch.kernel_type !== undefined &&
                        patch.kernel_type !== current.kernel_type
                      ? (allKernels.find((k) => k.type === nextKernel)
                            ?.default_model_id ??
                        models[0]?.id ??
                        "")
                      : current.model_id;
            if (
                models.length > 0 &&
                nextModelId &&
                !models.some((m) => m.id === nextModelId)
            ) {
                nextModelId = models[0].id;
            }
            const modelObj = models.find((m) => m.id === nextModelId);
            const nextEffort = resolveReasoningEffort(
                modelObj,
                patch.reasoning_effort !== undefined
                    ? patch.reasoning_effort
                    : current.reasoning_effort,
            );
            const nextFast = Boolean(
                modelObj?.fast_mode_supported &&
                (patch.fast_mode !== undefined
                    ? patch.fast_mode
                    : current.fast_mode),
            );
            return {
                ...prev,
                [role]: {
                    kernel_type: nextKernel,
                    model_id: nextModelId,
                    reasoning_effort: nextEffort,
                    fast_mode: nextFast,
                },
            };
        });
    };

    const handleSave = () => {
        if (saving) return;
        const roleBindings = WORKFLOW_ROLES.map((role) => {
            const draft = drafts[role];
            return {
                role,
                kernel_type:
                    role === "planner"
                        ? "native"
                        : draft?.kernel_type || "native",
                model_id: draft?.model_id || "",
                reasoning_effort: draft?.reasoning_effort || "",
                fast_mode: Boolean(draft?.fast_mode),
            };
        });
        setError("");
        setSubmitted(true);
        void send("workflow.project.update", {
            project_id: project.id,
            update_role_bindings: true,
            role_bindings: roleBindings,
            confirm_before_implement: confirmBeforeImplement,
        });
    };

    return (
        <Dialog
            isOpen
            width={640}
            purpose="form"
            data-workbench-role-config="true"
            onOpenChange={(open) => {
                if (!open && !saving) onClose();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title="角色内核与开工门禁配置"
                        subtitle={`项目：${project.name}`}
                        hasDivider
                        onOpenChange={(open) => {
                            if (!open && !saving) onClose();
                        }}
                    />
                }
                content={
                    <LayoutContent style={{ overscrollBehavior: "contain" }}>
                        <VStack gap={3} width="100%">
                            {error && (
                                <Banner
                                    status="error"
                                    title="保存角色配置失败"
                                    description={error}
                                />
                            )}
                            <Card variant="muted" padding={3} width="100%">
                                <VStack gap={1.5} width="100%">
                                    <CheckboxInput
                                        label="编码开工前需要老板二次确认（对标准流与快车道均生效）"
                                        value={confirmBeforeImplement}
                                        isDisabled={saving}
                                        onChange={(checked) =>
                                            setConfirmBeforeImplement(checked)
                                        }
                                    />
                                    <Text type="supporting" color="secondary">
                                        开启后，方案终审通过（或快车道审批通过）后会先停在「待开工确认」，由你点确认后再启动独占可写沙盒编码。
                                    </Text>
                                </VStack>
                            </Card>
                            {WORKFLOW_ROLES.map((role) => {
                                const meta = workflowRoleMeta(role);
                                const draft = drafts[role];
                                const kernelType =
                                    role === "planner"
                                        ? "native"
                                        : draft?.kernel_type || "native";
                                const kernelChoices =
                                    meta.requiresStructuredOutput
                                        ? reviewerKernels
                                        : allKernels;
                                const selectedKernel = allKernels.find(
                                    (k) => k.type === kernelType,
                                );
                                const models = activeKernelModels(state, {
                                    kernel_type: kernelType,
                                });
                                const currentModel = models.find(
                                    (m) => m.id === draft?.model_id,
                                );
                                const efforts =
                                    modelReasoningEfforts(currentModel);
                                const needsAuth =
                                    kernelType !== "native" &&
                                    !selectedKernel?.authorized;
                                return (
                                    <Card
                                        key={role}
                                        variant="default"
                                        padding={3}
                                        width="100%"
                                        data-workbench-role-card={role}
                                    >
                                        <VStack gap={2} width="100%">
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <Text weight="semibold">
                                                    {meta.label}
                                                </Text>
                                                <HStack gap={1} vAlign="center">
                                                    {meta.lockedNative && (
                                                        <Badge
                                                            variant="neutral"
                                                            label="固定内置引擎"
                                                        />
                                                    )}
                                                    {meta.requiresStructuredOutput && (
                                                        <Badge
                                                            variant="info"
                                                            label="仅限结构化输出内核"
                                                        />
                                                    )}
                                                    {needsAuth && (
                                                        <Badge
                                                            variant="warning"
                                                            label="未授权"
                                                        />
                                                    )}
                                                </HStack>
                                            </HStack>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                {meta.description}
                                            </Text>
                                            <HStack
                                                gap={2}
                                                wrap="wrap"
                                                vAlign="end"
                                                width="100%"
                                            >
                                                {!meta.lockedNative && (
                                                    <Selector
                                                        label={`${meta.label}执行引擎`}
                                                        value={kernelType}
                                                        isDisabled={saving}
                                                        options={kernelChoices.map(
                                                            (k) => ({
                                                                value: k.type,
                                                                label:
                                                                    k.display_name ||
                                                                    kernelDisplayName(
                                                                        k.type,
                                                                    ),
                                                            }),
                                                        )}
                                                        onChange={(val) => {
                                                            if (val)
                                                                updateRole(
                                                                    role,
                                                                    {
                                                                        kernel_type:
                                                                            val,
                                                                    },
                                                                );
                                                        }}
                                                    />
                                                )}
                                                {models.length > 0 && (
                                                    <Selector
                                                        label={`${meta.label}模型`}
                                                        value={
                                                            draft?.model_id ||
                                                            models[0].id
                                                        }
                                                        isDisabled={saving}
                                                        options={models.map(
                                                            (m) => ({
                                                                value: m.id,
                                                                label:
                                                                    m.name ||
                                                                    m.id,
                                                            }),
                                                        )}
                                                        onChange={(val) => {
                                                            if (val)
                                                                updateRole(
                                                                    role,
                                                                    {
                                                                        model_id:
                                                                            val,
                                                                    },
                                                                );
                                                        }}
                                                    />
                                                )}
                                                {efforts.length > 0 && (
                                                    <Selector
                                                        label="思考力度"
                                                        value={
                                                            draft?.reasoning_effort ||
                                                            efforts[0]
                                                        }
                                                        isDisabled={saving}
                                                        options={efforts.map(
                                                            (eff) => ({
                                                                value: eff,
                                                                label:
                                                                    REASONING_EFFORT_LABELS[
                                                                        eff
                                                                    ] || eff,
                                                            }),
                                                        )}
                                                        onChange={(val) => {
                                                            if (val)
                                                                updateRole(
                                                                    role,
                                                                    {
                                                                        reasoning_effort:
                                                                            val,
                                                                    },
                                                                );
                                                        }}
                                                    />
                                                )}
                                            </HStack>
                                            {currentModel?.fast_mode_supported && (
                                                <CheckboxInput
                                                    label="启用快速模式（Fast Mode）"
                                                    value={Boolean(
                                                        draft?.fast_mode,
                                                    )}
                                                    isDisabled={saving}
                                                    onChange={(checked) =>
                                                        updateRole(role, {
                                                            fast_mode: checked,
                                                        })
                                                    }
                                                />
                                            )}
                                            {needsAuth && (
                                                <Banner
                                                    status="warning"
                                                    title={`${kernelDisplayName(kernelType)} 尚未完成授权`}
                                                    description="请先在 Agent 设置中完成该外部引擎登录授权，否则编排执行到此角色时会转入需人工处理。"
                                                    endContent={
                                                        <Button
                                                            label="前往授权"
                                                            size="sm"
                                                            variant="secondary"
                                                            onClick={() => {
                                                                onClose();
                                                                onOpenCliAuth();
                                                            }}
                                                        />
                                                    }
                                                />
                                            )}
                                        </VStack>
                                    </Card>
                                );
                            })}
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter hasDivider>
                        <HStack hAlign="end" gap={2} width="100%">
                            <Button
                                label="取消"
                                variant="secondary"
                                isDisabled={saving}
                                onClick={onClose}
                            />
                            <Button
                                label={saving ? "正在保存…" : "保存配置"}
                                variant="primary"
                                isLoading={saving}
                                isDisabled={saving}
                                onClick={handleSave}
                            />
                        </HStack>
                    </LayoutFooter>
                }
            />
        </Dialog>
    );
}
