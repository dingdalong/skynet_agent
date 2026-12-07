import {
    Badge,
    Drawer,
    DrawerHeader,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    LayoutFooter,
    SideNav,
    SideNavHeading,
    SideNavItem,
    SideNavSection,
    StackItem,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowDownTrayIcon,
    ShieldCheckIcon,
    Squares2X2Icon,
} from "@heroicons/react/24/outline";

export type StorePage = "explore" | "installed" | "services";

const tabs = [
    { id: "explore", label: "探索", icon: Squares2X2Icon },
    { id: "installed", label: "已安装", icon: ArrowDownTrayIcon },
    { id: "services", label: "服务管理", icon: ShieldCheckIcon },
] as const;

export function storePageLabel(page: StorePage) {
    return tabs.find((item) => item.id === page)!.label;
}

export function StoreSearch({
    query,
    onChange,
    page,
}: {
    query: string;
    onChange: (query: string) => void;
    page: StorePage;
}) {
    const label = page === "services" ? "搜索服务" : "搜索应用";
    return (
        <TextInput
            type="search"
            label={label}
            placeholder={label}
            isLabelHidden
            size="sm"
            hasClear
            enterKeyHint="search"
            startIcon="search"
            width="100%"
            value={query}
            onChange={onChange}
        />
    );
}

interface NavSharedProps {
    page: StorePage;
    administrator: boolean;
    username?: string;
    updates: number;
    pending: number;
    query: string;
    onSearch: (query: string) => void;
    onNavigate: (page: StorePage) => void;
}

function renderNavSections({
    page,
    administrator,
    updates,
    pending,
    onNavigate,
}: Pick<
    NavSharedProps,
    "page" | "administrator" | "updates" | "pending" | "onNavigate"
>) {
    const choices = tabs.filter(
        (item) => item.id !== "services" || administrator,
    );
    const count = (id: StorePage) => {
        const number =
            id === "installed" ? updates : id === "services" ? pending : 0;
        return number > 0 ? (
            <Badge
                label={number > 99 ? "99+" : number.toLocaleString("zh-CN")}
                style={{ flexShrink: 0, fontVariantNumeric: "tabular-nums" }}
            />
        ) : undefined;
    };
    const item = (entry: (typeof tabs)[number]) => (
        <SideNavItem
            key={entry.id}
            label={entry.label}
            aria-label={entry.label}
            icon={entry.icon}
            isSelected={page === entry.id}
            endContent={count(entry.id)}
            onClick={() => onNavigate(entry.id)}
        />
    );
    return (
        <>
            <SideNavSection title="应用">
                {choices.filter((entry) => entry.id !== "services").map(item)}
            </SideNavSection>
            {administrator && (
                <SideNavSection title="管理">{item(tabs[2])}</SideNavSection>
            )}
        </>
    );
}

export function AppCenterSideNav({
    page,
    administrator,
    username,
    updates,
    pending,
    query,
    onSearch,
    onNavigate,
    collapsed,
    onCollapse,
}: NavSharedProps & {
    collapsed: boolean;
    onCollapse: (value: boolean) => void;
}) {
    return (
        <SideNav
            aria-label="应用中心导航"
            header={
                <SideNavHeading
                    heading="应用中心"
                    icon={<Icon icon={Squares2X2Icon} />}
                />
            }
            topContent={
                !collapsed && (
                    <StoreSearch
                        query={query}
                        onChange={onSearch}
                        page={page}
                    />
                )
            }
            footer={
                !collapsed &&
                username && (
                    <HStack gap={2} vAlign="center" width="100%">
                        <StackItem size="fill" style={{ minWidth: 0 }}>
                            <Text
                                type="supporting"
                                color="secondary"
                                maxLines={1}
                            >
                                {username}
                            </Text>
                        </StackItem>
                        <Badge
                            variant={administrator ? "info" : "neutral"}
                            label={administrator ? "管理员" : "普通用户"}
                            style={{ flexShrink: 0 }}
                        />
                    </HStack>
                )
            }
            collapsible={{
                hasButton: true,
                buttonLabel: collapsed
                    ? "展开应用中心导航"
                    : "收起应用中心导航",
            }}
            resizable={{
                defaultWidth: 220,
                minWidth: 190,
                maxWidth: 300,
                autoSaveId: "skynet.app-center.sidebar",
                isCollapsed: collapsed,
                onCollapseChange: onCollapse,
            }}
        >
            {renderNavSections({
                page,
                administrator,
                updates,
                pending,
                onNavigate,
            })}
        </SideNav>
    );
}

export function AppCenterDrawer({
    isOpen,
    onOpenChange,
    page,
    administrator,
    username,
    updates,
    pending,
    query,
    onSearch,
    onNavigate,
}: NavSharedProps & {
    isOpen: boolean;
    onOpenChange: (open: boolean) => void;
}) {
    return (
        <Drawer
            isOpen={isOpen}
            onOpenChange={onOpenChange}
            side="start"
            width={280}
            label="应用中心导航"
        >
            <Layout
                header={
                    <DrawerHeader
                        title="应用中心"
                        hasDivider
                        onOpenChange={onOpenChange}
                    />
                }
                content={
                    <LayoutContent style={{ overscrollBehavior: "contain" }}>
                        <VStack gap={3}>
                            <StoreSearch
                                query={query}
                                onChange={onSearch}
                                page={page}
                            />
                            <VStack
                                as="nav"
                                aria-label="应用中心导航"
                                gap={2}
                                width="100%"
                            >
                                {renderNavSections({
                                    page,
                                    administrator,
                                    updates,
                                    pending,
                                    onNavigate: (next) => {
                                        onNavigate(next);
                                        onOpenChange(false);
                                    },
                                })}
                            </VStack>
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    username ? (
                        <LayoutFooter hasDivider>
                            <HStack gap={2} vAlign="center" width="100%">
                                <StackItem size="fill" style={{ minWidth: 0 }}>
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={1}
                                    >
                                        {username}
                                    </Text>
                                </StackItem>
                                <Badge
                                    variant={administrator ? "info" : "neutral"}
                                    label={
                                        administrator ? "管理员" : "普通用户"
                                    }
                                    style={{ flexShrink: 0 }}
                                />
                            </HStack>
                        </LayoutFooter>
                    ) : undefined
                }
            />
        </Drawer>
    );
}
