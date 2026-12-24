import { Fragment, useId, useRef, useState, type SubmitEvent } from "react";
import {
    Badge,
    Button,
    Card,
    CheckboxList,
    CheckboxListItem,
    Divider,
    HStack,
    Heading,
    Icon,
    RadioList,
    RadioListItem,
    ScrollableArea,
    StatusDot,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import { ExclamationCircleIcon } from "@heroicons/react/24/outline";
import {
    MAX_QUESTION_OTHER_TEXT_BYTES,
    utf8ByteLength,
} from "@skynet/agent-client/selectors";
import type {
    PendingQuestion,
    QuestionAnswer,
} from "@skynet/agent-client/types";
import { useImeCompositionGuard } from "./AgentSurface";

export function QuestionCard({
    question,
    disabled,
    submitting,
    onSubmit,
}: {
    question: PendingQuestion;
    disabled: boolean;
    submitting: boolean;
    onSubmit: (answers: QuestionAnswer[]) => void;
}) {
    const headingId = useId();
    const [selections, setSelections] = useState<Record<string, string[]>>({});
    const [otherTexts, setOtherTexts] = useState<Record<string, string>>({});
    const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({});
    const [formError, setFormError] = useState("");
    const cardRef = useRef<HTMLDivElement>(null);
    const imeGuard = useImeCompositionGuard();
    const busy = disabled || submitting;

    function clearError(questionId: string) {
        setFormError("");
        setFieldErrors((current) => {
            if (!current[questionId]) return current;
            const next = { ...current };
            delete next[questionId];
            return next;
        });
    }

    function setSingleSelection(questionId: string, value: string) {
        clearError(questionId);
        setSelections((current) => ({
            ...current,
            [questionId]: value ? [value] : [],
        }));
    }

    function setMultiSelection(questionId: string, values: string[]) {
        clearError(questionId);
        setSelections((current) => ({
            ...current,
            [questionId]: values,
        }));
    }

    function setOtherText(questionId: string, value: string) {
        clearError(questionId);
        setOtherTexts((current) => ({
            ...current,
            [questionId]: value,
        }));
    }

    function handleSubmit(event: SubmitEvent<HTMLElement>) {
        event.preventDefault();
        if (busy) return;
        const nextErrors: Record<string, string> = {};
        const answers: QuestionAnswer[] = [];
        for (const item of question.questions) {
            const selected = selections[item.id] ?? [];
            const otherText = (otherTexts[item.id] ?? "").trim();
            if (selected.length === 0 && !otherText) {
                nextErrors[item.id] =
                    "请至少选择一个选项，或在下方填写补充说明";
                continue;
            }
            if (utf8ByteLength(otherText) > MAX_QUESTION_OTHER_TEXT_BYTES) {
                nextErrors[item.id] = "补充说明过长，请精简后再提交";
                continue;
            }
            answers.push({
                question_id: item.id,
                selected,
                other_text: otherText,
            });
        }
        if (Object.keys(nextErrors).length > 0) {
            setFieldErrors(nextErrors);
            setFormError("请先完成所有待确认问题后再提交");
            requestAnimationFrame(() => {
                cardRef.current
                    ?.querySelector<HTMLElement>('[data-question-error="true"]')
                    ?.scrollIntoView({ block: "nearest" });
            });
            return;
        }
        setFieldErrors({});
        setFormError("");
        onSubmit(answers);
    }

    return (
        <Card
            ref={cardRef}
            padding={3}
            width="100%"
            className="agent-question-card"
            data-agent-question-card="true"
        >
            <VStack
                as="form"
                aria-labelledby={headingId}
                gap={2}
                width="100%"
                onSubmit={handleSubmit}
                onCompositionStartCapture={imeGuard.onCompositionStartCapture}
                onCompositionEndCapture={imeGuard.onCompositionEndCapture}
            >
                <HStack
                    gap={2}
                    hAlign="between"
                    vAlign="center"
                    wrap="wrap"
                    style={{ flexShrink: 0 }}
                >
                    <HStack gap={2} vAlign="center" style={{ minWidth: 0 }}>
                        <StatusDot
                            variant="accent"
                            isPulsing={!busy}
                            label="等待确认"
                        />
                        <Heading id={headingId} level={4}>
                            Agent 需要你确认
                        </Heading>
                    </HStack>
                    <Badge
                        variant="info"
                        label={
                            question.questions.length > 1
                                ? `共 ${question.questions.length} 题`
                                : "等待确认"
                        }
                    />
                </HStack>
                {formError && (
                    <HStack
                        role="alert"
                        data-agent-question-error="true"
                        gap={1.5}
                        vAlign="center"
                        paddingInline={2}
                        paddingBlock={1}
                        width="100%"
                        style={{ flexShrink: 0 }}
                    >
                        <Icon
                            icon={ExclamationCircleIcon}
                            size="sm"
                            color="error"
                            style={{ flexShrink: 0 }}
                        />
                        <Text type="supporting" weight="medium" color="inherit">
                            {formError}
                        </Text>
                    </HStack>
                )}
                <Divider variant="subtle" style={{ flexShrink: 0 }} />
                <ScrollableArea
                    label="待确认问题"
                    overscroll="contain"
                    className="agent-question-scroll"
                >
                    <VStack gap={3} width="100%">
                        {question.questions.map((item, index) => {
                            const selected = selections[item.id] ?? [];
                            const otherText = otherTexts[item.id] ?? "";
                            const error = fieldErrors[item.id];
                            const questionLabel =
                                question.questions.length > 1
                                    ? `${index + 1}. ${item.question}`
                                    : item.question;
                            return (
                                <Fragment key={item.id}>
                                    {index > 0 && <Divider variant="subtle" />}
                                    <VStack
                                        gap={2}
                                        width="100%"
                                        data-question-error={
                                            error ? "true" : undefined
                                        }
                                    >
                                        {item.multi_select ? (
                                            <CheckboxList
                                                label={questionLabel}
                                                description="可多选"
                                                value={selected}
                                                onChange={(values) =>
                                                    setMultiSelection(
                                                        item.id,
                                                        values,
                                                    )
                                                }
                                                isDisabled={busy}
                                                status={
                                                    error
                                                        ? {
                                                              type: "error",
                                                              message: error,
                                                          }
                                                        : undefined
                                                }
                                                width="100%"
                                            >
                                                {item.options.map((option) => (
                                                    <CheckboxListItem
                                                        key={option.label}
                                                        label={option.label}
                                                        value={option.label}
                                                        description={
                                                            option.description ? (
                                                                <Text
                                                                    type="supporting"
                                                                    color="secondary"
                                                                >
                                                                    {
                                                                        option.description
                                                                    }
                                                                </Text>
                                                            ) : undefined
                                                        }
                                                    />
                                                ))}
                                            </CheckboxList>
                                        ) : (
                                            <RadioList
                                                label={questionLabel}
                                                value={selected[0] ?? ""}
                                                onChange={(value) =>
                                                    setSingleSelection(
                                                        item.id,
                                                        value,
                                                    )
                                                }
                                                htmlName={`ask-user-${question.call_id}-${item.id}`}
                                                isDisabled={busy}
                                                status={
                                                    error
                                                        ? {
                                                              type: "error",
                                                              message: error,
                                                          }
                                                        : undefined
                                                }
                                                width="100%"
                                            >
                                                {item.options.map((option) => (
                                                    <RadioListItem
                                                        key={option.label}
                                                        label={option.label}
                                                        value={option.label}
                                                        description={
                                                            option.description ? (
                                                                <Text
                                                                    type="supporting"
                                                                    color="secondary"
                                                                >
                                                                    {
                                                                        option.description
                                                                    }
                                                                </Text>
                                                            ) : undefined
                                                        }
                                                    />
                                                ))}
                                            </RadioList>
                                        )}
                                        <TextInput
                                            label="其他补充"
                                            isOptional
                                            size="sm"
                                            width="100%"
                                            placeholder="可补充细节，或不选预设项直接填写你的想法…"
                                            value={otherText}
                                            onChange={(value) =>
                                                setOtherText(item.id, value)
                                            }
                                            isDisabled={busy}
                                            onKeyDown={(event) => {
                                                if (
                                                    event.key === "Enter" &&
                                                    imeGuard.isImeComposingEvent(
                                                        event,
                                                    )
                                                ) {
                                                    event.preventDefault();
                                                }
                                            }}
                                        />
                                    </VStack>
                                </Fragment>
                            );
                        })}
                    </VStack>
                </ScrollableArea>
                <Divider variant="subtle" style={{ flexShrink: 0 }} />
                <HStack
                    gap={2}
                    hAlign="between"
                    vAlign="center"
                    wrap="wrap"
                    style={{ flexShrink: 0 }}
                >
                    <Text
                        type="supporting"
                        color="secondary"
                        data-question-footer-hint="true"
                    >
                        提交后 Agent 将按你的选择继续执行
                    </Text>
                    <Button
                        type="submit"
                        variant="primary"
                        size="sm"
                        label="提交回答"
                        isLoading={submitting}
                        isDisabled={disabled}
                        style={{ marginInlineStart: "auto", flexShrink: 0 }}
                    />
                </HStack>
            </VStack>
        </Card>
    );
}
