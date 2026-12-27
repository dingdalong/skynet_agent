import {
    Fragment,
    useCallback,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
    type CSSProperties,
} from "react";
import {
    Badge,
    Button,
    Center,
    Divider,
    HStack,
    Icon,
    IconButton,
    List,
    ListItem,
    Popover,
    ScrollableArea,
    SegmentedControl,
    SegmentedControlItem,
    Slider,
    Text,
    Tooltip,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    BoltIcon as BoltOutlineIcon,
    ChevronLeftIcon,
    ChevronRightIcon,
} from "@heroicons/react/24/outline";
import { BoltIcon as BoltSolidIcon } from "@heroicons/react/24/solid";
import {
    activeFastMode,
    activeKernelInfo,
    activeKernelModels,
    activeKernelType,
    activeModelId,
    activeReasoningEffort,
    computeContextUsage,
    kernelDisplayName,
    kernelShortLabel,
    modelReasoningEfforts,
    resolveReasoningEffort,
} from "@skynet/agent-client/selectors";
import type {
    AgentState,
    ChatSession,
    KernelType,
    ModelOption,
    ReasoningEffort,
} from "@skynet/agent-client/types";
import type { Send } from "./Composer";
import {
    formatContextUsageTooltip,
    formatModelCapabilities,
    formatReasoningEffort,
} from "./format";

interface ModelControlProps {
    state: AgentState;
    session?: ChatSession;
    send: Send;
    onOpenCliAuth?: () => void;
}

export function ContextUsageRing({
    state,
    session,
    model,
}: {
    state: Pick<AgentState, "defaultContextWindow">;
    session?: Pick<
        ChatSession,
        "context_tokens" | "context_compaction_tokens" | "context_window"
    >;
    model?: Pick<ModelOption, "context_window">;
}) {
    const usage = computeContextUsage(state, session, model);
    const tooltipText = formatContextUsageTooltip(usage);
    const ringDeg = Number(((usage.ringPercent / 100) * 360).toFixed(2));
    return (
        <Tooltip content={tooltipText} placement="above">
            <Center
                isInline
                width={28}
                height={28}
                tabIndex={0}
                role="meter"
                aria-label="上下文占用比例"
                aria-valuemin={0}
                aria-valuemax={100}
                aria-valuenow={usage.percent}
                aria-valuetext={tooltipText}
                data-agent-context-ring="true"
                data-warning={usage.isWarning ? "true" : undefined}
                style={
                    {
                        "--context-usage-deg": `${ringDeg}deg`,
                    } as CSSProperties
                }
            >
                <Center
                    data-agent-context-ring-graphic="true"
                    width={18}
                    height={18}
                    aria-hidden="true"
                >
                    {null}
                </Center>
            </Center>
        </Tooltip>
    );
}

