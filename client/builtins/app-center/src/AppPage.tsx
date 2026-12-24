import { useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    Divider,
    DropdownMenu,
    Grid,
    Heading,
    HStack,
    Icon,
    IconButton,
    Lightbox,
    List,
    ListItem,
    MetadataList,
    MetadataListItem,
    StackItem,
    Text,
    VStack,
} from "@astryxdesign/core";
import { EllipsisHorizontalIcon } from "@heroicons/react/24/outline";
import {
    appSourceLabel,
    formatPackageSize,
    formatReleaseVersion,
    permissionLabel,
} from "@skynet/contracts";
import { AppCenterGroup } from "./AppCenterGroup";
import { AppArtwork, StoreAppIcon } from "./AppCenterViews";
import type { StoreAction, StoreApp } from "./presentation";

const actionLabels: Record<StoreAction, string> = {
    get: "获取",
    update: "更新",
    open: "打开",
    browse: "仅浏览",
    "other-source": "来源受限",
    unavailable: "仅服务端",
};

export function StoreActionButton({
    action,
    onAction,
    busy,
}: {
    action: StoreAction;
    onAction: () => void;
    busy?: boolean;
}) {
    if (
        action === "browse" ||
        action === "unavailable" ||
        action === "other-source"
    ) {
        return (
            <Badge
                variant={action === "other-source" ? "warning" : "neutral"}
                label={actionLabels[action]}
                style={{ flexShrink: 0 }}
            />
        );
    }
    return (
        <Button
            size="sm"
            label={actionLabels[action]}
            onClick={onAction}
            isLoading={busy}
            style={{ flexShrink: 0 }}
            variant={
                action === "get" || action === "update"
                    ? "primary"
                    : "secondary"
            }
            isDisabled={busy}
        />
    );
}

export function AppMoreMenu({
    label,
    onDetails,
    onRemove,
    onService,
    disabled,
}: {
    label: string;
    onDetails?: () => void;
    onRemove?: () => void;
    onService?: () => void;
    disabled?: boolean;
}) {
    const items = [
        ...(onDetails
            ? [{ id: "details", label: "查看详情", onClick: onDetails }]
            : []),
        ...(onService
            ? [{ id: "service", label: "在服务管理中查看", onClick: onService }]
            : []),
        ...(onRemove
            ? [{ id: "remove", label: "卸载", onClick: onRemove }]
            : []),
    ];
    if (!items.length) return null;
    return (
        <DropdownMenu
            items={items}
            presentation="adaptive"
            renderTrigger={(props) => (
                <IconButton
                    {...props}
                    data-app-more-trigger=""
                    label={label}
                    size="sm"
                    variant="ghost"
                    isDisabled={disabled}
                    icon={<Icon icon={EllipsisHorizontalIcon} />}
                />
            )}
        />
    );
}

