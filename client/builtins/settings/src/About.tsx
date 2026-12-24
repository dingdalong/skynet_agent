import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Center,
    Divider,
    EmptyState,
    Heading,
    HStack,
    Icon,
    IconButton,
    List,
    ListItem,
    MetadataList,
    MetadataListItem,
    Skeleton,
    StatusDot,
    Table,
    Text,
    TextInput,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { useClipboard, useMediaQuery } from "@astryxdesign/core/hooks";
import {
    ArrowPathIcon,
    CheckIcon,
    ClipboardDocumentIcon,
} from "@heroicons/react/24/outline";
import { request } from "@skynet/app-sdk";
import type { AppSnapshot } from "@skynet/contracts";
import {
    buildAboutAppRows,
    filterAboutRows,
    formatDiagnosticSummary,
    formatVersion,
    type AboutAppRow,
    type OnlineNode,
} from "./presentation";

const ABOUT_PAGE_SIZE = 24;

export function About({
    snapshot,
    refreshToken = 0,
    onLoadingChange,
}: {
    snapshot: Pick<AppSnapshot, "apps" | "about" | "capabilities">;
    refreshToken?: number;
    onLoadingChange?: (loading: boolean) => void;
}) {
    const { about, apps, capabilities } = snapshot;
    const showToast = useToast();
    const wideTable = useMediaQuery("(min-width: 560px)");
    const { copy, isCopied } = useClipboard({
        announce: "已复制版本信息",
    });
    const [localRefresh, setLocalRefresh] = useState(0);
    const [query, setQuery] = useState("");
    const [visibleLimit, setVisibleLimit] = useState(ABOUT_PAGE_SIZE);
    const [online, setOnline] = useState<OnlineNode[]>();
    const [loading, setLoading] = useState(true);
    const [error, setError] = useState("");
    const loadedOnce = useRef(false);

    const loadVersions = useCallback(
        (notifySuccess: boolean) => {
            let active = true;
            setLoading(true);
            onLoadingChange?.(true);
            setError("");
            void request("settings.onlineVersions").then(
                (result) => {
                    if (!active) return;
                    setOnline((result.online as unknown as OnlineNode[]) ?? []);
                    setLoading(false);
                    onLoadingChange?.(false);
                    if (notifySuccess && loadedOnce.current) {
                        showToast({
                            uniqueID: "settings-versions-refreshed",
                            body: "版本信息已刷新",
                            type: "info",
                            autoHideDuration: 2200,
                        });
                    }
                    loadedOnce.current = true;
                },
                (failure) => {
                    if (!active) return;
                    setError(
                        failure instanceof Error
                            ? failure.message
                            : String(failure),
                    );
                    setLoading(false);
                    onLoadingChange?.(false);
                },
            );
            return () => {
                active = false;
            };
        },
        [onLoadingChange, showToast],
    );

    useEffect(() => {
        return loadVersions(refreshToken > 0 || localRefresh > 0);
    }, [about?.catalogRevision, refreshToken, localRefresh, loadVersions]);

    const rows = useMemo(
        () =>
            buildAboutAppRows(
                apps,
                online,
                loading && online === undefined,
                Boolean(error),
            ),
        [apps, online, loading, error],
    );

    const duplicateNames = useMemo(() => {
        const counts = new Map<string, number>();
        for (const row of rows) {
            const key = row.name.trim();
            counts.set(key, (counts.get(key) ?? 0) + 1);
        }
        return new Set(
            [...counts.entries()]
                .filter(([, count]) => count > 1)
                .map(([name]) => name),
        );
    }, [rows]);

    const visibleRows = useMemo(
        () => filterAboutRows(rows, query),
        [rows, query],
    );
    const displayedRows = useMemo(
        () => visibleRows.slice(0, visibleLimit),
        [visibleRows, visibleLimit],
    );
    const hasMoreRows = visibleRows.length > displayedRows.length;

    useEffect(() => {
        setVisibleLimit(ABOUT_PAGE_SIZE);
    }, [query]);

    const handleCopyDiagnostics = async () => {
        const summary = formatDiagnosticSummary({ about, capabilities, rows });
        const copied = await copy(summary);
        if (copied) {
            showToast({
                uniqueID: "settings-copy-diagnostics",
                body: "已复制版本信息",
                type: "info",
                autoHideDuration: 2200,
            });
        } else {
            showToast({
                uniqueID: "settings-copy-diagnostics-failed",
                body: "无法写入剪贴板，请手动复制",
                type: "error",
            });
        }
    };

    const clientVersion = formatVersion(about?.clientVersion);
    const gatewayVersion = formatVersion(about?.gatewayVersion);
    const hasGatewayVersion = Boolean(about?.gatewayVersion?.trim());

    const columns = useMemo(
        () => [
            {
                key: "name",
                header: "应用",
                renderCell: (row: AboutAppRow) => {
                    const showId = duplicateNames.has(row.name.trim());
                    return (
                        <VStack gap={0} style={{ minWidth: 0 }}>
                            <Text type="label" weight="semibold" maxLines={1}>
                                {row.name}
                            </Text>
                            {showId && (
                                <Text
                                    type="supporting"
                                    color="secondary"
                                    maxLines={1}
                                    data-selectable="true"
                                >
                                    {row.id}
                                </Text>
                            )}
                        </VStack>
                    );
                },
            },
            {
                key: "localVersion",
                header: "客户端",
                renderCell: (row: AboutAppRow) => (
                    <Text maxLines={1} hasTabularNumbers data-selectable="true">
                        {row.localVersion}
                    </Text>
                ),
            },
            {
                key: "serverVersion",
                header: "服务端",
                renderCell: (row: AboutAppRow) => (
                    <Text maxLines={1} hasTabularNumbers data-selectable="true">
                        {row.serverVersion}
                    </Text>
                ),
            },
            {
                key: "statusLabel",
                header: "状态",
                align: "end" as const,
                renderCell: (row: AboutAppRow) => (
                    <Badge
                        variant={row.statusVariant}
                        label={row.statusLabel}
                        style={{ flexShrink: 0 }}
                    />
                ),
            },
        ],
        [duplicateNames],
    );

    return (
        <VStack gap={5} width="100%">
            <VStack data-macos-group="true" padding={4} gap={3} width="100%">
                <HStack hAlign="between" vAlign="center" gap={3} wrap="wrap">
                    <HStack gap={2} vAlign="center" wrap="wrap">
                        <Heading level={2}>Skynet Agent</Heading>
                        <Text
                            color="secondary"
                            hasTabularNumbers
                            data-selectable="true"
                        >
                            {clientVersion}
                        </Text>
                    </HStack>
                    <HStack gap={1} vAlign="center">
                        <IconButton
                            label="刷新版本"
                            tooltip="刷新版本"
                            variant="ghost"
                            size="sm"
                            icon={
                                <Icon
                                    icon={ArrowPathIcon}
                                    size="sm"
                                    className={
                                        loading ? "skynet-spin" : undefined
                                    }
                                />
                            }
                            isDisabled={loading}
                            onClick={() =>
                                setLocalRefresh((value) => value + 1)
                            }
                        />
                        <IconButton
                            label={isCopied ? "已复制信息" : "复制诊断信息"}
                            tooltip={isCopied ? "已复制信息" : "复制诊断信息"}
                            variant="secondary"
                            size="sm"
                            icon={
                                <Icon
                                    icon={
                                        isCopied
                                            ? CheckIcon
                                            : ClipboardDocumentIcon
                                    }
                                    size="sm"
                                    color={isCopied ? "success" : undefined}
                                    className={
                                        isCopied ? "skynet-pop" : undefined
                                    }
                                />
                            }
                            onClick={() => void handleCopyDiagnostics()}
                        />
                    </HStack>
                </HStack>

                <Divider />

                <MetadataList data-selectable="true">
                    <MetadataListItem label="Gateway">
                        <HStack gap={1.5} vAlign="center">
                            <StatusDot
                                variant={
                                    hasGatewayVersion ? "success" : "neutral"
                                }
                                label={gatewayVersion}
                            />
                            <Text type="body" hasTabularNumbers>
                                {gatewayVersion}
                            </Text>
                        </HStack>
                    </MetadataListItem>
                </MetadataList>
            </VStack>

            <VStack gap={2} width="100%">
                <HStack hAlign="between" vAlign="center" wrap="wrap" gap={2}>
                    <HStack
                        data-macos-section-label="true"
                        gap={2}
                        vAlign="center"
                    >
                        <Heading level={3} accessibilityLevel={2}>
                            子应用
                        </Heading>
                        <Badge
                            variant="neutral"
                            label={
                                query.trim()
                                    ? `${visibleRows.length.toLocaleString("zh-CN")} / ${rows.length.toLocaleString("zh-CN")}`
                                    : rows.length.toLocaleString("zh-CN")
                            }
                            style={{
                                flexShrink: 0,
                                fontVariantNumeric: "tabular-nums",
                            }}
                        />
                    </HStack>
                    {(rows.length > 8 || Boolean(query)) && (
                        <TextInput
                            type="search"
                            enterKeyHint="search"
                            label="搜索子应用版本"
                            isLabelHidden
                            size="sm"
                            placeholder="搜索应用名或版本…"
                            startIcon="search"
                            hasClear
                            width="min(220px, 100%)"
                            value={query}
                            onChange={setQuery}
                        />
                    )}
                </HStack>

                {error && (
                    <Banner
                        data-selectable="true"
                        status="error"
                        title="读取服务端版本失败"
                        description={error}
                        endContent={
                            <Button
                                label="重试"
                                variant="secondary"
                                size="sm"
                                onClick={() =>
                                    setLocalRefresh((value) => value + 1)
                                }
                            />
                        }
                    />
                )}

                {loading && online === undefined && rows.length === 0 ? (
                    <VStack data-macos-group="true" padding={4} width="100%">
                        <VStack gap={2}>
                            {[0, 1, 2].map((index) => (
                                <Skeleton
                                    key={index}
                                    width="100%"
                                    height={24}
                                    radius={1}
                                    index={index}
                                />
                            ))}
                        </VStack>
                    </VStack>
                ) : visibleRows.length === 0 ? (
                    <VStack data-macos-group="true" padding={4} width="100%">
                        <EmptyState
                            isCompact
                            title={
                                query.trim()
                                    ? "没有匹配的子应用"
                                    : "暂无子应用版本信息"
                            }
                            actions={
                                query.trim() ? (
                                    <Button
                                        label="清除搜索"
                                        size="sm"
                                        variant="secondary"
                                        onClick={() => setQuery("")}
                                    />
                                ) : undefined
                            }
                        />
                    </VStack>
                ) : wideTable ? (
                    <VStack gap={3} width="100%">
                        <VStack
                            data-macos-group="true"
                            paddingInline={4}
                            paddingBlock={2}
                            width="100%"
                            style={{ overflow: "hidden" }}
                        >
                            <Table
                                data={displayedRows}
                                idKey="id"
                                columns={columns}
                                density="compact"
                                textOverflow="truncate"
                                hasHover
                            />
                        </VStack>
                        {hasMoreRows && (
                            <Center>
                                <Button
                                    size="sm"
                                    variant="secondary"
                                    label={`显示更多（剩余 ${(visibleRows.length - displayedRows.length).toLocaleString("zh-CN")} 项）`}
                                    onClick={() =>
                                        setVisibleLimit(
                                            (n) => n + ABOUT_PAGE_SIZE,
                                        )
                                    }
                                />
                            </Center>
                        )}
                    </VStack>
                ) : (
                    <VStack gap={3} width="100%">
                        <VStack
                            data-macos-group="true"
                            paddingInline={3}
                            paddingBlock={1}
                            width="100%"
                        >
                            <List
                                aria-label="子应用版本"
                                density="compact"
                                hasDividers
                                edge="flush"
                                data-selectable="true"
                            >
                                {displayedRows.map((row) => {
                                    const showId = duplicateNames.has(
                                        row.name.trim(),
                                    );
                                    return (
                                        <ListItem
                                            key={row.id}
                                            label={row.name}
                                            description={
                                                <VStack gap={0.5}>
                                                    {showId && (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                            style={{
                                                                overflowWrap:
                                                                    "anywhere",
                                                            }}
                                                        >
                                                            {row.id}
                                                        </Text>
                                                    )}
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                        hasTabularNumbers
                                                        style={{
                                                            overflowWrap:
                                                                "anywhere",
                                                        }}
                                                    >
                                                        客户端{" "}
                                                        {row.localVersion} ·
                                                        服务端{" "}
                                                        {row.serverVersion}
                                                    </Text>
                                                </VStack>
                                            }
                                            endContent={
                                                <Badge
                                                    variant={row.statusVariant}
                                                    label={row.statusLabel}
                                                    style={{ flexShrink: 0 }}
                                                />
                                            }
                                        />
                                    );
                                })}
                            </List>
                        </VStack>
                        {hasMoreRows && (
                            <Center>
                                <Button
                                    size="sm"
                                    variant="secondary"
                                    label={`显示更多（剩余 ${(visibleRows.length - displayedRows.length).toLocaleString("zh-CN")} 项）`}
                                    onClick={() =>
                                        setVisibleLimit(
                                            (n) => n + ABOUT_PAGE_SIZE,
                                        )
                                    }
                                />
                            </Center>
                        )}
                    </VStack>
                )}
            </VStack>
        </VStack>
    );
}
