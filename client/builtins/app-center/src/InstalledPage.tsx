import {
    Badge,
    Button,
    EmptyState,
    HStack,
    List,
    ListItem,
    Text,
    VStack,
} from "@astryxdesign/core";
import {
    appSourceLabel,
    formatPackageSize,
    formatReleaseVersion,
} from "@skynet/contracts";
import { AppCenterGroup } from "./AppCenterGroup";
import { StoreAppIcon } from "./AppCenterViews";
import { AppMoreMenu, StoreActionButton } from "./AppPage";
import {
    formatUpdateTransition,
    installedEmptyState,
    LIST_PAGE_SIZE,
    type StoreApp,
} from "./presentation";

export function InstalledPage({
    items,
    updates,
    totalCount,
    query,
    busyId,
    visibleLimit = LIST_PAGE_SIZE,
    onShowMore,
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
    visibleLimit?: number;
    onShowMore?: () => void;
    onClear: () => void;
    onUpdate: (item: StoreApp) => void;
    onOpen: (item: StoreApp) => void;
    onDetails: (item: StoreApp) => void;
    onRemove: (item: StoreApp) => void;
}) {
    const visibleItems = items.slice(0, visibleLimit);
    const remaining = items.length - visibleItems.length;
    const empty = installedEmptyState(totalCount, query);

    return (
        <VStack gap={4} width="100%">
            {updates.length > 0 && (
                <AppCenterGroup
                    section="updates"
                    title="可用更新"
                    count={updates.length}
                    paddingBlock={1}
                    gap={0}
                >
                    <List
                        aria-label="可用更新"
                        density="compact"
                        edge="flush"
                        hasDividers
                    >
                        {updates.map((item) => (
                            <ListItem
                                key={item.appId}
                                startContent={
                                    <StoreAppIcon item={item} size={32} />
                                }
                                label={
                                    <Text maxLines={1} weight="medium">
                                        {item.name}
                                    </Text>
                                }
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
                </AppCenterGroup>
            )}
            {items.length ? (
                <VStack gap={3} width="100%">
                    <AppCenterGroup
                        section="installed"
                        title="已安装的应用"
                        count={items.length}
                        paddingBlock={1}
                        gap={0}
                    >
                        <List
                            aria-label="已安装的应用"
                            density="compact"
                            edge="flush"
                            hasDividers
                        >
                            {visibleItems.map((item) => {
                                const local = item.localApp!;
                                const statusBadge =
                                    local.status === "failed"
                                        ? {
                                              label: "运行异常",
                                              variant: "error" as const,
                                          }
                                        : item.foreign
                                          ? {
                                                label: "其他来源",
                                                variant: "neutral" as const,
                                            }
                                          : local.source === "catalog" &&
                                              !item.listed
                                            ? {
                                                  label: "已下架",
                                                  variant: "neutral" as const,
                                              }
                                            : item.listed &&
                                                item.online === false
                                              ? {
                                                    label: "服务已暂停",
                                                    variant: "warning" as const,
                                                }
                                              : null;
                                const statusHint =
                                    local.status === "failed"
                                        ? "可关闭后重新打开"
                                        : item.foreign
                                          ? "由其他服务器分发"
                                          : "";
                                return (
                                    <ListItem
                                        key={item.appId}
                                        data-installed-app={item.appId}
                                        startContent={
                                            <StoreAppIcon
                                                item={item}
                                                size={32}
                                            />
                                        }
                                        label={
                                            <HStack
                                                gap={2}
                                                vAlign="center"
                                                wrap="wrap"
                                            >
                                                <Text
                                                    maxLines={1}
                                                    weight="medium"
                                                >
                                                    {local.name}
                                                </Text>
                                                {statusBadge && (
                                                    <Badge
                                                        variant={
                                                            statusBadge.variant
                                                        }
                                                        label={
                                                            statusBadge.label
                                                        }
                                                        style={{
                                                            flexShrink: 0,
                                                        }}
                                                    />
                                                )}
                                            </HStack>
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
                                                    appSourceLabel(
                                                        local.source,
                                                    ),
                                                    formatPackageSize(
                                                        local.size,
                                                    ),
                                                    statusHint,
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
                                                    label={
                                                        local.name + " 更多操作"
                                                    }
                                                    onDetails={() =>
                                                        onDetails(item)
                                                    }
                                                    onRemove={
                                                        local.source !==
                                                        "builtin"
                                                            ? () =>
                                                                  onRemove(item)
                                                            : undefined
                                                    }
                                                    disabled={
                                                        busyId === item.appId
                                                    }
                                                />
                                            </HStack>
                                        }
                                    />
                                );
                            })}
                        </List>
                    </AppCenterGroup>
                    {remaining > 0 && onShowMore && (
                        <HStack hAlign="center" width="100%">
                            <Button
                                label={`显示更多（剩余 ${remaining.toLocaleString("zh-CN")} 项）`}
                                size="sm"
                                variant="secondary"
                                onClick={onShowMore}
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
