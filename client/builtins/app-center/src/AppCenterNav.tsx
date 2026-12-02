import {
    Badge,
    Icon,
    SideNav,
    SideNavHeading,
    SideNavItem,
    SideNavSection,
    Tab,
    TabList,
    Text,
    TextInput,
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
            hasClear
            startIcon="search"
            width="100%"
            value={query}
            onChange={onChange}
        />
    );
}

export function AppCenterNav({
    wide,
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
}: {
    wide: boolean;
    page: StorePage;
    administrator: boolean;
    username?: string;
    updates: number;
    pending: number;
    query: string;
    onSearch: (query: string) => void;
    onNavigate: (page: StorePage) => void;
    collapsed: boolean;
    onCollapse: (value: boolean) => void;
}) {
    const choices = tabs.filter(
        (item) => item.id !== "services" || administrator,
    );
    const count = (id: StorePage) => {
        const number =
            id === "installed" ? updates : id === "services" ? pending : 0;
        return number > 0 ? <Badge label={number} /> : undefined;
    };
    if (!wide)
        return (
            <TabList
                size="sm"
                aria-label="应用中心导航"
                value={page}
                onChange={(value) => onNavigate(value as StorePage)}
            >
                {choices.map((item) => (
                    <Tab
                        key={item.id}
                        value={item.id}
                        label={item.label}
                        aria-label={item.label}
                        icon={<Icon icon={item.icon} size="sm" />}
                        endContent={count(item.id)}
                    />
                ))}
            </TabList>
        );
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
                    <Text type="supporting" color="secondary" maxLines={1}>
                        {username} · {administrator ? "管理员" : "普通用户"}
                    </Text>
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
            <SideNavSection title="应用">
                {choices.filter((entry) => entry.id !== "services").map(item)}
            </SideNavSection>
            {administrator && (
                <SideNavSection title="管理">{item(tabs[2])}</SideNavSection>
            )}
        </SideNav>
    );
}
