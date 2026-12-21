import type { ReactNode } from "react";
import { formatPackageSize } from "@skynet/contracts";
import {
    AspectRatio,
    Badge,
    Banner,
    Button,
    Card,
    Center,
    ClickableCard,
    Grid,
    Heading,
    HStack,
    Icon,
    IconButton,
    Section,
    Skeleton,
    StackItem,
    StatusDot,
    Text,
    Token,
    Thumbnail,
    VStack,
} from "@astryxdesign/core";
import { ChevronRightIcon, CubeIcon } from "@heroicons/react/24/outline";
import {
    coverForApp,
    formatMemoryMiB,
    missingRequiredSettings,
    pendingNeedsInspect,
    serviceDisplayName,
    servicePendingBadges,
    serviceStatusMeta,
    shortImageId,
    summarizeAiReview,
    type StoreApp,
    type Service,
    type ServiceSummary,
} from "./presentation";

export function DiscoverSkeletonGrid() {
    return (
        <Grid
            columns={{ minWidth: 248, max: 3, repeat: "fill" }}
            gap={4}
            width="100%"
        >
            {[0, 1, 2, 3].map((index) => (
                <Card key={index} padding={0} elevation="low">
                    <AspectRatio ratio={3 / 2} aria-hidden="true">
                        <Skeleton
                            width="100%"
                            height="100%"
                            radius="none"
                            index={index}
                        />
                    </AspectRatio>
                    <VStack padding={4} gap={2}>
                        <Skeleton
                            width="45%"
                            height={20}
                            radius={1}
                            index={index}
                        />
                        <Skeleton
                            width="70%"
                            height={14}
                            radius={1}
                            index={index}
                        />
                    </VStack>
                </Card>
            ))}
        </Grid>
    );
}

export function AppArtwork({ cover }: { cover?: string }) {
    return (
        <AspectRatio ratio={3 / 2} aria-hidden="true">
            {cover ? (
                <Thumbnail
                    src={cover}
                    alt=""
                    className="app-center-cover-thumb"
                    style={{ width: "100%", height: "100%", borderRadius: 0 }}
                />
            ) : (
                <Section variant="muted" width="100%" height="100%" padding={0}>
                    <Center axis="both" height="100%">
                        <Icon icon={CubeIcon} size="lg" color="secondary" />
                    </Center>
                </Section>
            )}
        </AspectRatio>
    );
}

export function AppGallery({
    items,
    onSelect,
    action,
}: {
    items: StoreApp[];
    onSelect: (item: StoreApp) => void;
    action: (item: StoreApp) => ReactNode;
}) {
    return (
        <Grid
            columns={{ minWidth: 248, max: 3, repeat: "fill" }}
            gap={4}
            width="100%"
        >
            {items.map((item) => {
                const version =
                    item.client?.version ||
                    item.localApp?.version ||
                    item.version;
                return (
                    <Card
                        key={item.key}
                        padding={0}
                        elevation="low"
                        height="100%"
                    >
                        <VStack
                            as="article"
                            gap={0}
                            height="100%"
                            style={{ justifyContent: "space-between" }}
                            data-discover-app={item.appId}
                        >
                            <ClickableCard
                                padding={0}
                                elevation="none"
                                label={"查看 " + item.name + " 详情"}
                                onClick={() => onSelect(item)}
                            >
                                <AppArtwork cover={item.cover} />
                                <VStack padding={4} gap={1}>
                                    <Heading
                                        level={3}
                                        maxLines={2}
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {item.name}
                                    </Heading>
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={2}
                                    >
                                        {item.client?.description ||
                                            item.localApp?.description ||
                                            "暂无简介"}
                                    </Text>
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={1}
                                        hasTabularNumbers
                                    >
                                        {[
                                            version,
                                            item.client &&
                                                formatPackageSize(
                                                    item.client.size,
                                                ),
                                        ]
                                            .filter(Boolean)
                                            .join(" · ") || "仅服务端"}
                                    </Text>
                                </VStack>
                            </ClickableCard>
                            <HStack
                                padding={4}
                                paddingBlockStart={0}
                                hAlign="end"
                            >
                                {action(item)}
                            </HStack>
                        </VStack>
                    </Card>
                );
            })}
        </Grid>
    );
}

