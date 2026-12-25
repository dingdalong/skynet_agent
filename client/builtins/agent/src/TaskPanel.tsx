import { Fragment } from "react";
import {
    Badge,
    Button,
    Card,
    Divider,
    HStack,
    Icon,
    IconButton,
    StatusDot,
    Text,
    VStack,
} from "@astryxdesign/core";
import { DocumentTextIcon, StopCircleIcon } from "@heroicons/react/24/outline";
import type { AgentTask } from "@skynet/agent-client/types";
import {
    formatTaskDuration,
    formatTaskKind,
    formatTaskStatus,
    truncateLine,
} from "./format";

function taskDotVariant(
    status: AgentTask["status"],
): "accent" | "success" | "error" | "warning" | "neutral" {
    if (status === "running") return "accent";
    if (status === "completed") return "success";
    if (status === "failed") return "error";
    if (status === "interrupted") return "warning";
    return "neutral";
}

export interface TaskPanelProps {
    tasks: ReadonlyArray<AgentTask>;
    projectId?: string;
    online?: boolean;
    canCancel?: boolean;
    cancellingTaskIds?: ReadonlySet<string>;
    onPreviewOutput?: (task: AgentTask) => void;
    onCancelTask?: (task: AgentTask) => void;
}

export function TaskPanel({
    tasks,
    projectId,
    online = true,
    canCancel = false,
    cancellingTaskIds,
    onPreviewOutput,
    onCancelTask,
}: TaskPanelProps) {
    if (!tasks.length) return null;
    const runningCount = tasks.filter(
        (task) => task.status === "running",
    ).length;

    return (
        <Card
            variant="muted"
            padding={3}
            width="100%"
            data-agent-task-panel="true"
        >
            <VStack gap={2} width="100%">
                <HStack
                    hAlign="between"
                    vAlign="center"
                    gap={2}
                    width="100%"
                    wrap="wrap"
                >
                    <HStack gap={1.5} vAlign="center">
                        <Text
                            type="supporting"
                            weight="semibold"
                            color="secondary"
                        >
                            协作任务
                        </Text>
                        <Badge
                            variant="neutral"
                            label={tasks.length.toLocaleString("zh-CN")}
                            style={{ fontVariantNumeric: "tabular-nums" }}
                        />
                    </HStack>
                    {runningCount > 0 && (
                        <Text
                            type="supporting"
                            color="secondary"
                            hasTabularNumbers
                        >
                            {`${runningCount.toLocaleString("zh-CN")} 个运行中`}
                        </Text>
                    )}
                </HStack>

                <Divider variant="subtle" />

                <VStack gap={2} width="100%">
                    {tasks.map((task, index) => {
                        const isRunning = task.status === "running";
                        const isCancelling = Boolean(
                            cancellingTaskIds?.has(task.id),
                        );
                        const statusLabel =
                            isRunning && isCancelling
                                ? "取消中"
                                : formatTaskStatus(task.status);
                        const kindLabel = formatTaskKind(task.kind);
                        const duration = formatTaskDuration(
                            task.created_at,
                            task.finished_at,
                        );
                        const hasOutput = Boolean(
                            projectId && task.output_path,
                        );
                        const showCancel = Boolean(
                            isRunning && canCancel && onCancelTask,
                        );
                        const summaryText = task.error
                            ? truncateLine(task.error, 120)
                            : task.summary
                              ? truncateLine(task.summary, 120)
                              : "";
                        const isErrorText = Boolean(
                            task.error &&
                            (task.status === "failed" ||
                                task.status === "interrupted"),
                        );

                        return (
                            <Fragment key={`${task.id}:${task.turn_count}`}>
                                {index > 0 && <Divider variant="subtle" />}
                                <HStack
                                    gap={2}
                                    vAlign="start"
                                    hAlign="between"
                                    width="100%"
                                    data-agent-task-row={task.id}
                                    data-agent-task-status={
                                        isRunning && isCancelling
                                            ? "cancelling"
                                            : task.status
                                    }
                                >
                                    <VStack
                                        gap={1}
                                        style={{ flex: 1, minWidth: 0 }}
                                    >
                                        <HStack
                                            gap={1.5}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            <HStack
                                                gap={1}
                                                vAlign="center"
                                                data-agent-task-status-slot="true"
                                            >
                                                <StatusDot
                                                    variant={
                                                        isRunning &&
                                                        isCancelling
                                                            ? "warning"
                                                            : taskDotVariant(
                                                                  task.status,
                                                              )
                                                    }
                                                    isPulsing={isRunning}
                                                    label={statusLabel}
                                                />
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    maxLines={1}
                                                >
                                                    {statusLabel}
                                                </Text>
                                            </HStack>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                {kindLabel}
                                            </Text>
                                            <Text
                                                weight="medium"
                                                maxLines={2}
                                                style={{ minWidth: 0 }}
                                            >
                                                {task.title || task.id}
                                            </Text>
                                            {task.turn_count > 1 && (
                                                <Badge
                                                    variant="neutral"
                                                    label={`第 ${task.turn_count} 轮`}
                                                    style={{
                                                        fontVariantNumeric:
                                                            "tabular-nums",
                                                    }}
                                                />
                                            )}
                                            {duration && (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    hasTabularNumbers
                                                >
                                                    {duration}
                                                </Text>
                                            )}
                                            {task.kind === "command" &&
                                                task.exit_code !== undefined &&
                                                task.exit_code !== 0 && (
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        hasTabularNumbers
                                                    >
                                                        {`退出码 ${task.exit_code}`}
                                                    </Text>
                                                )}
                                        </HStack>
                                        {summaryText && (
                                            <Text
                                                type="supporting"
                                                color={
                                                    isErrorText
                                                        ? "primary"
                                                        : "secondary"
                                                }
                                                maxLines={2}
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {summaryText}
                                            </Text>
                                        )}
                                    </VStack>

                                    {(hasOutput || showCancel) && (
                                        <HStack
                                            gap={1}
                                            vAlign="center"
                                            style={{ flexShrink: 0 }}
                                        >
                                            {hasOutput && onPreviewOutput && (
                                                <Button
                                                    data-agent-task-preview={
                                                        task.id
                                                    }
                                                    size="sm"
                                                    variant="ghost"
                                                    label={
                                                        task.kind === "command"
                                                            ? "查看日志"
                                                            : "查看报告"
                                                    }
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                DocumentTextIcon
                                                            }
                                                            size="sm"
                                                        />
                                                    }
                                                    isDisabled={!online}
                                                    onClick={() =>
                                                        onPreviewOutput(task)
                                                    }
                                                />
                                            )}
                                            {showCancel && (
                                                <IconButton
                                                    data-agent-task-cancel={
                                                        task.id
                                                    }
                                                    size="sm"
                                                    variant="ghost"
                                                    label={`停止任务 ${task.title || task.id}`}
                                                    tooltip="停止此任务"
                                                    isDisabled={
                                                        !online || isCancelling
                                                    }
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                StopCircleIcon
                                                            }
                                                            size="sm"
                                                        />
                                                    }
                                                    onClick={() =>
                                                        onCancelTask?.(task)
                                                    }
                                                />
                                            )}
                                        </HStack>
                                    )}
                                </HStack>
                            </Fragment>
                        );
                    })}
                </VStack>
            </VStack>
        </Card>
    );
}
