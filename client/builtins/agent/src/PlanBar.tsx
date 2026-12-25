import { useState } from "react";
import {
    Badge,
    Card,
    Collapsible,
    HStack,
    List,
    ListItem,
    ScrollableArea,
    StatusDot,
    Text,
    VStack,
} from "@astryxdesign/core";
import type { PlanStep } from "@skynet/agent-client/types";
import { summarizePlanSteps } from "./format";

function stepDot(status: PlanStep["status"]) {
    if (status === "in_progress") {
        return <StatusDot variant="accent" isPulsing label="进行中" />;
    }
    if (status === "done") {
        return <StatusDot variant="success" label="已完成" />;
    }
    if (status === "skipped") {
        return <StatusDot variant="warning" label="已跳过" />;
    }
    return <StatusDot variant="neutral" label="待处理" />;
}

function stepStatusLabel(status: PlanStep["status"]): string {
    if (status === "in_progress") return "进行中";
    if (status === "done") return "已完成";
    if (status === "skipped") return "已跳过";
    return "待处理";
}

export function PlanBar({
    steps,
    waitingSummary,
}: {
    steps: ReadonlyArray<PlanStep> | undefined;
    waitingSummary?: string;
}) {
    const [open, setOpen] = useState(false);
    const trimmedWaiting = (waitingSummary ?? "").trim();
    if (!steps || steps.length === 0) return null;
    const summary = summarizePlanSteps(steps);
    const headline = trimmedWaiting
        ? trimmedWaiting
        : summary.allFinished
          ? "任务计划已全部完成"
          : summary.activeStep
            ? summary.activeStep.title
            : "任务计划";

    return (
        <Card
            variant="muted"
            padding={2}
            width="100%"
            data-agent-plan-bar="true"
            data-agent-waiting-bar={trimmedWaiting ? "true" : undefined}
        >
            <Collapsible
                isOpen={open}
                onOpenChange={setOpen}
                chevronPosition="end"
                trigger={
                    <HStack
                        gap={2}
                        vAlign="center"
                        hAlign="between"
                        width="100%"
                        style={{ minWidth: 0 }}
                    >
                        <HStack
                            gap={1.5}
                            vAlign="center"
                            style={{ minWidth: 0, flex: 1 }}
                        >
                            <StatusDot
                                variant={
                                    trimmedWaiting
                                        ? "accent"
                                        : summary.allFinished
                                          ? "success"
                                          : summary.inProgress > 0
                                            ? "accent"
                                            : "neutral"
                                }
                                isPulsing={
                                    Boolean(trimmedWaiting) ||
                                    (!summary.allFinished &&
                                        summary.inProgress > 0)
                                }
                                label={
                                    trimmedWaiting
                                        ? "等待任务"
                                        : summary.allFinished
                                          ? "已完成"
                                          : "计划进度"
                                }
                            />
                            <Text
                                type="supporting"
                                weight="medium"
                                maxLines={1}
                                style={{ minWidth: 0 }}
                            >
                                {headline}
                            </Text>
                        </HStack>
                        <Badge
                            variant={summary.allFinished ? "success" : "info"}
                            label={`${summary.finished}/${summary.total}`}
                            style={{
                                flexShrink: 0,
                                fontVariantNumeric: "tabular-nums",
                            }}
                        />
                    </HStack>
                }
            >
                {open && (
                    <VStack gap={1} width="100%" paddingBlockStart={1.5}>
                        <ScrollableArea
                            axis="block"
                            overscroll="contain"
                            label="任务计划步骤列表"
                            width="100%"
                            style={{ maxHeight: 200 }}
                        >
                            <List hasDividers edge="flush" density="compact">
                                {steps.map((step, index) => (
                                    <ListItem
                                        key={`${index}:${step.title}`}
                                        label={
                                            <HStack
                                                gap={2}
                                                vAlign="center"
                                                style={{ minWidth: 0 }}
                                            >
                                                {stepDot(step.status)}
                                                <Text
                                                    type="supporting"
                                                    color={
                                                        step.status ===
                                                            "done" ||
                                                        step.status ===
                                                            "skipped"
                                                            ? "secondary"
                                                            : undefined
                                                    }
                                                    weight={
                                                        step.status ===
                                                        "in_progress"
                                                            ? "medium"
                                                            : undefined
                                                    }
                                                    maxLines={2}
                                                >
                                                    {step.title}
                                                </Text>
                                            </HStack>
                                        }
                                        endContent={
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                style={{ flexShrink: 0 }}
                                            >
                                                {stepStatusLabel(step.status)}
                                            </Text>
                                        }
                                    />
                                ))}
                            </List>
                        </ScrollableArea>
                    </VStack>
                )}
            </Collapsible>
        </Card>
    );
}