export function ServiceSummaryStrip({ summary }: { summary: ServiceSummary }) {
    const metrics: {
        key: string;
        label: string;
        value: number;
        dot: "neutral" | "success" | "warning" | "error";
    }[] = [
        {
            key: "total",
            label: "全部服务",
            value: summary.total,
            dot: "neutral",
        },
        {
            key: "running",
            label: "运行中",
            value: summary.running,
            dot: summary.running > 0 ? "success" : "neutral",
        },
        {
            key: "pending",
            label: "待审批",
            value: summary.pending,
            dot: summary.pending > 0 ? "warning" : "neutral",
        },
        {
            key: "attention",
            label: "需关注",
            value: summary.attention,
            dot: summary.attention > 0 ? "error" : "neutral",
        },
    ];
    return (
        <Grid
            columns={{ minWidth: 120, max: 4, repeat: "fit" }}
            gap={3}
            width="100%"
        >
            {metrics.map((metric) => (
                <Card key={metric.key} padding={3}>
                    <VStack gap={1}>
                        <HStack gap={1.5} vAlign="center">
                            <StatusDot
                                variant={metric.dot}
                                label={metric.label}
                            />
                            <Text type="supporting" color="secondary">
                                {metric.label}
                            </Text>
                        </HStack>
                        <Text size="lg" weight="semibold" hasTabularNumbers>
                            {metric.value.toLocaleString("zh-CN")}
                        </Text>
                    </VStack>
                </Card>
            ))}
        </Grid>
    );
}

export function ServiceSkeletonList() {
    return (
        <VStack gap={3} width="100%">
            {[0, 1, 2].map((index) => (
                <Card key={index} padding={4} elevation="none">
                    <HStack gap={3} vAlign="center">
                        <Skeleton
                            width="3rem"
                            height="3rem"
                            radius={2}
                            index={index}
                        />
                        <StackItem size="fill">
                            <VStack gap={2}>
                                <Skeleton
                                    width="35%"
                                    height={18}
                                    radius={1}
                                    index={index}
                                />
                                <Skeleton
                                    width="65%"
                                    height={14}
                                    radius={1}
                                    index={index}
                                />
                            </VStack>
                        </StackItem>
                    </HStack>
                </Card>
            ))}
        </VStack>
    );
}

