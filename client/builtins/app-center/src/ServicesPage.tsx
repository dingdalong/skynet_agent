import { useEffect, useState } from "react";
import {
    Banner,
    Button,
    DropdownMenu,
    EmptyState,
    HStack,
    Icon,
    OverflowList,
    ToggleButton,
    ToggleButtonGroup,
    VStack,
} from "@astryxdesign/core";
import { ServiceCard, ServiceSkeletonList } from "./AppCenterViews";
import {
    filterServices,
    servicesEmptyState,
    summarizeServices,
    type Service,
    type ServiceDetailScope,
    type ServiceFilter,
} from "./presentation";

const PAGE_SIZE = 24;

const filters: { id: ServiceFilter; label: string }[] = [
    { id: "all", label: "全部" },
    { id: "pending", label: "待审" },
    { id: "running", label: "运行中" },
    { id: "stopped", label: "已停止" },
    { id: "attention", label: "需关注" },
];

export function ServicesPage({
    services,
    administrator,
    query,
    loading,
    filter,
    onFilter,
    busyId,
    onCreateApp,
    onInspect,
    onToggle,
    onReview,
    onReviewCreate,
    onReviewTestQuota,
    onRemove,
    onClear,
}: {
    services: Service[];
    administrator: boolean;
    query: string;
    loading: boolean;
    filter: ServiceFilter;
    onFilter: (value: ServiceFilter) => void;
    busyId?: string;
    onCreateApp: () => void;
    onInspect: (service: Service, scope?: ServiceDetailScope) => void;
    onToggle: (service: Service, enable: boolean) => void;
    onReview: (service: Service, accept: boolean) => void;
    onReviewCreate: (service: Service, accept: boolean) => void;
    onReviewTestQuota: (service: Service, accept: boolean) => void;
    onRemove: (service: Service) => void;
    onClear: () => void;
}) {
    const [visibleLimit, setVisibleLimit] = useState(PAGE_SIZE);
    useEffect(() => {
        setVisibleLimit(PAGE_SIZE);
    }, [query, filter]);
    const summary = summarizeServices(services);
    const visible = filterServices(services, query, filter);
    const paged = visible.slice(0, visibleLimit);
    const remaining = visible.length - paged.length;
    const showToolbar = loading || services.length > 0 || Boolean(query.trim());

    return (
        <VStack gap={4} width="100%">
            {administrator && summary.pending > 0 && filter !== "pending" && (
                <Banner
                    status="warning"
                    title={`${summary.pending.toLocaleString("zh-CN")} 项待审申请`}
                    description="包含新建应用立项、测试资源额度或正式发布审批，请审核后批准。"
                    endContent={
                        <Button
                            label="查看待审"
                            size="sm"
                            variant="secondary"
                            onClick={() => onFilter("pending")}
                        />
                    }
                />
            )}
            {showToolbar && (
                <HStack
                    hAlign="between"
                    vAlign="center"
                    gap={2}
                    wrap="wrap"
                    width="100%"
                >
                    <ToggleButtonGroup
                        label="按状态筛选服务"
                        value={filter}
                        onChange={(value) =>
                            onFilter((value ?? "all") as ServiceFilter)
                        }
                    >
                        <OverflowList
                            gap={1.5}
                            behavior="observeParent"
                            overflowRenderer={(items) => {
                                const activeOverflow = items.find(
                                    ({ index }) => filters[index].id === filter,
                                );
                                return (
                                    <DropdownMenu
                                        button={{
                                            label: activeOverflow
                                                ? `筛选：${filters[activeOverflow.index].label}`
                                                : "更多筛选",
                                            variant: activeOverflow
                                                ? "secondary"
                                                : "ghost",
                                            size: "sm",
                                        }}
                                        items={items.map(({ index }) => ({
                                            id: filters[index].id,
                                            label: filters[index].label,
                                            endContent:
                                                filters[index].id === filter ? (
                                                    <Icon
                                                        icon="check"
                                                        size="sm"
                                                        color="accent"
                                                    />
                                                ) : undefined,
                                            onClick: () =>
                                                onFilter(filters[index].id),
                                        }))}
                                    />
                                );
                            }}
                        >
                            {filters.map((item) => (
                                <ToggleButton
                                    key={item.id}
                                    value={item.id}
                                    label={item.label}
                                    size="sm"
                                />
                            ))}
                        </OverflowList>
                    </ToggleButtonGroup>
                    <Button
                        label="新建应用"
                        size="sm"
                        variant="primary"
                        isDisabled={!!busyId}
                        onClick={onCreateApp}
                    />
                </HStack>
            )}
            {loading ? (
                <ServiceSkeletonList />
            ) : visible.length ? (
                <VStack gap={3} width="100%">
                    {paged.map((service) => (
                        <ServiceCard
                            key={service.app_id}
                            service={service}
                            administrator={administrator}
                            busy={!!busyId}
                            rowBusy={busyId === service.app_id}
                            onInspect={(scope) => onInspect(service, scope)}
                            onChange={(enable) => onToggle(service, enable)}
                            onReview={(accept) => onReview(service, accept)}
                            onReviewCreate={(accept) =>
                                onReviewCreate(service, accept)
                            }
                            onReviewTestQuota={(accept) =>
                                onReviewTestQuota(service, accept)
                            }
                            onRemove={() => onRemove(service)}
                        />
                    ))}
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
                (() => {
                    const empty = servicesEmptyState(services.length);
                    return (
                        <EmptyState
                            title={empty.title}
                            description={empty.description}
                            actions={
                                services.length === 0 ? (
                                    <Button
                                        label="新建应用"
                                        size="sm"
                                        variant="primary"
                                        isDisabled={!!busyId}
                                        onClick={onCreateApp}
                                    />
                                ) : empty.actionLabel ? (
                                    <Button
                                        label={empty.actionLabel}
                                        size="sm"
                                        variant="secondary"
                                        onClick={onClear}
                                    />
                                ) : undefined
                            }
                        />
                    );
                })()
            )}
        </VStack>
    );
}
