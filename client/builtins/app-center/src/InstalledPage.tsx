import { useEffect, useState } from "react";
import {
    Button,
    EmptyState,
    Heading,
    HStack,
    List,
    ListItem,
    StatusDot,
    Text,
    VStack,
} from "@astryxdesign/core";
import {
    appSourceLabel,
    formatPackageSize,
    formatReleaseVersion,
} from "@skynet/contracts";
import { AppMoreMenu, StoreActionButton } from "./AppPage";
import {
    formatUpdateTransition,
    installedEmptyState,
    type StoreApp,
} from "./presentation";

const PAGE_SIZE = 24;

export function InstalledPage({
    items,
    updates,
    totalCount,
    query,
    busyId,
    onClear,
    onUpdate,
    onOpen,
    onDetails,
    onRemove,
}: {
    items: StoreApp[];
    updates: StoreApp[];
    totalCount: number;
    query: string;
    busyId?: string;
    onClear: () => void;
    onUpdate: (item: StoreApp) => void;
    onOpen: (item: StoreApp) => void;
    onDetails: (item: StoreApp) => void;
    onRemove: (item: StoreApp) => void;
}) {
    const [visibleLimit, setVisibleLimit] = useState(PAGE_SIZE);
    useEffect(() => {
        setVisibleLimit(PAGE_SIZE);
    }, [query]);
    const visibleItems = items.slice(0, visibleLimit);
    const remaining = items.length - visibleItems.length;
    const empty = installedEmptyState(totalCount, query);

    return (
        <VStack gap={5} width="100%">
            {updates.length > 0 && (
                <VStack gap={2}>
                    <Heading level={2}>可用更新</Heading>
                    <List aria-label="可用更新" density="compact" hasDividers>
                        {updates.map((item) => (
                            <ListItem
                                key={item.appId}
                                label={<Text maxLines={1}>{item.name}</Text>}
                                description={
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={1}
                                        hasTabularNumbers
                                    >
                                        {formatUpdateTransition(
                                            item.localApp?.version,
                                            item.client?.version,
                                            item.client
                                                ? formatPackageSize(
                                                      item.client.size,
                                                  )
                                                : undefined,
                                        )}
                                    </Text>
                                }
                                endContent={
                                    <StoreActionButton
                                        action="update"
                                        busy={busyId === item.appId}
                                        onAction={() => onUpdate(item)}
                                    />
                                }
                            />
                        ))}
                    </List>
                </VStack>
            )}
            {items.length ? (
                <VStack gap={3} width="100%">
                    <List
                        aria-label="已安装的应用"
                        density="compact"
                        hasDividers
                    >
                        {visibleItems.map((item) => {
                            const local = item.localApp!;
                            const status =
                                local.status === "failed"
                                    ? "运行异常，可关闭后重新打开"
                                    : item.foreign
                                      ? "由其他服务器分发"
                                      : local.source === "catalog" &&
                                          !item.listed
                                        ? "已下架"
                                        : item.listed && item.online === false
                                          ? "服务已暂停"
                                          : "";
                            return (
                                <ListItem
                                    key={item.appId}
                                    label={
                                        <Text maxLines={1}>{local.name}</Text>
                                    }
                                    startContent={
                                        local.status === "failed" && (
                                            <StatusDot
                                                label="运行异常"
                                                variant="error"
                                            />
                                        )
                                    }
                                    description={
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            maxLines={1}
                                            hasTabularNumbers
                                        >
                                            {[
                                                formatReleaseVersion(
                                                    local.version,
                                                ),
                                                appSourceLabel(local.source),
                                                formatPackageSize(local.size),
                                                status,
                                            ]
                                                .filter(Boolean)
                                                .join(" · ")}
                                        </Text>
                                    }
                                    endContent={
                                        <HStack
                                            gap={1}
                                            vAlign="center"
                                            style={{ flexShrink: 0 }}
                                        >
                                            <Button
                                                label="打开"
                                                size="sm"
                                                variant="secondary"
                                                onClick={() => onOpen(item)}
                                            />
                                            <AppMoreMenu
                                                label={local.name + " 更多操作"}
                                                onDetails={() =>
                                                    onDetails(item)
                                                }
                                                onRemove={
                                                    local.source !== "builtin"
                                                        ? () => onRemove(item)
                                                        : undefined
                                                }
                                                disabled={busyId === item.appId}
                                            />
                                        </HStack>
                                    }
                                />
                            );
                        })}
                    </List>
                    {remaining > 0 && (
                        <HStack hAlign="center" width="100%">
                            <Button
                                label={`显示更多（剩余 ${remaining.toLocaleString("zh-CN")} 项）`}
                                size="sm"
                                variant="secondary"
                                onClick={() =>
                                    setVisibleLimit((n) => n + PAGE_SIZE)
                                }
                            />
                        </HStack>
                    )}
                </VStack>
            ) : (
                <EmptyState
                    title={empty.title}
                    description={empty.description}
                    actions={
                        empty.actionLabel && (
                            <Button
                                label={empty.actionLabel}
                                size="sm"
                                variant="secondary"
                                onClick={onClear}
                            />
                        )
                    }
                />
            )}
        </VStack>
    );
}