export function ServiceCard({
    service,
    administrator,
    busy,
    rowBusy,
    onChange,
    onReview,
    onReviewCreate,
    onReviewTestQuota,
    onRemove,
    onInspect,
}: {
    service: Service;
    administrator: boolean;
    busy: boolean;
    rowBusy: boolean;
    onChange: (enabled: boolean) => void;
    onReview: (approve: boolean) => void;
    onReviewCreate: (approve: boolean) => void;
    onReviewTestQuota: (approve: boolean) => void;
    onRemove: () => void;
    onInspect: () => void;
}) {
    const status = serviceStatusMeta(service);
    const displayName = serviceDisplayName(service);
    const cover = coverForApp(service.app_id);
    const clientPkg =
        service.pending?.client ??
        service.approved?.client ??
        service.test_slot?.client;
    const clientVersion = clientPkg?.version?.trim();
    const pendingAi = service.pending
        ? summarizeAiReview(service.pending.ai_review)
        : null;
    const pendingBlockCount = service.pending?.block_count ?? 0;
    const missingRequired = missingRequiredSettings(service.pending?.deploy);
    const needsInspect = pendingNeedsInspect(service);
    const subtitleParts = [
        service.app_id,
        `${service.instances.toLocaleString("zh-CN")} 个实例`,
        service.approved?.image,
    ].filter(Boolean);

    return (
        <VStack
            as="article"
            gap={0}
            width="100%"
            data-service-id={service.app_id}
        >
            <Card padding={4} elevation="none">
                <VStack gap={3}>
                    <HStack hAlign="between" vAlign="start" wrap="wrap" gap={3}>
                        <StackItem
                            size="fill"
                            style={{ flexBasis: "14rem", minWidth: 0 }}
                        >
                            <HStack gap={3} vAlign="start" width="100%">
                                {cover ? (
                                    <Thumbnail
                                        src={cover}
                                        alt=""
                                        style={{ flexShrink: 0 }}
                                    />
                                ) : (
                                    <Card
                                        variant="muted"
                                        padding={0}
                                        elevation="none"
                                        width="4rem"
                                        height="4rem"
                                        style={{ flexShrink: 0 }}
                                    >
                                        <Center axis="both" height="100%">
                                            <Icon
                                                icon={CubeIcon}
                                                size="md"
                                                color="secondary"
                                            />
                                        </Center>
                                    </Card>
                                )}
                                <StackItem size="fill" style={{ minWidth: 0 }}>
                                    <VStack gap={1}>
                                        <HStack
                                            gap={2}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            <Heading
                                                level={3}
                                                maxLines={1}
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {displayName}
                                            </Heading>
                                            {status.pulsing && (
                                                <StatusDot
                                                    variant={status.dotVariant}
                                                    isPulsing
                                                    label={status.label}
                                                />
                                            )}
                                            <Badge
                                                variant={status.badgeVariant}
                                                label={status.label}
                                                style={{ flexShrink: 0 }}
                                            />
                                            {clientPkg ? (
                                                <Token
                                                    label={
                                                        clientVersion
                                                            ? `客户端 ${clientVersion}`
                                                            : "含客户端包"
                                                    }
                                                />
                                            ) : (
                                                <Token label="仅服务端" />
                                            )}
                                            {service.test_slot && (
                                                <Token
                                                    label={
                                                        service.test_slot
                                                            .enabled
                                                            ? "测试槽在线"
                                                            : "含测试槽"
                                                    }
                                                />
                                            )}
                                            {servicePendingBadges(
                                                service,
                                                status.label,
                                            ).map((label) => (
                                                <Badge
                                                    key={label}
                                                    variant="warning"
                                                    label={label}
                                                    style={{ flexShrink: 0 }}
                                                />
                                            ))}
                                            {pendingAi && (
                                                <Badge
                                                    variant={
                                                        pendingAi.badgeVariant
                                                    }
                                                    label={pendingAi.label}
                                                    style={{ flexShrink: 0 }}
                                                />
                                            )}
                                            {service.pending &&
                                                pendingBlockCount > 0 && (
                                                    <Badge
                                                        variant="warning"
                                                        label={`曾高风险 ${pendingBlockCount} 次`}
                                                        style={{
                                                            flexShrink: 0,
                                                        }}
                                                    />
                                                )}
                                            {service.app_id ===
                                                "app-center" && (
                                                <Badge
                                                    variant="neutral"
                                                    label="平台核心"
                                                    style={{ flexShrink: 0 }}
                                                />
                                            )}
                                        </HStack>
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            maxLines={1}
                                            hasTruncateTooltip
                                        >
                                            {subtitleParts.join(" · ")}
                                        </Text>
                                    </VStack>
                                </StackItem>
                            </HStack>
                        </StackItem>

                        <HStack gap={2} vAlign="center" wrap="wrap">
                            {administrator && service.pending_create && (
                                <>
                                    <Button
                                        label="批准立项"
                                        variant="primary"
                                        size="sm"
                                        isLoading={rowBusy}
                                        isDisabled={busy}
                                        onClick={() => onReviewCreate(true)}
                                    />
                                    <Button
                                        label="拒绝立项"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={busy}
                                        onClick={() => onReviewCreate(false)}
                                    />
                                </>
                            )}
                            {administrator && service.pending_test_quota && (
                                <>
                                    <Button
                                        label="批准资源"
                                        variant="primary"
                                        size="sm"
                                        isLoading={rowBusy}
                                        isDisabled={busy}
                                        onClick={() => onReviewTestQuota(true)}
                                    />
                                    <Button
                                        label="拒绝资源"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={busy}
                                        onClick={() => onReviewTestQuota(false)}
                                    />
                                </>
                            )}
                            {administrator && service.pending && (
                                <>
                                    <Button
                                        label={needsInspect ? "审核" : "批准"}
                                        variant="primary"
                                        size="sm"
                                        isLoading={rowBusy}
                                        isDisabled={busy}
                                        onClick={
                                            needsInspect
                                                ? onInspect
                                                : () => onReview(true)
                                        }
                                    />
                                    <Button
                                        label="拒绝"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={busy}
                                        onClick={() => onReview(false)}
                                    />
                                </>
                            )}
                            {administrator && service.can_set_enabled && (
                                <Button
                                    label={status.toggleLabel}
                                    size="sm"
                                    variant="secondary"
                                    isLoading={rowBusy && !service.pending}
                                    isDisabled={busy || status.changing}
                                    onClick={() => onChange(status.nextEnabled)}
                                />
                            )}
                            {administrator &&
                                (service.approved ||
                                    service.created ||
                                    service.test_slot) && (
                                    <Button
                                        label="下架"
                                        size="sm"
                                        variant="ghost"
                                        isDisabled={busy || status.changing}
                                        onClick={onRemove}
                                    />
                                )}
                            <IconButton
                                label={`查看 ${displayName} 详情`}
                                tooltip="服务详情"
                                size="sm"
                                variant="ghost"
                                icon={<Icon icon={ChevronRightIcon} />}
                                onClick={onInspect}
                            />
                        </HStack>
                    </HStack>

                    {service.pending_create && (
                        <Section variant="muted" padding={3}>
                            <VStack gap={1}>
                                <Text type="label" weight="semibold">
                                    新建应用立项申请 ·{" "}
                                    {service.pending_create.name}
                                </Text>
                                <Text
                                    type="supporting"
                                    color="secondary"
                                    maxLines={2}
                                >
                                    申请人：
                                    {service.pending_create.applicant_username}
                                    {service.pending_create.description
                                        ? ` · ${service.pending_create.description}`
                                        : ""}
                                </Text>
                            </VStack>
                        </Section>
                    )}

                    {service.pending_test_quota && (
                        <Section variant="muted" padding={3}>
                            <VStack gap={1}>
                                <Text type="label" weight="semibold">
                                    测试槽资源额度申请
                                </Text>
                                <Text
                                    type="supporting"
                                    color="secondary"
                                    maxLines={2}
                                >
                                    申请人：
                                    {
                                        service.pending_test_quota
                                            .applicant_username
                                    }{" "}
                                    · 内存上限{" "}
                                    {formatMemoryMiB(
                                        service.pending_test_quota
                                            .max_memory_mib,
                                    )}{" "}
                                    · 外部网络：
                                    {service.pending_test_quota.allow_egress
                                        ? "允许出网"
                                        : "禁止出网"}{" "}
                                    · 数据卷：
                                    {service.pending_test_quota.allow_volume
                                        ? "允许持久化"
                                        : "无"}
                                </Text>
                            </VStack>
                        </Section>
                    )}

                    {service.pending && (
                        <Section variant="muted" padding={3}>
                            <VStack gap={1}>
                                <Text type="label" weight="semibold">
                                    {service.approved
                                        ? "待审更新版本"
                                        : "首次上架申请"}
                                    {service.pending.name
                                        ? ` · ${service.pending.name}`
                                        : ""}
                                </Text>
                                <Text
                                    type="supporting"
                                    color="secondary"
                                    maxLines={1}
                                    hasTruncateTooltip
                                >
                                    镜像：{service.pending.image || "—"} ·
                                    摘要：
                                    {shortImageId(service.pending.image_id)}
                                </Text>
                                {missingRequired.length > 0 && (
                                    <Text type="supporting" color="secondary">
                                        需在服务详情中填齐{" "}
                                        {missingRequired.length}{" "}
                                        项必填运行参数后批准
                                    </Text>
                                )}
                            </VStack>
                        </Section>
                    )}

                    {(status.failed ||
                        service.transition === "unavailable") && (
                        <Banner
                            data-selectable="true"
                            status="error"
                            container="card"
                            title={status.label}
                            description={status.description}
                        />
                    )}

                    {service.last && (
                        <Text
                            type="supporting"
                            color="secondary"
                            maxLines={1}
                            hasTruncateTooltip
                        >
                            最近审批 · {service.last.reviewer || "管理员"} 已
                            {service.last.accepted ? "批准" : "拒绝"}{" "}
                            {service.last.image ||
                                service.last.name ||
                                service.app_id}
                        </Text>
                    )}
                </VStack>
            </Card>
        </VStack>
    );
}
