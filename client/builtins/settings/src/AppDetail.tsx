import { useLayoutEffect, useRef, type ReactNode } from "react";
import {
    Badge,
    Banner,
    Button,
    Heading,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    List,
    ListItem,
    MetadataList,
    MetadataListItem,
    StatusDot,
    Text,
    VStack,
} from "@astryxdesign/core";
import { ChevronLeftIcon } from "@heroicons/react/24/outline";
import {
    appSourceLabel,
    formatPackageSize,
    formatReleaseVersion,
    permissionLabel,
    type AppSummary,
} from "@skynet/contracts";
import { SettingsAppIcon } from "./SettingsAppIcon";
import { appStatusMeta } from "./presentation";

function DetailGroup({
    section,
    title,
    count,
    emptyText,
    paddingBlock,
    children,
}: {
    section: string;
    title: string;
    count?: number;
    emptyText?: string;
    paddingBlock?: 1 | 2 | 3 | 4;
    children?: ReactNode;
}) {
    const hasContent = count === undefined || count > 0;
    return (
        <VStack gap={1.5} width="100%" data-app-detail-section={section}>
            <HStack data-macos-section-label="true" gap={2} vAlign="center">
                <Heading level={3} accessibilityLevel={2}>
                    {title}
                </Heading>
                {count !== undefined && count > 0 && (
                    <Badge
                        variant="neutral"
                        label={count.toLocaleString("zh-CN")}
                        style={{
                            flexShrink: 0,
                            fontVariantNumeric: "tabular-nums",
                        }}
                    />
                )}
            </HStack>
            <VStack
                data-macos-group="true"
                paddingInline={4}
                paddingBlock={paddingBlock ?? (hasContent ? 1 : 2)}
                width="100%"
            >
                {hasContent ? (
                    children
                ) : (
                    <Text color="secondary">{emptyText}</Text>
                )}
            </VStack>
        </VStack>
    );
}