export function AppPage({
    item,
    action,
    busy,
    wide = true,
    onAction,
    onOpen,
    onRemove,
    onService,
}: {
    item: StoreApp;
    action: StoreAction;
    busy: boolean;
    wide?: boolean;
    onAction: () => void;
    onOpen: () => void;
    onRemove?: () => void;
    onService?: () => void;
}) {
    const [previewOpen, setPreviewOpen] = useState(false);
    const local = item.localApp;
    const pkg = item.client;
    const permissions = pkg?.permissions ?? local?.permissions ?? [];
    const origins = pkg?.network_origins ?? local?.networkOrigins ?? [];
    const description = pkg?.description || local?.description;
    const size = pkg?.size ?? local?.size;
    const source = local
        ? appSourceLabel(local.source)
        : pkg
          ? "应用中心"
          : "仅服务端";
    const service = item.listed
        ? item.online
            ? "运行中"
            : "已暂停"
        : item.foreign
          ? "其他服务器"
          : local?.source === "catalog"
            ? "已下架"
            : "无关联服务";
    const versionLabel =
        formatReleaseVersion(pkg?.version) ||
        formatReleaseVersion(local?.version);

    const overviewStats: Array<{
        label: string;
        value: string;
        tabular?: boolean;
    }> = [
        ...(versionLabel
            ? [{ label: "版本", value: versionLabel, tabular: true }]
            : []),
        ...(size !== undefined
            ? [{ label: "大小", value: formatPackageSize(size), tabular: true }]
            : []),
        {
            label: "权限",
            value: `${permissions.length.toLocaleString("zh-CN")} 项`,
            tabular: true,
        },
        { label: "服务状态", value: service },
        { label: "来源", value: source },
    ];

    return (
        <VStack
            gap={4}
            width="100%"
            data-app-detail="true"
            data-app-detail-id={item.appId}
        >
            <VStack
                data-macos-group="true"
                data-app-detail-hero="true"
                padding={4}
                gap={4}
                width="100%"
            >
                <HStack gap={4} wrap="wrap" vAlign="center" width="100%">
                    <StoreAppIcon item={item} size={60} />
                    <StackItem
                        size="fill"
                        style={{ flexBasis: "12rem", minWidth: 0 }}
                    >
                        <VStack gap={1} width="100%">
                            <Heading
                                level={1}
                                style={{
                                    overflowWrap: "anywhere",
                                    fontSize: wide
                                        ? undefined
                                        : "var(--font-size-xl)",
                                }}
                            >
                                {item.name}
                            </Heading>
                            <Text
                                color="secondary"
                                data-selectable="true"
                                style={{ overflowWrap: "anywhere" }}
                            >
                                {description || "暂无简介"}
                            </Text>
                        </VStack>
                    </StackItem>
                    <HStack gap={2} wrap="wrap" vAlign="center">
                        <StoreActionButton
                            action={action}
                            busy={busy}
                            onAction={onAction}
                        />
                        {action === "update" && (
                            <Button
                                size="sm"
                                label="打开"
                                variant="secondary"
                                onClick={onOpen}
                            />
                        )}
                        <AppMoreMenu
                            label={item.name + " 更多操作"}
                            onRemove={onRemove}
                            onService={onService}
                            disabled={busy}
                        />
                    </HStack>
                </HStack>
                {item.conflict && (
                    <Banner
                        status="warning"
                        container="card"
                        title="存在同名来源冲突"
                        description="本机已安装其他服务器分发的同名应用，卸载后才能从这里获取。"
                    />
                )}
                <Divider />
                <Grid
                    columns={{ minWidth: 96, max: 5, repeat: "fit" }}
                    gap={3}
                    width="100%"
                    aria-label="应用概况"
                    data-app-overview-strip="true"
                >
                    {overviewStats.map((stat) => (
                        <VStack
                            key={stat.label}
                            gap={0.5}
                            data-app-overview-item="true"
                        >
                            <Text type="supporting" color="secondary">
                                {stat.label}
                            </Text>
                            <Text
                                weight="semibold"
                                hasTabularNumbers={stat.tabular}
                            >
                                {stat.value}
                            </Text>
                        </VStack>
                    ))}
                </Grid>
            </VStack>

            <AppCenterGroup
                section="permissions"
                title="权限与隐私"
                count={permissions.length > 0 ? permissions.length : undefined}
                paddingBlock={2}
                gap={3}
            >
                {permissions.length ? (
                    <List
                        aria-label="应用权限"
                        density="compact"
                        edge="flush"
                        hasDividers
                    >
                        {permissions.map((permission) => (
                            <ListItem
                                key={permission}
                                label={permissionLabel(permission)}
                                description={
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        data-selectable="true"
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {permission}
                                    </Text>
                                }
                            />
                        ))}
                    </List>
                ) : (
                    <Text color="secondary">没有声明权限</Text>
                )}
                <Divider />
                <VStack gap={1.5} width="100%">
                    <HStack gap={2} vAlign="center">
                        <Text type="label" weight="semibold" color="secondary">
                            网络来源
                        </Text>
                        {origins.length > 0 && (
                            <Badge
                                variant="neutral"
                                label={origins.length.toLocaleString("zh-CN")}
                                style={{
                                    flexShrink: 0,
                                    fontVariantNumeric: "tabular-nums",
                                }}
                            />
                        )}
                    </HStack>
                    {origins.length ? (
                        <List
                            aria-label="网络来源"
                            density="compact"
                            edge="flush"
                            hasDividers
                        >
                            {origins.map((origin) => (
                                <ListItem
                                    key={origin}
                                    label={
                                        <Text
                                            type="code"
                                            data-selectable="true"
                                            style={{ overflowWrap: "anywhere" }}
                                        >
                                            {origin}
                                        </Text>
                                    }
                                />
                            ))}
                        </List>
                    ) : (
                        <Text color="secondary">没有声明网络来源</Text>
                    )}
                </VStack>
            </AppCenterGroup>

            <AppCenterGroup section="info" title="信息" paddingBlock={3}>
                <MetadataList
                    data-selectable="true"
                    label={{ position: "start", width: "7.5rem" }}
                >
                    <MetadataListItem label="应用标识">
                        <Text type="code" style={{ overflowWrap: "anywhere" }}>
                            {item.appId}
                        </Text>
                    </MetadataListItem>
                    <MetadataListItem label="目录客户端版本">
                        <Text hasTabularNumbers>
                            {formatReleaseVersion(pkg?.version) || "—"}
                        </Text>
                    </MetadataListItem>
                    <MetadataListItem label="已装版本">
                        <Text hasTabularNumbers>
                            {formatReleaseVersion(local?.version) || "—"}
                        </Text>
                    </MetadataListItem>
                    <MetadataListItem label="服务端版本">
                        <Text hasTabularNumbers>
                            {formatReleaseVersion(item.version) || "—"}
                        </Text>
                    </MetadataListItem>
                    <MetadataListItem label="分发来源">
                        <Text style={{ overflowWrap: "anywhere" }}>
                            {local?.distributor || source}
                        </Text>
                    </MetadataListItem>
                    <MetadataListItem label="兼容性">
                        {local?.source === "builtin"
                            ? "随宿主交付"
                            : "macOS、Web 可安装 · iOS 仅浏览"}
                    </MetadataListItem>
                </MetadataList>
            </AppCenterGroup>

            {item.cover && (
                <AppCenterGroup
                    section="preview"
                    title="预览图"
                    paddingBlock={3}
                    gap={2}
                >
                    <Card
                        padding={0}
                        elevation="none"
                        style={{
                            width: "min(360px, 100%)",
                            overflow: "hidden",
                        }}
                    >
                        <AppArtwork
                            cover={item.cover}
                            alt={`${item.name} 预览图`}
                            label={`放大查看 ${item.name} 预览图`}
                            onPreview={() => setPreviewOpen(true)}
                        />
                    </Card>
                    <Text type="supporting" color="secondary">
                        点击预览图放大查看
                    </Text>
                    <Lightbox
                        isOpen={previewOpen}
                        onOpenChange={setPreviewOpen}
                        hasZoom
                        media={{
                            src: item.cover,
                            alt: `${item.name} 预览图`,
                        }}
                    />
                </AppCenterGroup>
            )}
        </VStack>
    );
}
