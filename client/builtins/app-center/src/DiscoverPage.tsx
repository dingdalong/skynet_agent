import {
    Banner,
    Button,
    Carousel,
    DropdownMenu,
    EmptyState,
    Grid,
    Heading,
    HStack,
    Icon,
    OverflowList,
    ToggleButton,
    ToggleButtonGroup,
    VStack,
} from "@astryxdesign/core";
import { storeCategoryLabel, type StoreCategory } from "@skynet/contracts";
import {
    DiscoverAppList,
    DiscoverSkeletonList,
    FeaturedAppCard,
} from "./AppCenterViews";
import {
    discoverEmptyState,
    LIST_PAGE_SIZE,
    type StoreAction,
    type StoreApp,
    type StoreCategoryFilter,
} from "./presentation";

export function DiscoverPage({
    items,
    featured = [],
    categories = [],
    category = "all",
    onCategoryChange,
    wide = true,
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
    featured?: StoreApp[];
    categories?: StoreCategory[];
    category?: StoreCategoryFilter;
    onCategoryChange?: (next: StoreCategoryFilter) => void;
    wide?: boolean;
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
    const showCategories =
        !loading &&
        Boolean(onCategoryChange) &&
        (categories.length >= 2 || category !== "all");
    const showFeatured =
        !loading && !query.trim() && category === "all" && featured.length > 0;

    const categoryTabs: Array<{ id: StoreCategoryFilter; label: string }> = [
        { id: "all", label: "全部" },
        ...categories.map((cat) => ({
            id: cat as StoreCategoryFilter,
            label: storeCategoryLabel(cat),
        })),
    ];

    const listTitle =
        category !== "all"
            ? storeCategoryLabel(category)
            : query.trim()
              ? "搜索结果"
              : "全部应用";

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
            {showCategories && onCategoryChange && (
                <HStack width="100%" data-discover-categories="true">
                    <ToggleButtonGroup
                        label="按分类筛选应用"
                        value={category}
                        style={{ width: "100%", minWidth: 0 }}
                        onChange={(value) =>
                            onCategoryChange(
                                (value ?? "all") as StoreCategoryFilter,
                            )
                        }
                    >
                        <OverflowList
                            gap={1.5}
                            behavior="observeParent"
                            overflowRenderer={(overflowItems) => {
                                const activeOverflow = overflowItems.find(
                                    ({ index }) =>
                                        categoryTabs[index].id === category,
                                );
                                return (
                                    <DropdownMenu
                                        button={{
                                            label: activeOverflow
                                                ? `分类：${categoryTabs[activeOverflow.index].label}`
                                                : "更多分类",
                                            variant: activeOverflow
                                                ? "secondary"
                                                : "ghost",
                                            size: "sm",
                                        }}
                                        items={overflowItems.map(
                                            ({ index }) => ({
                                                id: categoryTabs[index].id,
                                                label: categoryTabs[index]
                                                    .label,
                                                endContent:
                                                    categoryTabs[index].id ===
                                                    category ? (
                                                        <Icon
                                                            icon="check"
                                                            size="sm"
                                                            color="accent"
                                                        />
                                                    ) : undefined,
                                                onClick: () =>
                                                    onCategoryChange(
                                                        categoryTabs[index].id,
                                                    ),
                                            }),
                                        )}
                                    />
                                );
                            }}
                        >
                            {categoryTabs.map((tab) => (
                                <ToggleButton
                                    key={tab.id}
                                    value={tab.id}
                                    label={tab.label}
                                    size="sm"
                                />
                            ))}
                        </OverflowList>
                    </ToggleButtonGroup>
                </HStack>
            )}
            {loading ? (
                <DiscoverSkeletonList wide={wide} />
            ) : (
                <>
                    {showFeatured && (
                        <VStack
                            as="section"
                            gap={2}
                            width="100%"
                            data-discover-featured="true"
                        >
                            <Heading
                                level={2}
                                data-macos-section-label="true"
                                style={{ paddingInline: "var(--spacing-1)" }}
                            >
                                精选推荐
                            </Heading>
                            {wide || featured.length === 1 ? (
                                <Grid
                                    columns={
                                        wide && featured.length >= 2 ? 2 : 1
                                    }
                                    gap={4}
                                    width="100%"
                                >
                                    {featured.map((item) => (
                                        <FeaturedAppCard
                                            key={item.key}
                                            item={item}
                                            action={actionFor(item)}
                                            busy={busyId === item.appId}
                                            onSelect={onSelect}
                                            onAction={onAction}
                                        />
                                    ))}
                                </Grid>
                            ) : (
                                <Carousel
                                    gap={3}
                                    padding={0}
                                    hasSnap
                                    hasButtons={false}
                                    hasEdgeFade={false}
                                    aria-label="精选推荐应用"
                                >
                                    {featured.map((item) => (
                                        <VStack
                                            key={item.key}
                                            width="min(20rem, 84vw)"
                                            style={{ flexShrink: 0 }}
                                        >
                                            <FeaturedAppCard
                                                item={item}
                                                action={actionFor(item)}
                                                busy={busyId === item.appId}
                                                onSelect={onSelect}
                                                onAction={onAction}
                                            />
                                        </VStack>
                                    ))}
                                </Carousel>
                            )}
                        </VStack>
                    )}
                    {items.length ? (
                        <VStack gap={3} width="100%">
                            {(showFeatured ||
                                category !== "all" ||
                                Boolean(query.trim())) && (
                                <Heading
                                    level={2}
                                    data-macos-section-label="true"
                                    style={{
                                        paddingInline: "var(--spacing-1)",
                                    }}
                                >
                                    {listTitle}
                                </Heading>
                            )}
                            <DiscoverAppList
                                items={visibleItems}
                                wide={wide}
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
                            const empty = discoverEmptyState(query, category);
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
                </>
            )}
        </VStack>
    );
}
