import { useMemo, useState } from "react";
import {
    AspectRatio,
    Avatar,
    Badge,
    Banner,
    Button,
    Card,
    Carousel,
    Center,
    ClickableCard,
    Divider,
    Grid,
    Heading,
    HStack,
    Icon,
    IconButton,
    Lightbox,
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
import {
    formatReleaseVersion,
    storeCategoryLabel,
    type AppSummary,
} from "@skynet/contracts";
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
import { useCatalogAsset, useCatalogAssets } from "./useCatalogAsset";

export const STORE_ACTION_LABELS: Record<StoreAction, string> = {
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
    item: Pick<
        StoreApp,
        "appId" | "name" | "localApp" | "icon" | "assetDigest"
    >;
    size?: 24 | 32 | 48 | 60 | 72;
}) {
    const builtinSrc = builtinAppArtworkSrc({
        id: item.appId,
        source: item.localApp?.source,
    });
    const iconPath = !builtinSrc
        ? (item.icon ?? item.localApp?.icon)
        : undefined;
    const iconDigest = !builtinSrc
        ? (item.assetDigest ?? item.localApp?.digest)
        : undefined;
    const fetched = useCatalogAsset(
        iconPath ? item.appId : undefined,
        iconPath ? iconDigest : undefined,
        iconPath,
    );
    const resolvedSrc = builtinSrc ?? fetched.url;
    const [failedSrc, setFailedSrc] = useState<string | null>(null);
    const artworkSrc =
        resolvedSrc && failedSrc !== resolvedSrc ? resolvedSrc : undefined;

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
                onErrorCapture={() => setFailedSrc(artworkSrc)}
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

export function StoreScreenshotGallery({
    appId,
    appName,
    digest,
    screenshots,
    wide = true,
}: {
    appId: string;
    appName: string;
    digest?: string;
    screenshots: readonly string[];
    wide?: boolean;
}) {
    const { items, retry } = useCatalogAssets(appId, digest, screenshots);
    const [lightboxPath, setLightboxPath] = useState<string | null>(null);

    const loadedMedia = useMemo(
        () =>
            items
                .map((entry, idx) =>
                    entry.url
                        ? {
                              path: entry.path,
                              src: entry.url,
                              alt: `${appName} 展示图 ${idx + 1}`,
                              caption: `${appName} · 展示图 ${idx + 1} / ${items.length}`,
                          }
                        : null,
                )
                .filter((x): x is NonNullable<typeof x> => x !== null),
        [appName, items],
    );

    const activeIndex = useMemo(() => {
        if (!lightboxPath) return 0;
        const idx = loadedMedia.findIndex((m) => m.path === lightboxPath);
        return idx >= 0 ? idx : 0;
    }, [lightboxPath, loadedMedia]);

    if (!screenshots.length || !digest) return null;

    const slideWidth = wide ? "min(23rem, 72vw)" : "min(18.5rem, 82vw)";

    const renderScreenshotCard = (
        entry: (typeof items)[number],
        idx: number,
    ) => {
        if (entry.url) {
            return (
                <VStack
                    data-macos-group="true"
                    width="100%"
                    style={{ overflow: "hidden" }}
                >
                    <ClickableCard
                        label={`放大查看 ${appName} 展示图 ${idx + 1}`}
                        padding={0}
                        elevation="none"
                        variant="transparent"
                        width="100%"
                        onClick={() => setLightboxPath(entry.path)}
                    >
                        <AspectRatio ratio={16 / 10}>
                            <Thumbnail
                                src={entry.url}
                                alt={`${appName} 展示图 ${idx + 1}`}
                                className="app-center-screenshot-thumb"
                            />
                        </AspectRatio>
                    </ClickableCard>
                </VStack>
            );
        }
        return (
            <Card
                padding={0}
                elevation="none"
                width="100%"
                style={{ overflow: "hidden" }}
            >
                <VStack width="100%">
                    <AspectRatio ratio={16 / 10}>
                        {entry.error ? (
                            <Section
                                variant="muted"
                                width="100%"
                                height="100%"
                                padding={3}
                            >
                                <Center axis="both" height="100%">
                                    <VStack align="center" gap={2}>
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            截图加载失败
                                        </Text>
                                        <Button
                                            label="重试"
                                            size="sm"
                                            variant="secondary"
                                            onClick={() => retry(entry.path)}
                                        />
                                    </VStack>
                                </Center>
                            </Section>
                        ) : (
                            <Skeleton
                                width="100%"
                                height="100%"
                                radius={0}
                                index={idx}
                            />
                        )}
                    </AspectRatio>
                </VStack>
            </Card>
        );
    };

    return (
        <VStack gap={2} width="100%" data-screenshot-gallery={appId}>
            {items.length === 1 ? (
                <VStack
                    width="100%"
                    maxWidth={wide ? "30rem" : "100%"}
                    data-screenshot-item={items[0].path}
                >
                    {renderScreenshotCard(items[0], 0)}
                </VStack>
            ) : (
                <Carousel
                    gap={3}
                    padding={0}
                    hasSnap
                    hasButtons={wide}
                    hasEdgeFade={false}
                    aria-label={`${appName} 展示图画廊`}
                >
                    {items.map((entry, idx) => (
                        <VStack
                            key={entry.path}
                            width={slideWidth}
                            style={{ flexShrink: 0 }}
                            data-screenshot-item={entry.path}
                        >
                            {renderScreenshotCard(entry, idx)}
                        </VStack>
                    ))}
                </Carousel>
            )}
            {loadedMedia.length > 0 && (
                <>
                    <Text type="supporting" color="secondary">
                        点击任意截图放大浏览，支持双指缩放与切换查看
                    </Text>
                    <Lightbox
                        isOpen={lightboxPath !== null}
                        onOpenChange={(open) => {
                            if (!open) setLightboxPath(null);
                        }}
                        hasZoom
                        media={loadedMedia.map(({ src, alt, caption }) => ({
                            src,
                            alt,
                            caption,
                        }))}
                        index={activeIndex}
                        onIndexChange={(nextIdx) => {
                            const nextItem = loadedMedia[nextIdx];
                            if (nextItem) setLightboxPath(nextItem.path);
                        }}
                    />
                </>
            )}
        </VStack>
    );
}

export function FeaturedAppCard({
    item,
    action,
    busy,
    onSelect,
    onAction,
}: {
    item: StoreApp;
    action: StoreAction;
    busy: boolean;
    onSelect: (item: StoreApp) => void;
    onAction: (item: StoreApp) => void;
}) {
    const coverPath = item.screenshots?.[0];
    const cover = useCatalogAsset(item.appId, item.assetDigest, coverPath);
    const actionable =
        action === "get" || action === "update" || action === "open";
    const tagline =
        item.description ||
        item.client?.description ||
        item.localApp?.description ||
        "暂无简介";

    return (
        <VStack
            as="article"
            data-macos-group="true"
            data-featured-app={item.appId}
            width="100%"
            gap={0}
        >
            <VStack data-featured-cover="true" width="100%">
                <ClickableCard
                    label={`查看 ${item.name} 详情`}
                    padding={0}
                    elevation="none"
                    variant="transparent"
                    width="100%"
                    onClick={() => onSelect(item)}
                >
                    <AspectRatio ratio={16 / 10} aria-hidden="true">
                        {cover.url ? (
                            <Thumbnail
                                src={cover.url}
                                alt=""
                                className="app-center-screenshot-thumb"
                            />
                        ) : cover.error ? (
                            <Section
                                variant="muted"
                                width="100%"
                                height="100%"
                                padding={0}
                            >
                                <Center axis="both" height="100%">
                                    <Icon
                                        icon={CubeIcon}
                                        size="lg"
                                        color="secondary"
                                    />
                                </Center>
                            </Section>
                        ) : (
                            <Skeleton width="100%" height="100%" radius={0} />
                        )}
                    </AspectRatio>
                </ClickableCard>
            </VStack>
            <HStack
                padding={3}
                gap={3}
                vAlign="center"
                hAlign="between"
                width="100%"
            >
                <StackItem size="fill" style={{ minWidth: 0 }}>
                    <ClickableCard
                        label={`打开 ${item.name} 详情`}
                        padding={0}
                        elevation="none"
                        variant="transparent"
                        width="100%"
                        onClick={() => onSelect(item)}
                    >
                        <HStack gap={3} vAlign="center" width="100%">
                            <StoreAppIcon item={item} size={48} />
                            <StackItem size="fill" style={{ minWidth: 0 }}>
                                <VStack gap={0.5} width="100%">
                                    {item.category && (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            maxLines={1}
                                        >
                                            {storeCategoryLabel(item.category)}
                                        </Text>
                                    )}
                                    <Heading
                                        level={3}
                                        weight="semibold"
                                        maxLines={1}
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {item.name}
                                    </Heading>
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={1}
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {tagline}
                                    </Text>
                                </VStack>
                            </StackItem>
                        </HStack>
                    </ClickableCard>
                </StackItem>
                {actionable ? (
                    <Button
                        size="sm"
                        variant={
                            action === "get" || action === "update"
                                ? "primary"
                                : "secondary"
                        }
                        label={STORE_ACTION_LABELS[action]}
                        isLoading={busy}
                        isDisabled={busy}
                        style={{ flexShrink: 0 }}
                        onClick={() => onAction(item)}
                    />
                ) : (
                    <Badge
                        variant={
                            action === "other-source" ? "warning" : "neutral"
                        }
                        label={STORE_ACTION_LABELS[action]}
                        style={{ flexShrink: 0 }}
                    />
                )}
            </HStack>
        </VStack>
    );
}

export function DiscoverSkeletonList({ wide = true }: { wide?: boolean }) {
    return (
        <VStack
            gap={4}
            width="100%"
            role="status"
            aria-label="正在加载应用目录"
        >
            <Grid columns={wide ? 2 : 1} gap={4} width="100%">
                {[0, 1].map((index) => (
                    <VStack
                        key={index}
                        data-macos-group="true"
                        gap={0}
                        width="100%"
                        style={{ overflow: "hidden" }}
                    >
                        <AspectRatio ratio={16 / 10}>
                            <Skeleton
                                width="100%"
                                height="100%"
                                radius={0}
                                index={index}
                            />
                        </AspectRatio>
                        <HStack
                            gap={3}
                            vAlign="center"
                            padding={3}
                            width="100%"
                        >
                            <Skeleton
                                width={48}
                                height={48}
                                radius={3}
                                index={index}
                            />
                            <StackItem size="fill" style={{ minWidth: 0 }}>
                                <VStack gap={1.5}>
                                    <Skeleton
                                        width="42%"
                                        height={16}
                                        radius={1}
                                        index={index}
                                    />
                                    <Skeleton
                                        width="74%"
                                        height={14}
                                        radius={1}
                                        index={index}
                                    />
                                </VStack>
                            </StackItem>
                            <Skeleton
                                width={56}
                                height={32}
                                radius={2}
                                index={index}
                            />
                        </HStack>
                    </VStack>
                ))}
            </Grid>
            <VStack data-macos-group="true" padding={4} gap={4} width="100%">
                {[0, 1, 2, 3].map((index) => (
                    <HStack key={index} gap={3} vAlign="center" width="100%">
                        <Skeleton
                            width={48}
                            height={48}
                            radius={3}
                            index={index}
                        />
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
                        <Skeleton
                            width={56}
                            height={32}
                            radius={2}
                            index={index}
                        />
                    </HStack>
                ))}
            </VStack>
        </VStack>
    );
}

export function DiscoverAppList({
    items,
    wide = true,
    busyId,
    actionFor,
    onSelect,
    onAction,
}: {
    items: StoreApp[];
    wide?: boolean;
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

    if (wide) {
        return (
            <VStack data-macos-group="true" padding={4} width="100%">
                <Grid
                    columns={items.length === 1 ? 1 : 2}
                    gap={4}
                    width="100%"
                    data-discover-list="true"
                >
                    {items.map((item) => {
                        const action = actionFor(item);
                        const actionable =
                            action === "get" ||
                            action === "update" ||
                            action === "open";
                        const rawDescription =
                            item.description ||
                            item.client?.description ||
                            item.localApp?.description ||
                            "暂无简介";
                        const duplicateName =
                            (nameCounts.get(item.name.trim()) ?? 0) > 1;
                        const description = duplicateName
                            ? `${item.appId} · ${rawDescription}`
                            : rawDescription;
                        const version = formatReleaseVersion(
                            item.client?.version ||
                                item.localApp?.version ||
                                item.version,
                        );
                        const metaParts = [
                            item.category
                                ? storeCategoryLabel(item.category)
                                : "",
                            version ? `v${version}` : "",
                        ].filter(Boolean);

                        return (
                            <HStack
                                key={item.key}
                                as="article"
                                data-discover-app={item.appId}
                                data-discover-tile="true"
                                gap={3}
                                vAlign="center"
                                hAlign="between"
                                width="100%"
                                style={{ minWidth: 0 }}
                            >
                                <StackItem size="fill" style={{ minWidth: 0 }}>
                                    <ClickableCard
                                        label={`查看 ${item.name} 详情`}
                                        padding={1.5}
                                        elevation="none"
                                        variant="transparent"
                                        width="100%"
                                        onClick={() => onSelect(item)}
                                    >
                                        <HStack
                                            gap={3}
                                            vAlign="center"
                                            width="100%"
                                        >
                                            <StoreAppIcon
                                                item={item}
                                                size={60}
                                            />
                                            <StackItem
                                                size="fill"
                                                style={{ minWidth: 0 }}
                                            >
                                                <VStack gap={0.5} width="100%">
                                                    <Heading
                                                        level={3}
                                                        accessibilityLevel={2}
                                                        weight="semibold"
                                                        maxLines={1}
                                                        style={{
                                                            overflowWrap:
                                                                "anywhere",
                                                        }}
                                                    >
                                                        {item.name}
                                                    </Heading>
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        maxLines={1}
                                                        style={{
                                                            overflowWrap:
                                                                "anywhere",
                                                        }}
                                                    >
                                                        {description}
                                                    </Text>
                                                    {metaParts.length > 0 && (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                            maxLines={1}
                                                            hasTabularNumbers
                                                        >
                                                            {metaParts.join(
                                                                " · ",
                                                            )}
                                                        </Text>
                                                    )}
                                                </VStack>
                                            </StackItem>
                                        </HStack>
                                    </ClickableCard>
                                </StackItem>
                                {actionable ? (
                                    <Button
                                        data-discover-action=""
                                        size="sm"
                                        variant={
                                            action === "get" ||
                                            action === "update"
                                                ? "primary"
                                                : "secondary"
                                        }
                                        label={STORE_ACTION_LABELS[action]}
                                        isLoading={busyId === item.appId}
                                        isDisabled={busyId === item.appId}
                                        style={{ flexShrink: 0 }}
                                        onClick={() => onAction(item)}
                                    />
                                ) : (
                                    <Text
                                        size="sm"
                                        color="secondary"
                                        style={{ flexShrink: 0 }}
                                    >
                                        {STORE_ACTION_LABELS[action]}
                                    </Text>
                                )}
                            </HStack>
                        );
                    })}
                </Grid>
            </VStack>
        );
    }

    return (
        <VStack
            data-macos-group="true"
            paddingInline={4}
            paddingBlock={1}
            width="100%"
        >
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
                        item.description ||
                        item.client?.description ||
                        item.localApp?.description ||
                        "暂无简介";
                    const duplicateName =
                        (nameCounts.get(item.name.trim()) ?? 0) > 1;
                    const description = duplicateName
                        ? `${item.appId} · ${rawDescription}`
                        : rawDescription;
                    const categoryLabel = item.category
                        ? storeCategoryLabel(item.category)
                        : "";
                    return (
                        <ListItem
                            key={item.key}
                            data-discover-app={item.appId}
                            startContent={
                                <StoreAppIcon item={item} size={48} />
                            }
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
                                <VStack gap={0.5}>
                                    <Text
                                        color="secondary"
                                        maxLines={1}
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {description}
                                    </Text>
                                    {categoryLabel && (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            maxLines={1}
                                        >
                                            {categoryLabel}
                                        </Text>
                                    )}
                                </VStack>
                            }
                            endContent={
                                actionable ? (
                                    <Button
                                        data-discover-action=""
                                        size="sm"
                                        variant={
                                            action === "get" ||
                                            action === "update"
                                                ? "primary"
                                                : "secondary"
                                        }
                                        label={STORE_ACTION_LABELS[action]}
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
                                        {STORE_ACTION_LABELS[action]}
                                    </Text>
                                )
                            }
                            onClick={() => onSelect(item)}
                        />
                    );
                })}
            </List>
        </VStack>
    );
}

