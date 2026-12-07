import { useEffect, useState, type ReactNode } from "react";
import { Banner, Button, EmptyState, HStack, VStack } from "@astryxdesign/core";
import { AppGallery, DiscoverSkeletonGrid } from "./AppCenterViews";
import type { StoreApp } from "./presentation";

const PAGE_SIZE = 24;

export function DiscoverPage({
    items,
    loading,
    query,
    updates,
    onUpdates,
    onClear,
    onSelect,
    action,
}: {
    items: StoreApp[];
    loading: boolean;
    query: string;
    updates: number;
    onUpdates: () => void;
    onClear: () => void;
    onSelect: (item: StoreApp) => void;
    action: (item: StoreApp) => ReactNode;
}) {
    const [visibleLimit, setVisibleLimit] = useState(PAGE_SIZE);
    useEffect(() => {
        setVisibleLimit(PAGE_SIZE);
    }, [query]);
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
                <DiscoverSkeletonGrid />
            ) : items.length ? (
                <VStack gap={4} width="100%">
                    <AppGallery
                        items={visibleItems}
                        onSelect={onSelect}
                        action={action}
                    />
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
                    title={
                        query.trim() ? "没有找到匹配的应用" : "暂无可探索的应用"
                    }
                    description={
                        query.trim()
                            ? "试试更换关键词。"
                            : "获批的应用会出现在这里。"
                    }
                    actions={
                        query.trim() && (
                            <Button
                                label="清除搜索"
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