export function AppDetail({
    entry,
    wide,
    shellError,
    snapshotError,
    onDismissShellError,
    onBack,
}: {
    entry: AppSummary;
    wide: boolean;
    shellError?: string;
    snapshotError?: string;
    onDismissShellError?: () => void;
    onBack: () => void;
}) {
    const backButtonRef = useRef<HTMLButtonElement>(null);
    const actions = Object.entries(entry.actions ?? {});
    const statusMeta = appStatusMeta(entry.status);
    const versionLabel = formatReleaseVersion(entry.version) || "未上报";
    const summaryLine = `版本 ${versionLabel} · ${appSourceLabel(entry.source)} · ${formatPackageSize(entry.size)}`;

    useLayoutEffect(() => {
        const focusBack = () => {
            backButtonRef.current?.focus({ preventScroll: true });
        };
        const modalDialog =
            document.querySelector<HTMLDialogElement>("dialog[open]");
        if (modalDialog) {
            modalDialog.addEventListener("close", focusBack, { once: true });
            return () => {
                modalDialog.removeEventListener("close", focusBack);
            };
        }
        focusBack();
    }, [entry.id]);

    return (
        <Layout
            height="fill"
            contentWidth="48rem"
            data-app-detail="true"
            data-app-detail-id={entry.id}
            content={
                <LayoutContent
                    isScrollable
                    padding={wide ? 5 : 4}
                    style={{
                        paddingBlockStart: "var(--spacing-3)",
                        overscrollBehavior: "contain",
                    }}
                >
                    <VStack
                        as="section"
                        data-settings-content
                        gap={4}
                        width="100%"
                    >
                        {shellError && (
                            <Banner
                                data-selectable="true"
                                status="error"
                                title="操作未完成"
                                description={shellError}
                                onDismiss={onDismissShellError}
                            />
                        )}
                        {snapshotError && (
                            <Banner
                                data-selectable="true"
                                status="error"
                                title="应用运行时已停止"
                                description={snapshotError}
                            />
                        )}

                        <VStack gap={2} width="100%">
                            <HStack hAlign="start" vAlign="center" width="100%">
                                <Button
                                    ref={backButtonRef}
                                    label="返回应用"
                                    variant="ghost"
                                    size="sm"
                                    style={{
                                        marginInlineStart:
                                            "calc(var(--spacing-2) * -1)",
                                    }}
                                    icon={
                                        <Icon
                                            icon={ChevronLeftIcon}
                                            size="sm"
                                        />
                                    }
                                    onClick={onBack}
                                />
                            </HStack>

                            <HStack
                                data-macos-group="true"
                                data-app-detail-hero="true"
                                padding={4}
                                gap={3}
                                vAlign="start"
                                width="100%"
                            >
                                <SettingsAppIcon app={entry} size={48} />
                                <VStack
                                    gap={1}
                                    style={{ flex: 1, minWidth: 0 }}
                                >
                                    <Heading
                                        level={1}
                                        style={{
                                            minWidth: 0,
                                            overflowWrap: "anywhere",
                                            fontSize: wide
                                                ? undefined
                                                : "var(--font-size-xl)",
                                        }}
                                    >
                                        {entry.name}
                                    </Heading>
                                    <HStack gap={2} vAlign="center" wrap="wrap">
                                        <Badge
                                            variant={statusMeta.badgeVariant}
                                            label={statusMeta.label}
                                            style={{ flexShrink: 0 }}
                                        />
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            hasTabularNumbers
                                            style={{
                                                overflowWrap: "anywhere",
                                            }}
                                        >
                                            {summaryLine}
                                        </Text>
                                    </HStack>
                                    {entry.description && (
                                        <Text
                                            color="secondary"
                                            style={{
                                                overflowWrap: "anywhere",
                                            }}
                                        >
                                            {entry.description}
                                        </Text>
                                    )}
                                </VStack>
                            </HStack>
                        </VStack>

                        {entry.status === "failed" && (
                            <Banner
                                data-selectable="true"
                                status="error"
                                title="应用运行异常"
                                description={[
                                    entry.error,
                                    "在后台列表关闭应用后重新打开。",
                                ]
                                    .filter(Boolean)
                                    .join(" ")}
                            />
                        )}

                        <DetailGroup
                            section="permissions"
                            title="权限"
                            count={entry.permissions.length}
                            emptyText="没有声明权限"
                        >
                            <List
                                aria-label="权限"
                                density="compact"
                                hasDividers
                                edge="flush"
                            >
                                {entry.permissions.map((permission) => (
                                    <ListItem
                                        key={permission}
                                        label={permissionLabel(permission)}
                                        description={
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                data-selectable="true"
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {permission}
                                            </Text>
                                        }
                                    />
                                ))}
                            </List>
                        </DetailGroup>

                        <DetailGroup
                            section="network"
                            title="网络访问"
                            count={entry.networkOrigins.length}
                            emptyText="没有声明网络来源"
                        >
                            <List
                                aria-label="网络访问"
                                density="compact"
                                hasDividers
                                edge="flush"
                            >
                                {entry.networkOrigins.map((origin) => (
                                    <ListItem
                                        key={origin}
                                        label={
                                            <Text
                                                type="code"
                                                data-selectable="true"
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {origin}
                                            </Text>
                                        }
                                    />
                                ))}
                            </List>
                        </DetailGroup>

                        <DetailGroup
                            section="actions"
                            title="共享动作"
                            count={actions.length}
                            emptyText="没有共享动作"
                        >
                            <List
                                aria-label="共享动作"
                                density="compact"
                                hasDividers
                                edge="flush"
                            >
                                {actions.map(([name, action]) => (
                                    <ListItem
                                        key={name}
                                        label={action.title}
                                        description={
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                data-selectable="true"
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {name}
                                            </Text>
                                        }
                                    />
                                ))}
                            </List>
                        </DetailGroup>

                        <DetailGroup
                            section="info"
                            title="信息"
                            paddingBlock={3}
                        >
                            <MetadataList
                                data-selectable="true"
                                label={{
                                    position: "start",
                                    width: "6.5rem",
                                }}
                            >
                                <MetadataListItem label="应用标识">
                                    <Text style={{ overflowWrap: "anywhere" }}>
                                        {entry.id}
                                    </Text>
                                </MetadataListItem>
                                <MetadataListItem label="版本">
                                    <Text hasTabularNumbers>
                                        {versionLabel}
                                    </Text>
                                </MetadataListItem>
                                <MetadataListItem label="来源">
                                    {appSourceLabel(entry.source)}
                                </MetadataListItem>
                                {entry.distributor && (
                                    <MetadataListItem label="分发服务器">
                                        <Text
                                            style={{
                                                overflowWrap: "anywhere",
                                            }}
                                        >
                                            {entry.distributor}
                                        </Text>
                                    </MetadataListItem>
                                )}
                                <MetadataListItem label="应用包大小">
                                    <Text hasTabularNumbers>
                                        {formatPackageSize(entry.size)}
                                    </Text>
                                </MetadataListItem>
                                <MetadataListItem label="运行状态">
                                    <HStack gap={1.5} vAlign="center">
                                        <StatusDot
                                            variant={statusMeta.dotVariant}
                                            isPulsing={statusMeta.pulsing}
                                            label={statusMeta.label}
                                        />
                                        <Text>{statusMeta.label}</Text>
                                    </HStack>
                                </MetadataListItem>
                                {entry.pid > 0 && (
                                    <MetadataListItem label="进程编号">
                                        <Text hasTabularNumbers>
                                            {entry.pid}
                                        </Text>
                                    </MetadataListItem>
                                )}
                            </MetadataList>
                        </DetailGroup>
                    </VStack>
                </LayoutContent>
            }
        />
    );
}