export function ServiceSkeletonList() {
    return (
        <VStack gap={3} width="100%">
            {[0, 1, 2].map((index) => (
                <VStack
                    key={index}
                    data-macos-group="true"
                    padding={4}
                    width="100%"
                >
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
                </VStack>
            ))}
        </VStack>
    );
}

export function ServiceCard({
    service,
    localApp,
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
    localApp?: AppSummary;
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
            data-macos-group="true"
            padding={4}
            gap={3}
            width="100%"
            data-service-id={service.app_id}
        >
            <HStack
                hAlign="between"
                vAlign="center"
                wrap="wrap"
                gap={3}
                width="100%"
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
                                localApp,
                                icon: clientPkg?.icon,
                                assetDigest: clientPkg?.digest,
                            }}
                            size={48}
                        />
                        <StackItem size="fill" style={{ minWidth: 0 }}>
                            <VStack gap={1}>
                                <HStack gap={2} vAlign="center" wrap="wrap">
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
                                            variant={pendingAi.badgeVariant}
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
                                    hasTabularNumbers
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
                <>
                    <Divider />
                    <VStack gap={1} width="100%">
                        <Text type="label" weight="semibold">
                            新建应用立项申请 · {service.pending_create.name}
                        </Text>
                        <Text type="supporting" color="secondary" maxLines={2}>
                            申请人：{service.pending_create.applicant_username}
                            {service.pending_create.description
                                ? ` · ${service.pending_create.description}`
                                : ""}
                        </Text>
                    </VStack>
                </>
            )}

            {service.pending_test_quota && (
                <>
                    <Divider />
                    <VStack gap={1} width="100%">
                        <Text type="label" weight="semibold">
                            测试槽资源额度申请
                        </Text>
                        <Text type="supporting" color="secondary" maxLines={2}>
                            申请人：
                            {service.pending_test_quota.applicant_username} ·
                            内存上限{" "}
                            {formatMemoryMiB(
                                service.pending_test_quota.max_memory_mib,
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
                </>
            )}

            {service.pending && (
                <>
                    <Divider />
                    <VStack gap={1} width="100%">
                        <Text type="label" weight="semibold">
                            {service.approved ? "待审更新版本" : "首次上架申请"}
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
                            镜像：{service.pending.image || "—"} · 摘要：
                            {shortImageId(service.pending.image_id)}
                        </Text>
                        {missingRequired.length > 0 && (
                            <Text type="supporting" color="secondary">
                                需在服务详情中填齐 {missingRequired.length}{" "}
                                项必填运行参数后批准
                            </Text>
                        )}
                    </VStack>
                </>
            )}

            {(status.failed || service.transition === "unavailable") && (
                <Banner
                    data-selectable="true"
                    status="error"
                    container="card"
                    title={status.label}
                    description={status.description}
                />
            )}

            {service.last && (
                <>
                    <Divider />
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
                </>
            )}
        </VStack>
    );
}
