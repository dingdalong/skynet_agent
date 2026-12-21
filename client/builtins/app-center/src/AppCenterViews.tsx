import {
    AspectRatio,
    Avatar,
    Badge,
    Banner,
    Button,
    Card,
    Center,
    Heading,
    HStack,
    Icon,
    IconButton,
    List,
    ListItem,
    Section,
    Skeleton,
    StackItem,
    StatusDot,
    Text,
    Thumbnail,
    VStack,
} from "@astryxdesign/core";
import { ChevronRightIcon, CubeIcon } from "@heroicons/react/24/outline";
import { formatReleaseVersion } from "@skynet/contracts";
import { builtinAppArtworkSrc } from "../../../packages/tokens/artwork";
import {
    formatMemoryMiB,
    missingRequiredSettings,
    pendingNeedsInspect,
    serviceDisplayName,
    servicePendingBadges,
    serviceStatusMeta,
    shortImageId,
    summarizeAiReview,
    type StoreAction,
    type StoreApp,
    type Service,
    type ServiceDetailScope,
} from "./presentation";

const DISCOVER_ACTION_LABELS: Record<StoreAction, string> = {
    get: "获取",
    update: "更新",
    open: "打开",
    browse: "仅浏览",
    "other-source": "来源受限",
    unavailable: "仅服务端",
};

export function StoreAppIcon({
    item,
    size = 48,
}: {
    item: Pick<StoreApp, "appId" | "name" | "localApp">;
    size?: 24 | 32 | 48 | 60;
}) {
    const artworkSrc = builtinAppArtworkSrc({
        id: item.appId,
        source: item.localApp?.source,
    });
    if (artworkSrc) {
        return (
            <HStack
                as="span"
                width={size}
                height={size}
                align="center"
                justify="center"
                aria-hidden="true"
                data-app-icon-tile="artwork"
                data-app-icon-id={item.appId}
            >
                <Avatar
                    src={artworkSrc}
                    name={item.name}
                    alt=""
                    size={size}
                    shape="square"
                    tooltip={false}
                />
            </HStack>
        );
    }
    return (
        <HStack
            as="span"
            width={size}
            height={size}
            align="center"
            justify="center"
            aria-hidden="true"
            data-app-icon-tile="fallback"
            data-app-icon-id={item.appId}
        >
            <Center axis="both" width="100%" height="100%">
                <Icon
                    icon={CubeIcon}
                    size={size <= 24 ? "sm" : size <= 48 ? "md" : "lg"}
                    color="secondary"
                />
            </Center>
        </HStack>
    );
}

export function DiscoverSkeletonList() {
    return (
        <VStack
            gap={4}
            width="100%"
            role="status"
            aria-label="正在加载应用目录"
        >
            {[0, 1, 2, 3].map((index) => (
                <HStack key={index} gap={3} vAlign="center" width="100%">
                    <Skeleton width={48} height={48} radius={3} index={index} />
                    <StackItem size="fill" style={{ minWidth: 0 }}>
                        <VStack gap={1.5}>
                            <Skeleton
                                width="28%"
                                height={18}
                                radius={1}
                                index={index}
                            />
                            <Skeleton
                                width="64%"
                                height={16}
                                radius={1}
                                index={index}
                            />
                        </VStack>
                    </StackItem>
                    <Skeleton width={56} height={32} radius={2} index={index} />
                </HStack>
            ))}
        </VStack>
    );
}

