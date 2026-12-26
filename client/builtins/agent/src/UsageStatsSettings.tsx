import { useEffect } from "react";
import {
    Badge,
    Banner,
    Card,
    Divider,
    HStack,
    Icon,
    IconButton,
    List,
    ListItem,
    SegmentedControl,
    SegmentedControlItem,
    Text,
    Tooltip,
    VStack,
} from "@astryxdesign/core";
import { ArrowPathIcon } from "@heroicons/react/24/outline";
import type {
    AgentState,
    TokenUsage,
    UsageRange,
    UsageScope,
} from "@skynet/agent-client/types";
import { InfoPopover } from "@skynet/ui";
import { AgentSectionGroup } from "./AgentSurface";
import type { Send } from "./Composer";
import {
    formatCacheHitRate,
    formatCompactTokens,
    formatUsagePurposeLabel,
} from "./format";

function formatMetric(value: number): string {
    return value >= 10000
        ? formatCompactTokens(value)
        : value.toLocaleString("zh-CN");
}

function UsageRowSummary({ usage }: { usage: TokenUsage }) {
    return (
        <HStack
            gap={2}
            vAlign="center"
            wrap="wrap"
            style={{ flexShrink: 0, justifyContent: "flex-end" }}
        >
            <Text type="supporting" color="secondary" hasTabularNumbers>
                入 {formatMetric(usage.input_tokens)}
                {usage.cached_tokens > 0
                    ? `（缓存 ${formatCacheHitRate(usage)}）`
                    : ""}
            </Text>
            <Text type="supporting" color="secondary" hasTabularNumbers>
                出 {formatMetric(usage.output_tokens)}
            </Text>
            <Badge
                variant="neutral"
                label={`${usage.requests.toLocaleString("zh-CN")} 次`}
                style={{ fontVariantNumeric: "tabular-nums" }}
            />
        </HStack>
    );
}

function MetricCard({
    label,
    value,
    meta,
    exactTooltip,
}: {
    label: string;
    value: string;
    meta?: string;
    exactTooltip?: string;
}) {
    const valueNode = (
        <Text size="lg" weight="semibold" hasTabularNumbers>
            {value}
        </Text>
    );
    return (
        <Card
            variant="muted"
            padding={3}
            style={{ flex: "1 1 132px", minWidth: 0 }}
        >
            <VStack gap={1}>
                <HStack hAlign="between" vAlign="center" gap={1.5} width="100%">
                    <Text type="supporting" color="secondary">
                        {label}
                    </Text>
                    {meta && (
                        <Text
                            type="supporting"
                            color="secondary"
                            hasTabularNumbers
                        >
                            {meta}
                        </Text>
                    )}
                </HStack>
                {exactTooltip ? (
                    <Tooltip content={exactTooltip} placement="above">
                        {valueNode}
                    </Tooltip>
                ) : (
                    valueNode
                )}
            </VStack>
        </Card>
    );
}