export function ModelControl({
    state,
    session,
    send,
    onOpenCliAuth,
}: ModelControlProps) {
    const online = state.connection.status === "online";
    const kernelType = activeKernelType(state, session);
    const kernelInfo = activeKernelInfo(state, session);
    const availableModels = activeKernelModels(state, session);
    const isExternal = kernelType !== "native";
    const externalLocked =
        isExternal && kernelInfo?.status === "locked_unconfirmed";
    const externalUnauthorized = isExternal && !kernelInfo?.authorized;
    const canSwitchKernel = !session && (state.kernels?.length ?? 0) > 1;
    const pendingModelChange = Object.values(state.connection.pending).find(
        (item) =>
            session
                ? item.name === "AgentSessionModelSetReq" &&
                  item.target === state.selectedId
                : !isExternal && item.name === "AgentPreferenceSetReq",
    );
    const currentModelId =
        pendingModelChange?.text || activeModelId(state, session);
    const currentModel = availableModels.find(
        (model) => model.id === currentModelId,
    );
    const supportedEfforts = modelReasoningEfforts(currentModel);
    const supportsFastMode = Boolean(currentModel?.fast_mode_supported);
    const committedEffort = resolveReasoningEffort(
        currentModel,
        pendingModelChange?.reasoningEffort ||
            activeReasoningEffort(state, session),
    );
    const committedFastMode = supportsFastMode
        ? typeof pendingModelChange?.fastMode === "boolean"
            ? pendingModelChange.fastMode
            : activeFastMode(state, session, currentModel)
        : false;
    const hasTuningView = supportedEfforts.length > 0 || supportsFastMode;
    const busy = Boolean(pendingModelChange);
    const popoverDisabled = Boolean(session?.read_only) || !online;
    const isDisabled = popoverDisabled || busy;
    const disabledMessage = session?.read_only
        ? "只读会话不可切换模型"
        : !online
          ? "未连接时无法切换模型"
          : busy
            ? "正在切换模型…"
            : undefined;

    const [open, setOpen] = useState(false);
    const [view, setView] = useState<"effort" | "models">("effort");
    const [draftEffort, setDraftEffort] = useState<ReasoningEffort | "">(
        committedEffort,
    );
    const cancelledRef = useRef(false);

    useLayoutEffect(() => {
        setDraftEffort(committedEffort);
    }, [committedEffort, currentModelId]);

    useLayoutEffect(() => {
        if (popoverDisabled && open) {
            cancelledRef.current = true;
            setOpen(false);
            setDraftEffort(committedEffort);
        }
    }, [committedEffort, open, popoverDisabled]);

    useEffect(() => {
        return () => {
            cancelledRef.current = true;
        };
    }, []);

    const handleOpenChange = useCallback(
        (nextOpen: boolean) => {
            if (nextOpen) {
                cancelledRef.current = false;
                setDraftEffort(committedEffort);
                setView(hasTuningView ? "effort" : "models");
                setOpen(true);
            } else {
                cancelledRef.current = true;
                setOpen(false);
                setDraftEffort(committedEffort);
            }
        },
        [committedEffort, hasTuningView],
    );

    const activeEffort =
        draftEffort && supportedEfforts.includes(draftEffort)
            ? draftEffort
            : committedEffort;
    const activeIndex = Math.max(
        0,
        activeEffort ? supportedEfforts.indexOf(activeEffort) : 0,
    );
    const displayEffortLabel = formatReasoningEffort(activeEffort);
    const triggerEffortLabel = formatReasoningEffort(committedEffort);
    const kernelBadgeLabel = kernelShortLabel(kernelType);
    const modelLabel = isExternal
        ? externalLocked
            ? `${kernelBadgeLabel} · 已锁定`
            : externalUnauthorized
              ? `${kernelBadgeLabel} · 未授权`
              : currentModel?.name
                ? `${kernelBadgeLabel} · ${currentModel.name}`
                : kernelDisplayName(kernelType, state.kernels)
        : (currentModel?.name ??
          (availableModels.length ? "请选择模型" : "等待模型"));

    const handleSliderChange = useCallback(
        (value: number | [number, number]) => {
            const index = Array.isArray(value) ? value[0] : value;
            const next = supportedEfforts[Math.round(index)];
            if (next) {
                cancelledRef.current = false;
                setDraftEffort(next);
            }
        },
        [supportedEfforts],
    );

    const handleSliderCommit = useCallback(
        (value: number | [number, number]) => {
            if (cancelledRef.current || isDisabled || !currentModel) return;
            const index = Array.isArray(value) ? value[0] : value;
            const next = supportedEfforts[Math.round(index)];
            if (!next) return;
            setDraftEffort(next);
            if (next === committedEffort) return;
            void send("model.select", {
                id: currentModel.id,
                reasoningEffort: next,
            });
        },
        [committedEffort, currentModel, isDisabled, send, supportedEfforts],
    );

    const handleToggleFastMode = useCallback(() => {
        if (isDisabled || !currentModel || !supportsFastMode) return;
        void send("model.select", {
            id: currentModel.id,
            reasoningEffort: committedEffort,
            fastMode: !committedFastMode,
        });
    }, [
        committedEffort,
        committedFastMode,
        currentModel,
        isDisabled,
        send,
        supportsFastMode,
    ]);

    const handlePickModel = useCallback(
        (model: ModelOption) => {
            const nextSupported = modelReasoningEfforts(model);
            const nextHasTuning =
                nextSupported.length > 0 || Boolean(model.fast_mode_supported);
            if (model.id !== currentModelId) {
                void send("model.select", { id: model.id });
            }
            if (nextHasTuning) {
                setView("effort");
            } else {
                setOpen(false);
            }
        },
        [currentModelId, send],
    );

    const handlePickKernel = useCallback(
        (nextKernel: string) => {
            if (session || nextKernel === kernelType) return;
            void send("kernel.select", {
                kernel_type: nextKernel as KernelType,
            });
            setView("models");
        },
        [kernelType, send, session],
    );

    const showEffortView =
        view === "effort" &&
        hasTuningView &&
        !externalUnauthorized &&
        !externalLocked;
    const showContextRing = Boolean(!isExternal && (currentModel || session));
    const modelGroups = useMemo(() => {
        const order: { key: string; name: string; models: ModelOption[] }[] =
            [];
        const byKey = new Map<
            string,
            { key: string; name: string; models: ModelOption[] }
        >();
        for (const model of availableModels) {
            const key = model.provider_id || "";
            let group = byKey.get(key);
            if (!group) {
                group = {
                    key,
                    name: model.provider_name || "",
                    models: [],
                };
                byKey.set(key, group);
                order.push(group);
            }
            group.models.push(model);
        }
        return order;
    }, [availableModels]);
    const showProviderGroups =
        !isExternal && modelGroups.some((group) => group.name);

    return (
        <HStack
            gap={1.5}
            vAlign="center"
            data-agent-model-controls="true"
            style={{ minWidth: 0, flexShrink: 1 }}
        >
            {showContextRing && (
                <ContextUsageRing
                    state={state}
                    session={session}
                    model={currentModel}
                />
            )}
            <Popover
                presentation="adaptive"
                placement="above"
                alignment="end"
                label="模型与思考深度"
                width={304}
                padding={3}
                isEnabled={!popoverDisabled}
                isOpen={open && !popoverDisabled}
                onOpenChange={handleOpenChange}
                content={
                    showEffortView ? (
                        <VStack
                            gap={3}
                            width="100%"
                            hAlign="center"
                            data-agent-model-popover="effort"
                        >
                            <HStack
                                width="100%"
                                vAlign="start"
                                hAlign="between"
                                gap={1}
                            >
                                {supportsFastMode ? (
                                    <IconButton
                                        data-agent-fast-mode-toggle="true"
                                        data-fast-mode-active={
                                            committedFastMode ? "true" : "false"
                                        }
                                        label={
                                            committedFastMode
                                                ? "关闭快速模式"
                                                : "开启快速模式"
                                        }
                                        tooltip={
                                            committedFastMode
                                                ? "快速模式已开启（更高响应速度与额度消耗，点击关闭）"
                                                : "开启快速模式（更高响应速度与额度消耗）"
                                        }
                                        size="sm"
                                        variant={
                                            committedFastMode
                                                ? "secondary"
                                                : "ghost"
                                        }
                                        icon={
                                            <Icon
                                                icon={
                                                    committedFastMode
                                                        ? BoltSolidIcon
                                                        : BoltOutlineIcon
                                                }
                                                size="sm"
                                                color={
                                                    committedFastMode
                                                        ? "accent"
                                                        : "secondary"
                                                }
                                            />
                                        }
                                        isDisabled={isDisabled}
                                        onClick={handleToggleFastMode}
                                    />
                                ) : (
                                    <Center
                                        width={28}
                                        aria-hidden="true"
                                        style={{ flexShrink: 0 }}
                                    >
                                        {null}
                                    </Center>
                                )}
                                <Button
                                    data-agent-model-switch="true"
                                    label={`切换模型，当前为 ${currentModel?.name ?? ""}`}
                                    variant="secondary"
                                    size="sm"
                                    onClick={() => setView("models")}
                                >
                                    <VStack
                                        gap={0.5}
                                        hAlign="center"
                                        style={{ minWidth: 0 }}
                                    >
                                        <Text
                                            size="lg"
                                            weight="semibold"
                                            data-agent-effort-heading="true"
                                        >
                                            {displayEffortLabel ||
                                                (committedFastMode
                                                    ? "快速模式"
                                                    : "标准模式")}
                                        </Text>
                                        <HStack
                                            gap={0.5}
                                            vAlign="center"
                                            style={{ minWidth: 0 }}
                                        >
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                maxLines={1}
                                                style={{ minWidth: 0 }}
                                            >
                                                {currentModel?.name ?? ""}
                                            </Text>
                                            <Icon
                                                icon={ChevronRightIcon}
                                                size="sm"
                                                color="secondary"
                                                style={{ flexShrink: 0 }}
                                            />
                                        </HStack>
                                    </VStack>
                                </Button>
                                <Center
                                    width={28}
                                    aria-hidden="true"
                                    style={{ flexShrink: 0 }}
                                >
                                    {null}
                                </Center>
                            </HStack>
                            {supportedEfforts.length >= 2 && (
                                <VStack
                                    width="100%"
                                    data-agent-effort-slider-wrap="true"
                                    data-effort-index={String(activeIndex)}
                                >
                                    <Slider
                                        containerClassName="agent-effort-slider"
                                        label="思考深度"
                                        isLabelHidden
                                        width="100%"
                                        min={0}
                                        max={supportedEfforts.length - 1}
                                        step={1}
                                        value={activeIndex}
                                        valueDisplay="none"
                                        marks={supportedEfforts.map(
                                            (_, index) => ({
                                                value: index,
                                            }),
                                        )}
                                        formatValue={(index) =>
                                            formatReasoningEffort(
                                                supportedEfforts[
                                                    Math.round(index)
                                                ],
                                            )
                                        }
                                        isDisabled={isDisabled}
                                        onChange={handleSliderChange}
                                        onChangeEnd={handleSliderCommit}
                                    />
                                </VStack>
                            )}
                        </VStack>
                    ) : (
                        <VStack
                            gap={2}
                            width="100%"
                            data-agent-model-popover="models"
                        >
                            <HStack
                                gap={2}
                                hAlign="between"
                                vAlign="center"
                                width="100%"
                            >
                                <HStack gap={1} vAlign="center">
                                    {hasTuningView && (
                                        <IconButton
                                            label="返回思考深度"
                                            tooltip="返回思考深度"
                                            size="sm"
                                            variant="ghost"
                                            icon={
                                                <Icon
                                                    icon={ChevronLeftIcon}
                                                    size="sm"
                                                />
                                            }
                                            onClick={() => setView("effort")}
                                        />
                                    )}
                                    <Text
                                        size="sm"
                                        weight="semibold"
                                        color="primary"
                                    >
                                        {canSwitchKernel
                                            ? "引擎与模型"
                                            : "选择模型"}
                                    </Text>
                                    {session && isExternal && (
                                        <Badge
                                            variant="info"
                                            label={kernelShortLabel(kernelType)}
                                        />
                                    )}
                                </HStack>
                                <IconButton
                                    label="刷新模型"
                                    tooltip="刷新模型"
                                    icon={
                                        <Icon
                                            icon={ArrowPathIcon}
                                            size="sm"
                                            className={
                                                state.syncing
                                                    ? "skynet-spin"
                                                    : undefined
                                            }
                                        />
                                    }
                                    size="sm"
                                    variant="ghost"
                                    isDisabled={state.syncing}
                                    onClick={() => void send("models.refresh")}
                                />
                            </HStack>
                            {canSwitchKernel && (
                                <SegmentedControl
                                    label="选择执行引擎"
                                    size="sm"
                                    layout="fill"
                                    value={kernelType}
                                    onChange={handlePickKernel}
                                >
                                    <SegmentedControlItem
                                        value="native"
                                        label="内置"
                                    />
                                    <SegmentedControlItem
                                        value="agy"
                                        label="Antigravity"
                                    />
                                    <SegmentedControlItem
                                        value="codex"
                                        label="Codex"
                                    />
                                </SegmentedControl>
                            )}
                            <Divider variant="subtle" />
                            <ScrollableArea
                                axis="block"
                                overscroll="contain"
                                label="可用模型列表"
                                width="100%"
                                style={{ maxHeight: 260 }}
                            >
                                {externalLocked || externalUnauthorized ? (
                                    <VStack
                                        gap={2}
                                        padding={1}
                                        width="100%"
                                        data-agent-kernel-auth-prompt={
                                            kernelType
                                        }
                                    >
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            {externalLocked
                                                ? kernelInfo?.message ||
                                                  "Codex 旧沙盒未确认，需先检查并销毁后才能使用。"
                                                : `尚未完成 ${kernelDisplayName(kernelType, state.kernels)} 授权。`}
                                        </Text>
                                        {onOpenCliAuth && (
                                            <Button
                                                label={
                                                    externalLocked
                                                        ? "前往检查并解锁"
                                                        : "前往外部引擎授权"
                                                }
                                                size="sm"
                                                variant="primary"
                                                onClick={() => {
                                                    setOpen(false);
                                                    onOpenCliAuth();
                                                }}
                                            />
                                        )}
                                    </VStack>
                                ) : availableModels.length ? (
                                    showProviderGroups ? (
                                        <VStack
                                            gap={2}
                                            width="100%"
                                            data-agent-model-list="true"
                                        >
                                            {modelGroups.map(
                                                (group, groupIndex) => (
                                                    <Fragment
                                                        key={
                                                            group.key ||
                                                            `group-${groupIndex}`
                                                        }
                                                    >
                                                        {groupIndex > 0 && (
                                                            <Divider variant="subtle" />
                                                        )}
                                                        <VStack
                                                            gap={1}
                                                            width="100%"
                                                            data-agent-model-group={
                                                                group.key ||
                                                                "default"
                                                            }
                                                        >
                                                            <Text
                                                                type="supporting"
                                                                weight="semibold"
                                                                color="secondary"
                                                                maxLines={1}
                                                                data-agent-model-group-label="true"
                                                            >
                                                                {group.name ||
                                                                    "其他模型"}
                                                            </Text>
                                                            <List
                                                                density="compact"
                                                                edge="flush"
                                                            >
                                                                {group.models.map(
                                                                    (model) => (
                                                                        <ListItem
                                                                            key={
                                                                                model.id
                                                                            }
                                                                            data-agent-model-option={
                                                                                model.id
                                                                            }
                                                                            label={
                                                                                model.name
                                                                            }
                                                                            description={formatModelCapabilities(
                                                                                model,
                                                                            )}
                                                                            isSelected={
                                                                                model.id ===
                                                                                currentModelId
                                                                            }
                                                                            isDisabled={
                                                                                busy
                                                                            }
                                                                            endContent={
                                                                                model.id ===
                                                                                currentModelId ? (
                                                                                    <Icon
                                                                                        icon="check"
                                                                                        size="sm"
                                                                                        color="accent"
                                                                                        label="当前模型"
                                                                                    />
                                                                                ) : undefined
                                                                            }
                                                                            onClick={() =>
                                                                                handlePickModel(
                                                                                    model,
                                                                                )
                                                                            }
                                                                        />
                                                                    ),
                                                                )}
                                                            </List>
                                                        </VStack>
                                                    </Fragment>
                                                ),
                                            )}
                                        </VStack>
                                    ) : (
                                        <List
                                            density="compact"
                                            edge="flush"
                                            data-agent-model-list="true"
                                        >
                                            {availableModels.map((model) => (
                                                <ListItem
                                                    key={model.id}
                                                    data-agent-model-option={
                                                        model.id
                                                    }
                                                    label={model.name}
                                                    description={formatModelCapabilities(
                                                        model,
                                                    )}
                                                    isSelected={
                                                        model.id ===
                                                        currentModelId
                                                    }
                                                    isDisabled={busy}
                                                    endContent={
                                                        model.id ===
                                                        currentModelId ? (
                                                            <Icon
                                                                icon="check"
                                                                size="sm"
                                                                color="accent"
                                                                label="当前模型"
                                                            />
                                                        ) : undefined
                                                    }
                                                    onClick={() =>
                                                        handlePickModel(model)
                                                    }
                                                />
                                            ))}
                                        </List>
                                    )
                                ) : (
                                    <List
                                        density="compact"
                                        edge="flush"
                                        data-agent-model-list="true"
                                    >
                                        <ListItem
                                            label={
                                                isExternal
                                                    ? "将使用引擎默认模型"
                                                    : "暂无可用模型"
                                            }
                                            isDisabled
                                        />
                                    </List>
                                )}
                            </ScrollableArea>
                        </VStack>
                    )
                }
            >
                <Button
                    data-agent-model-trigger="true"
                    label="选择模型"
                    variant="secondary"
                    size="sm"
                    tooltip={
                        disabledMessage ??
                        (currentModel
                            ? [
                                  currentModel.name,
                                  triggerEffortLabel
                                      ? `思考深度：${triggerEffortLabel}`
                                      : "",
                                  committedFastMode ? "快速模式已开启" : "",
                              ]
                                  .filter(Boolean)
                                  .join(" · ")
                            : undefined)
                    }
                    isLoading={busy}
                    isDisabled={popoverDisabled}
                >
                    <HStack
                        gap={1.5}
                        vAlign="center"
                        style={{ minWidth: 0, maxWidth: "100%" }}
                    >
                        {committedFastMode && (
                            <Icon
                                icon={BoltSolidIcon}
                                size="sm"
                                color="accent"
                                label="快速模式已开启"
                                data-agent-model-fast-badge="true"
                                style={{ flexShrink: 0 }}
                            />
                        )}
                        <Text
                            size="sm"
                            weight="medium"
                            color="primary"
                            maxLines={1}
                            style={{ minWidth: 0 }}
                        >
                            {modelLabel}
                        </Text>
                        {triggerEffortLabel && (
                            <Text
                                size="sm"
                                color="secondary"
                                data-agent-model-effort="true"
                                style={{ flexShrink: 0 }}
                            >
                                {triggerEffortLabel}
                            </Text>
                        )}
                    </HStack>
                </Button>
            </Popover>
        </HStack>
    );
}