export function AppArtwork({
    cover,
    alt = "",
    label,
    onPreview,
}: {
    cover?: string;
    alt?: string;
    label?: string;
    onPreview?: () => void;
}) {
    return (
        <AspectRatio ratio={3 / 2} aria-hidden={!onPreview ? true : undefined}>
            {cover ? (
                <Thumbnail
                    src={cover}
                    alt={alt}
                    label={label}
                    onClick={onPreview}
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

export function DiscoverAppList({
    items,
    busyId,
    actionFor,
    onSelect,
    onAction,
}: {
    items: StoreApp[];
    busyId?: string;
    actionFor: (item: StoreApp) => StoreAction;
    onSelect: (item: StoreApp) => void;
    onAction: (item: StoreApp) => void;
}) {
    const nameCounts = new Map<string, number>();
    for (const item of items) {
        const key = item.name.trim();
        nameCounts.set(key, (nameCounts.get(key) ?? 0) + 1);
    }

    return (
        <List
            aria-label="探索应用"
            density="spacious"
            hasDividers
            edge="flush"
            data-discover-list="true"
        >
            {items.map((item) => {
                const action = actionFor(item);
                const actionable =
                    action === "get" ||
                    action === "update" ||
                    action === "open";
                const rawDescription =
                    item.client?.description ||
                    item.localApp?.description ||
                    "暂无简介";
                const duplicateName =
                    (nameCounts.get(item.name.trim()) ?? 0) > 1;
                const description = duplicateName
                    ? `${item.appId} · ${rawDescription}`
                    : rawDescription;
                return (
                    <ListItem
                        key={item.key}
                        data-discover-app={item.appId}
                        startContent={<StoreAppIcon item={item} size={48} />}
                        label={
                            <Heading
                                level={3}
                                accessibilityLevel={2}
                                weight="semibold"
                                style={{ overflowWrap: "anywhere" }}
                            >
                                {item.name}
                            </Heading>
                        }
                        description={
                            <Text
                                color="secondary"
                                style={{ overflowWrap: "anywhere" }}
                            >
                                {description}
                            </Text>
                        }
                        endContent={
                            actionable ? (
                                <Button
                                    data-discover-action=""
                                    size="sm"
                                    variant="secondary"
                                    label={DISCOVER_ACTION_LABELS[action]}
                                    isLoading={busyId === item.appId}
                                    isDisabled={busyId === item.appId}
                                    style={{ flexShrink: 0 }}
                                    onClick={(event) => {
                                        event.stopPropagation();
                                        onAction(item);
                                    }}
                                />
                            ) : (
                                <Text
                                    size="sm"
                                    color="secondary"
                                    style={{ flexShrink: 0 }}
                                >
                                    {DISCOVER_ACTION_LABELS[action]}
                                </Text>
                            )
                        }
                        onClick={() => onSelect(item)}
                    />
                );
            })}
        </List>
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
    onInspect: (scope?: ServiceDetailScope) => void;
}) {
    const status = serviceStatusMeta(service);
    const displayName = serviceDisplayName(service);
    const clientPkg =
        service.pending?.client ??
        service.approved?.client ??
        service.test_slot?.client;
    const clientVersion = formatReleaseVersion(clientPkg?.version);
    const pendingAi = service.pending
        ? summarizeAiReview(service.pending.ai_review)
        : null;
    const pendingBlockCount = service.pending?.block_count ?? 0;
    const missingRequired = missingRequiredSettings(service.pending?.deploy);
    const needsInspect = pendingNeedsInspect(service);
    const subtitleParts = [
        `${service.instances.toLocaleString("zh-CN")} 个实例`,
        clientVersion
            ? `客户端 ${clientVersion}`
            : clientPkg
              ? "含客户端包"
              : "仅服务端",
        service.test_slot
            ? service.test_slot.enabled
                ? "测试槽运行中"
                : "含测试槽"
            : "",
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
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        wrap="wrap"
                        gap={3}
                    >
                        <StackItem
                            size="fill"
                            style={{ flexBasis: "14rem", minWidth: 0 }}
                        >
                            <HStack gap={3} vAlign="center" width="100%">
                                <StoreAppIcon
                                    item={{
                                        appId: service.app_id,
                                        name: displayName,
                                    }}
                                    size={48}
                                />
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
                                                ? () => onInspect("pending")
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
                                data-service-inspect=""
                                label={`查看 ${displayName} 详情`}
                                tooltip="服务详情"
                                size="sm"
                                variant="ghost"
                                icon={<Icon icon={ChevronRightIcon} />}
                                onClick={() => onInspect()}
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
