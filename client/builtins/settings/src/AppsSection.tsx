import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import {
    Avatar,
    Badge,
    Banner,
    Button,
    Center,
    EmptyState,
    Heading,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    LayoutHeader,
    List,
    ListItem,
    TextInput,
    ToggleButton,
    ToggleButtonGroup,
    VStack,
} from "@astryxdesign/core";
import { ChevronRightIcon, CubeIcon } from "@heroicons/react/24/outline";
import {
    appSourceLabel,
    formatReleaseVersion,
    type AppSummary,
} from "@skynet/contracts";
import { builtinAppArtworkSrc } from "../../../packages/tokens/artwork";
import { AppDetail } from "./AppDetail";
import {
    filterSettingsApps,
    groupApps,
    type SettingsAppFilter,
} from "./presentation";

export function SettingsAppIcon({
    app,
    size = 32,
}: {
    app: Pick<AppSummary, "id" | "name" | "source">;
    size?: 32 | 48;
}) {
    const artworkSrc = builtinAppArtworkSrc({
        id: app.id,
        source: app.source,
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
                data-settings-app-icon="artwork"
                data-settings-app-icon-id={app.id}
            >
                <Avatar
                    src={artworkSrc}
                    name={app.name}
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
            data-settings-app-icon="fallback"
            data-settings-app-icon-id={app.id}
        >
            <Center axis="both" width="100%" height="100%">
                <Icon
                    icon={CubeIcon}
                    size={size >= 48 ? "md" : "sm"}
                    color="secondary"
                />
            </Center>
        </HStack>
    );
}

export function AppsSection({
    apps,
    wide,
    shellError,
    snapshotError,
    leaveRequestNonce,
    onDismissShellError,
}: {
    apps: AppSummary[];
    wide: boolean;
    shellError?: string;
    snapshotError?: string;
    leaveRequestNonce: number;
    onDismissShellError?: () => void;
}) {
    const [selected, setSelected] = useState<string>();
    const [query, setQuery] = useState("");
    const [filter, setFilter] = useState<SettingsAppFilter>("all");
    const listScrollRef = useRef<HTMLDivElement>(null);
    const savedScrollRef = useRef(0);
    const pendingReturnIdRef = useRef<string | null>(null);
    const lastLeaveNonceRef = useRef(leaveRequestNonce);
    const entry = apps.find((app) => app.id === selected);

    useEffect(() => {
        if (selected && !entry) setSelected(undefined);
    }, [selected, entry]);

    useEffect(() => {
        if (leaveRequestNonce === lastLeaveNonceRef.current) return;
        lastLeaveNonceRef.current = leaveRequestNonce;
        setSelected(undefined);
    }, [leaveRequestNonce]);

    function openApp(id: string) {
        savedScrollRef.current = listScrollRef.current?.scrollTop ?? 0;
        pendingReturnIdRef.current = id;
        setSelected(id);
    }

    useLayoutEffect(() => {
        if (entry || !pendingReturnIdRef.current) return;
        const returnId = pendingReturnIdRef.current;
        pendingReturnIdRef.current = null;
        if (listScrollRef.current) {
            listScrollRef.current.scrollTop = savedScrollRef.current;
        }
        const scope = listScrollRef.current ?? document;
        const row = Array.from(
            scope.querySelectorAll<HTMLElement>("[data-settings-app]"),
        ).find((el) => el.dataset.settingsApp === returnId);
        const button = row?.querySelector<HTMLElement>("button");
        button?.focus({ preventScroll: true });
    }, [entry]);

    const visibleApps = useMemo(
        () => filterSettingsApps(apps, query, filter),
        [apps, query, filter],
    );
    const failedCount = useMemo(
        () => apps.filter((item) => item.status === "failed").length,
        [apps],
    );
    const showControls = apps.length > 6 || Boolean(query) || filter !== "all";

    if (entry) {
        return (
            <AppDetail
                entry={entry}
                wide={wide}
                shellError={shellError}
                snapshotError={snapshotError}
                onDismissShellError={onDismissShellError}
                onBack={() => setSelected(undefined)}
            />
        );
    }

    const { builtin, installed } = groupApps(visibleApps);
    const groups = [
        ...(filter !== "installed" ? [{ label: "内置", items: builtin }] : []),
        ...(filter !== "builtin"
            ? [{ label: "已安装", items: installed }]
            : []),
    ];

    return (
        <Layout
            height="fill"
            contentWidth="48rem"
            header={
                <LayoutHeader
                    padding={wide ? 5 : 4}
                    style={{
                        paddingBlockEnd: "var(--spacing-1)",
                    }}
                >
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={3}
                        width="100%"
                    >
                        <Heading level={1}>应用</Heading>
                    </HStack>
                </LayoutHeader>
            }
            content={
                <LayoutContent
                    ref={listScrollRef}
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
                        gap={5}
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
                        {showControls && (
                            <HStack
                                gap={2}
                                wrap="wrap"
                                vAlign="center"
                                hAlign="between"
                            >
                                <TextInput
                                    type="search"
                                    enterKeyHint="search"
                                    label="搜索应用"
                                    isLabelHidden
                                    size="sm"
                                    placeholder="搜索应用名称或版本…"
                                    startIcon="search"
                                    hasClear
                                    width="min(240px, 100%)"
                                    value={query}
                                    onChange={setQuery}
                                />
                                <ToggleButtonGroup
                                    label="筛选应用"
                                    value={filter}
                                    onChange={(value) =>
                                        setFilter(
                                            (value ??
                                                "all") as SettingsAppFilter,
                                        )
                                    }
                                >
                                    <HStack
                                        gap={1}
                                        wrap="wrap"
                                        style={{
                                            fontVariantNumeric: "tabular-nums",
                                        }}
                                    >
                                        <ToggleButton
                                            value="all"
                                            size="sm"
                                            label="全部"
                                        />
                                        <ToggleButton
                                            value="builtin"
                                            size="sm"
                                            label="内置"
                                        />
                                        <ToggleButton
                                            value="installed"
                                            size="sm"
                                            label="已安装"
                                        />
                                        {failedCount > 0 && (
                                            <ToggleButton
                                                value="failed"
                                                size="sm"
                                                label={`异常 (${failedCount.toLocaleString("zh-CN")})`}
                                            />
                                        )}
                                    </HStack>
                                </ToggleButtonGroup>
                            </HStack>
                        )}
                        {visibleApps.length === 0 &&
                        (query || filter !== "all") ? (
                            <VStack
                                data-macos-group="true"
                                padding={4}
                                width="100%"
                            >
                                <EmptyState
                                    isCompact
                                    title="没有匹配的应用"
                                    actions={
                                        <Button
                                            label="重置筛选"
                                            size="sm"
                                            variant="secondary"
                                            onClick={() => {
                                                setQuery("");
                                                setFilter("all");
                                            }}
                                        />
                                    }
                                />
                            </VStack>
                        ) : (
                            groups.map((group) => (
                                <VStack key={group.label} gap={2} width="100%">
                                    <HStack
                                        data-macos-section-label="true"
                                        gap={2}
                                        vAlign="center"
                                    >
                                        <Heading
                                            level={3}
                                            accessibilityLevel={2}
                                        >
                                            {group.label}
                                        </Heading>
                                        {group.items.length > 0 && (
                                            <Badge
                                                variant="neutral"
                                                label={group.items.length.toLocaleString(
                                                    "zh-CN",
                                                )}
                                                style={{
                                                    flexShrink: 0,
                                                    fontVariantNumeric:
                                                        "tabular-nums",
                                                }}
                                            />
                                        )}
                                    </HStack>
                                    <VStack
                                        data-macos-group="true"
                                        paddingInline={4}
                                        paddingBlock={
                                            group.items.length > 0 ? 1 : 4
                                        }
                                        width="100%"
                                    >
                                        {group.items.length > 0 ? (
                                            <List
                                                aria-label={group.label}
                                                density="compact"
                                                hasDividers
                                                edge="flush"
                                            >
                                                {group.items.map((item) => (
                                                    <ListItem
                                                        key={item.id}
                                                        data-settings-app={
                                                            item.id
                                                        }
                                                        label={item.name}
                                                        description={`${formatReleaseVersion(item.version) || "未上报"} · ${appSourceLabel(item.source)}`}
                                                        startContent={
                                                            <SettingsAppIcon
                                                                app={item}
                                                                size={32}
                                                            />
                                                        }
                                                        endContent={
                                                            <HStack
                                                                gap={2}
                                                                vAlign="center"
                                                            >
                                                                {item.status ===
                                                                    "failed" && (
                                                                    <Badge
                                                                        variant="error"
                                                                        label="运行异常"
                                                                        style={{
                                                                            flexShrink: 0,
                                                                        }}
                                                                    />
                                                                )}
                                                                <Icon
                                                                    icon={
                                                                        ChevronRightIcon
                                                                    }
                                                                    size="sm"
                                                                    color="secondary"
                                                                />
                                                            </HStack>
                                                        }
                                                        onClick={() =>
                                                            openApp(item.id)
                                                        }
                                                    />
                                                ))}
                                            </List>
                                        ) : (
                                            <EmptyState
                                                isCompact
                                                title={
                                                    group.label === "内置"
                                                        ? "暂无内置应用"
                                                        : "暂无额外安装的应用"
                                                }
                                            />
                                        )}
                                    </VStack>
                                </VStack>
                            ))
                        )}
                    </VStack>
                </LayoutContent>
            }
        />
    );
}
