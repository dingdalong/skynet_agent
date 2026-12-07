import {
    Button,
    Card,
    DropdownMenu,
    Heading,
    HStack,
    Icon,
    IconButton,
    List,
    ListItem,
    MetadataList,
    MetadataListItem,
    Section,
    StackItem,
    Text,
    Token,
    VStack,
} from "@astryxdesign/core";
import { EllipsisHorizontalIcon } from "@heroicons/react/24/outline";
import {
    appSourceLabel,
    formatPackageSize,
    permissionLabel,
} from "@skynet/contracts";
import { AppArtwork } from "./AppCenterViews";
import type { StoreAction, StoreApp } from "./presentation";

const actionLabels: Record<StoreAction, string> = {
    get: "获取",
    update: "更新",
    open: "打开",
    browse: "仅浏览",
    "other-source": "来源受限",
    unavailable: "暂无客户端",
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
            isDisabled={
                busy ||
                action === "browse" ||
                action === "unavailable" ||
                action === "other-source"
            }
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
    onAction,
    onOpen,
    onRemove,
    onService,
}: {
    item: StoreApp;
    action: StoreAction;
    busy: boolean;
    onAction: () => void;
    onOpen: () => void;
    onRemove?: () => void;
    onService?: () => void;
}) {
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
            ? "服务运行中"
            : "服务已暂停"
        : item.foreign
          ? "由其他服务器分发"
          : local?.source === "catalog"
            ? "已下架"
            : "无关联服务";
    const versionLabel = pkg?.version?.trim() || local?.version?.trim() || "";
    return (
        <VStack gap={5} width="100%">
            <Card padding={4} elevation="none">
                <HStack gap={4} wrap="wrap" vAlign="center" width="100%">
                    <VStack
                        gap={2}
                        width="min(12rem, 100%)"
                        style={{ flexShrink: 0 }}
                    >
                        <AppArtwork cover={item.cover} />
                    </VStack>
                    <StackItem
                        size="fill"
                        style={{ flexBasis: "14rem", minWidth: 0 }}
                    >
                        <VStack gap={2} width="100%">
                            <Heading
                                level={2}
                                style={{ overflowWrap: "anywhere" }}
                            >
                                {item.name}
                            </Heading>
                            <Text color="secondary" maxLines={2}>
                                {description || "暂无简介"}
                            </Text>
                            {item.conflict && (
                                <Text size="sm" color="secondary">
                                    {"本机已安装" +
                                        (item.conflict.source === "local"
                                            ? "开发包形式"
                                            : "其他服务器分发") +
                                        "的同名应用，卸载后才能从这里获取。"}
                                </Text>
                            )}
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
                        </VStack>
                    </StackItem>
                </HStack>
            </Card>
            <HStack gap={2} wrap="wrap" aria-label="应用概况">
                {versionLabel ? <Token label={versionLabel} /> : null}
                {size !== undefined && (
                    <Token label={formatPackageSize(size)} />
                )}
                <Token
                    label={`${permissions.length.toLocaleString("zh-CN")} 项权限`}
                />
                <Token label={service} />
                <Token label={source} />
            </HStack>
            <Section variant="muted" padding={4}>
                <VStack gap={2}>
                    <Heading level={3}>简介</Heading>
                    <Text
                        data-selectable="true"
                        style={{ overflowWrap: "anywhere" }}
                    >
                        {description || "该应用尚未提供简介。"}
                    </Text>
                </VStack>
            </Section>
            <Section padding={4}>
                <VStack gap={3}>
                    <Heading level={3}>权限与隐私</Heading>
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
                                            type="code"
                                            size="sm"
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
                    <Heading level={4}>网络来源</Heading>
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
                                            size="sm"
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
            </Section>
            <MetadataList title="信息" data-selectable="true">
                <MetadataListItem label="应用标识">
                    <Text type="code" style={{ overflowWrap: "anywhere" }}>
                        {item.appId}
                    </Text>
                </MetadataListItem>
                <MetadataListItem label="目录客户端版本">
                    <Text hasTabularNumbers>{pkg?.version || "—"}</Text>
                </MetadataListItem>
                <MetadataListItem label="已装版本">
                    <Text hasTabularNumbers>{local?.version || "—"}</Text>
                </MetadataListItem>
                <MetadataListItem label="构建">
                    <Text type="code" style={{ overflowWrap: "anywhere" }}>
                        {pkg?.build || local?.build || "—"}
                    </Text>
                </MetadataListItem>
                <MetadataListItem label="服务端版本">
                    <Text hasTabularNumbers>{item.version || "—"}</Text>
                </MetadataListItem>
                <MetadataListItem label="分发来源">
                    <Text style={{ overflowWrap: "anywhere" }}>
                        {local?.distributor || source}
                    </Text>
                </MetadataListItem>
                <MetadataListItem label="兼容性">
                    {local?.source === "builtin"
                        ? "随宿主交付"
                        : "macOS 可安装 · iOS、Web 仅浏览"}
                </MetadataListItem>
            </MetadataList>
        </VStack>
    );
}
