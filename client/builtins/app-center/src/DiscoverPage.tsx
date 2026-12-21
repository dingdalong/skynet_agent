import { Banner, Button, EmptyState, HStack, VStack } from "@astryxdesign/core";
import { DiscoverAppList, DiscoverSkeletonList } from "./AppCenterViews";
import {
    discoverEmptyState,
    LIST_PAGE_SIZE,
    type StoreAction,
    type StoreApp,
} from "./presentation";

export function DiscoverPage({
    items,
    loading,
    query,
    updates,
    busyId,
    visibleLimit = LIST_PAGE_SIZE,
    onShowMore,
    actionFor,
    onUpdates,
    onClear,
    onSelect,
    onAction,
}: {
    items: StoreApp[];
    loading: boolean;
    query: string;
    updates: number;
    busyId?: string;
    visibleLimit?: number;
    onShowMore?: () => void;
    actionFor: (item: StoreApp) => StoreAction;
    onUpdates: () => void;
    onClear: () => void;
    onSelect: (item: StoreApp) => void;
    onAction: (item: StoreApp) => void;
}) {
    const visibleItems = items.slice(0, visibleLimit);
    const remaining = items.length - visibleItems.length;

    return (
        <VStack gap={4} width="100%">
            {updates > 0 && (
                <Banner
                    status="info"
                    title={`${updates.toLocaleString("zh-CN")} 个应用可更新`}
                    endContent={
                        <Button
                            size="sm"
                            label="查看更新"
                            variant="secondary"
                            onClick={onUpdates}
                        />
                    }
                />
            )}
            {loading ? (
                <DiscoverSkeletonList />
            ) : items.length ? (
                <VStack gap={4} width="100%">
                    <DiscoverAppList
                        items={visibleItems}
                        busyId={busyId}
                        actionFor={actionFor}
                        onSelect={onSelect}
                        onAction={onAction}
                    />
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
                (() => {
                    const empty = discoverEmptyState(query);
                    return (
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
                    );
                })()
            )}
        </VStack>
    );
}