export function UsageStatsSettings({
    state,
    send,
    isAdmin,
}: {
    state: AgentState;
    send: Send;
    isAdmin: boolean;
}) {
    const online = state.connection.status === "online";
    const stats = state.usageStats;
    const scope: UsageScope = isAdmin && stats?.scope === "all" ? "all" : "me";
    const range: UsageRange = stats?.range ?? "7d";
    const matchesCurrentView = Boolean(
        stats && stats.scope === scope && stats.range === range,
    );
    const displayStats = matchesCurrentView ? stats : undefined;
    const loading = Boolean(
        displayStats?.status === "loading" ||
        (online && (!stats || !matchesCurrentView)),
    );

    useEffect(() => {
        if (!online) return;
        if (!stats || stats.status === "idle" || stats.scope !== scope) {
            void send("usage.load", { scope, range });
        }
    }, [online, range, scope, send, stats]);

    const handleScopeChange = (nextScope: string) => {
        const resolved: UsageScope =
            isAdmin && nextScope === "all" ? "all" : "me";
        void send("usage.load", { scope: resolved, range });
    };

    const handleRangeChange = (nextRange: string) => {
        void send("usage.load", { scope, range: nextRange });
    };

    const total = displayStats?.total;
    const hasData = Boolean(total && total.requests > 0);

    return (
        <VStack gap={5} width="100%" data-agent-usage-settings="true">
            <AgentSectionGroup
                title="Token 用量汇总"
                badge={
                    <Badge
                        variant="neutral"
                        label={scope === "all" ? "全站视角" : "个人视角"}
                    />
                }
                info={
                    <InfoPopover label="Token 用量说明">
                        请求数含主对话与辅助调用；数值超过 1
                        万时简写展示，悬停数值可查看精确数字。
                    </InfoPopover>
                }
                endContent={
                    <IconButton
                        label="刷新用量统计"
                        tooltip="刷新用量统计"
                        size="sm"
                        variant="ghost"
                        icon={
                            <Icon
                                icon={ArrowPathIcon}
                                size="sm"
                                className={loading ? "skynet-spin" : undefined}
                            />
                        }
                        isDisabled={!online || loading}
                        onClick={() =>
                            void send("usage.load", { scope, range })
                        }
                    />
                }
            >
                <HStack gap={2} wrap="wrap" vAlign="center" hAlign="between">
                    {isAdmin && (
                        <SegmentedControl
                            label="统计范围"
                            value={scope}
                            onChange={handleScopeChange}
                        >
                            <SegmentedControlItem value="me" label="我的用量" />
                            <SegmentedControlItem
                                value="all"
                                label="全站汇总"
                            />
                        </SegmentedControl>
                    )}
                    <SegmentedControl
                        label="时间范围"
                        value={range}
                        onChange={handleRangeChange}
                    >
                        <SegmentedControlItem value="today" label="今天" />
                        <SegmentedControlItem value="7d" label="近 7 天" />
                        <SegmentedControlItem value="30d" label="近 30 天" />
                        <SegmentedControlItem value="all" label="全部" />
                    </SegmentedControl>
                </HStack>

                {!online && (
                    <Text color="secondary">
                        连接 Agent 后可查看 Token 用量统计。
                    </Text>
                )}

                {displayStats?.error && (
                    <Banner
                        status="error"
                        title="无法加载用量统计"
                        description={displayStats.error}
                        data-selectable="true"
                    />
                )}

                {online && loading && !total && (
                    <Text color="secondary">正在汇总 Token 用量…</Text>
                )}

                {online && displayStats && total && (
                    <VStack gap={4} width="100%">
                        <HStack gap={2} wrap="wrap" width="100%">
                            <MetricCard
                                label="输入 Tokens"
                                value={formatMetric(total.input_tokens)}
                                exactTooltip={
                                    total.input_tokens >= 10000
                                        ? `精确值：${total.input_tokens.toLocaleString("zh-CN")}`
                                        : undefined
                                }
                            />
                            <MetricCard
                                label="缓存命中"
                                value={formatMetric(total.cached_tokens)}
                                meta={formatCacheHitRate(total)}
                                exactTooltip={
                                    total.cached_tokens >= 10000
                                        ? `精确值：${total.cached_tokens.toLocaleString("zh-CN")}`
                                        : undefined
                                }
                            />
                            <MetricCard
                                label="输出 Tokens"
                                value={formatMetric(total.output_tokens)}
                                exactTooltip={
                                    total.output_tokens >= 10000
                                        ? `精确值：${total.output_tokens.toLocaleString("zh-CN")}`
                                        : undefined
                                }
                            />
                            <MetricCard
                                label="模型请求数"
                                value={total.requests.toLocaleString("zh-CN")}
                            />
                        </HStack>

                        {!hasData ? (
                            <Text color="secondary">
                                所选时间范围内暂无模型调用记录。
                            </Text>
                        ) : (
                            <>
                                {displayStats.by_model.length > 0 && (
                                    <VStack gap={2} width="100%">
                                        <Divider variant="subtle" />
                                        <Text
                                            as="h3"
                                            type="supporting"
                                            weight="semibold"
                                            color="secondary"
                                        >
                                            按模型分布
                                        </Text>
                                        <List
                                            hasDividers
                                            edge="flush"
                                            density="compact"
                                        >
                                            {displayStats.by_model.map(
                                                (item) => (
                                                    <ListItem
                                                        key={item.key}
                                                        label={
                                                            <Text maxLines={1}>
                                                                {item.label}
                                                            </Text>
                                                        }
                                                        endContent={
                                                            <UsageRowSummary
                                                                usage={
                                                                    item.usage
                                                                }
                                                            />
                                                        }
                                                    />
                                                ),
                                            )}
                                        </List>
                                    </VStack>
                                )}

                                {displayStats.by_purpose.length > 0 && (
                                    <VStack gap={2} width="100%">
                                        <Divider variant="subtle" />
                                        <Text
                                            as="h3"
                                            type="supporting"
                                            weight="semibold"
                                            color="secondary"
                                        >
                                            按用途分布
                                        </Text>
                                        <List
                                            hasDividers
                                            edge="flush"
                                            density="compact"
                                        >
                                            {displayStats.by_purpose.map(
                                                (item) => (
                                                    <ListItem
                                                        key={item.key}
                                                        label={
                                                            <Text maxLines={1}>
                                                                {formatUsagePurposeLabel(
                                                                    item,
                                                                )}
                                                            </Text>
                                                        }
                                                        endContent={
                                                            <UsageRowSummary
                                                                usage={
                                                                    item.usage
                                                                }
                                                            />
                                                        }
                                                    />
                                                ),
                                            )}
                                        </List>
                                    </VStack>
                                )}

                                {scope === "all" &&
                                    displayStats.by_user.length > 0 && (
                                        <VStack gap={2} width="100%">
                                            <Divider variant="subtle" />
                                            <Text
                                                as="h3"
                                                type="supporting"
                                                weight="semibold"
                                                color="secondary"
                                            >
                                                按用户排行
                                            </Text>
                                            <List
                                                hasDividers
                                                edge="flush"
                                                density="compact"
                                            >
                                                {displayStats.by_user.map(
                                                    (item) => (
                                                        <ListItem
                                                            key={item.user_id}
                                                            label={
                                                                <Text
                                                                    maxLines={1}
                                                                >
                                                                    {
                                                                        item.username
                                                                    }
                                                                </Text>
                                                            }
                                                            endContent={
                                                                <UsageRowSummary
                                                                    usage={
                                                                        item.usage
                                                                    }
                                                                />
                                                            }
                                                        />
                                                    ),
                                                )}
                                            </List>
                                        </VStack>
                                    )}
                            </>
                        )}
                    </VStack>
                )}
            </AgentSectionGroup>
        </VStack>
    );
}
