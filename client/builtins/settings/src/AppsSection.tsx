import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import {
    Button,
    EmptyState,
    Heading,
    HStack,
    Icon,
    List,
    ListItem,
    StatusDot,
    TextInput,
    ToggleButton,
    ToggleButtonGroup,
    VStack,
} from "@astryxdesign/core";
import {
    ChevronRightIcon,
    Cog6ToothIcon,
    CubeIcon,
    SparklesIcon,
    Squares2X2Icon,
} from "@heroicons/react/24/outline";
import {
    appSourceLabel,
    formatReleaseVersion,
    type AppSummary,
} from "@skynet/contracts";
import { AppDetail } from "./AppDetail";
import {
    filterSettingsApps,
    groupApps,
    type SettingsAppFilter,
} from "./presentation";

const icons = new Map([
    ["agent", SparklesIcon],
    ["settings", Cog6ToothIcon],
    ["app-center", Squares2X2Icon],
]);

export function AppsSection({ apps }: { apps: AppSummary[] }) {
    const [selected, setSelected] = useState<string>();
    const [query, setQuery] = useState("");
    const [filter, setFilter] = useState<SettingsAppFilter>("all");
    const containerRef = useRef<HTMLDivElement>(null);
    const savedScrollRef = useRef(0);
    const pendingReturnIdRef = useRef<string | null>(null);
    const entry = apps.find((app) => app.id === selected);
    useEffect(() => {
        if (selected && !entry) setSelected(undefined);
    }, [selected, entry]);

    function scrollHost(): HTMLElement | null {
        let node: HTMLElement | null = containerRef.current;
        while (node) {
            const overflowY = getComputedStyle(node).overflowY;
            if (overflowY === "auto" || overflowY === "scroll") return node;
            node = node.parentElement;
        }
        return null;
    }

    function openApp(id: string) {
        savedScrollRef.current = scrollHost()?.scrollTop ?? 0;
        pendingReturnIdRef.current = id;
        setSelected(id);
    }

    useLayoutEffect(() => {
        if (entry || !pendingReturnIdRef.current) return;
        const returnId = pendingReturnIdRef.current;
        pendingReturnIdRef.current = null;
        const scroller = scrollHost();
        if (scroller) scroller.scrollTop = savedScrollRef.current;
        const scope = containerRef.current ?? document;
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

    if (entry)
        return (
            <AppDetail entry={entry} onBack={() => setSelected(undefined)} />
        );

    const { builtin, installed } = groupApps(visibleApps);
    const groups = [
        ...(filter !== "installed" ? [{ label: "内置", items: builtin }] : []),
        ...(filter !== "builtin"
            ? [{ label: "已安装", items: installed }]
            : []),
    ];

    return (
        <VStack ref={containerRef} gap={4} width="100%">
            {showControls && (
                <HStack gap={2} wrap="wrap" vAlign="center" hAlign="between">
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
                            setFilter((value ?? "all") as SettingsAppFilter)
                        }
                    >
                        <HStack
                            gap={1}
                            wrap="wrap"
                            style={{ fontVariantNumeric: "tabular-nums" }}
                        >
                            <ToggleButton value="all" size="sm" label="全部" />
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
            {visibleApps.length === 0 && (query || filter !== "all") ? (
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
            ) : (
                groups.map((group) => (
                    <VStack key={group.label} gap={2}>
                        <Heading data-macos-section-label="true" level={2}>
                            {group.label}
                        </Heading>
                        <VStack
                            data-macos-group="true"
                            paddingInline={4}
                            paddingBlock={group.items.length > 0 ? 1 : 4}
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
                                            data-settings-app={item.id}
                                            label={item.name}
                                            description={`${formatReleaseVersion(item.version) || "未上报"} · ${appSourceLabel(item.source)}`}
                                            startContent={
                                                <Icon
                                                    icon={
                                                        icons.get(item.id) ??
                                                        CubeIcon
                                                    }
                                                />
                                            }
                                            endContent={
                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                >
                                                    {item.status ===
                                                        "failed" && (
                                                        <StatusDot
                                                            label="运行异常"
                                                            variant="error"
                                                        />
                                                    )}
                                                    <Icon
                                                        icon={ChevronRightIcon}
                                                        size="sm"
                                                        color="secondary"
                                                    />
                                                </HStack>
                                            }
                                            onClick={() => openApp(item.id)}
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
    );
}
