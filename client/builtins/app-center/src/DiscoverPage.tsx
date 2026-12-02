import type { ReactNode } from "react";
import { Banner, Button, EmptyState, VStack } from "@astryxdesign/core";
import { AppGallery, DiscoverSkeletonGrid } from "./AppCenterViews";
import type { StoreApp } from "./presentation";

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
    return (
        <VStack gap={4} width="100%">
            {updates > 0 && (
                <Banner
                    status="info"
                    title={updates + " 个应用可更新"}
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
                <AppGallery items={items} onSelect={onSelect} action={action} />
            ) : (
                <EmptyState
                    title={query ? "没有找到匹配的应用" : "暂无可探索的应用"}
                    description={
                        query
                            ? "试试更换名称、简介或版本关键词。"
                            : "获批的应用会出现在这里。"
                    }
                    actions={
                        query && (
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
