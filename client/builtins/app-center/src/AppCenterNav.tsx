import {
    Avatar,
    Badge,
    Drawer,
    DrawerHeader,
    HStack,
    Layout,
    LayoutContent,
    LayoutFooter,
    SideNav,
    SideNavItem,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    AdjustmentsHorizontalIcon,
    ArrowDownTrayIcon,
    Squares2X2Icon,
} from "@heroicons/react/24/outline";
import {
    AdjustmentsHorizontalIcon as AdjustmentsHorizontalSolidIcon,
    ArrowDownTrayIcon as ArrowDownTraySolidIcon,
    Squares2X2Icon as Squares2X2SolidIcon,
} from "@heroicons/react/24/solid";

export type StorePage = "explore" | "installed" | "services";

const tabs = [
    {
        id: "explore",
        label: "探索",
        icon: Squares2X2Icon,
        selectedIcon: Squares2X2SolidIcon,
    },
    {
        id: "installed",
        label: "已安装",
        icon: ArrowDownTrayIcon,
        selectedIcon: ArrowDownTraySolidIcon,
    },
    {
        id: "services",
        label: "服务管理",
        icon: AdjustmentsHorizontalIcon,
        selectedIcon: AdjustmentsHorizontalSolidIcon,
    },
] as const;

export function storePageLabel(page: StorePage) {
    return tabs.find((item) => item.id === page)!.label;
}

export function StoreSearch({
    query,
    onChange,
    page,
    width = "100%",
}: {
    query: string;
    onChange: (query: string) => void;
    page: StorePage;
    width?: string;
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
            width={width}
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
    onNavigate: (page: StorePage) => void;
}

function renderNavItems({
    page,
    administrator,
    updates,
    pending,
    onNavigate,
}: Pick<
    NavSharedProps,
    "page" | "administrator" | "updates" | "pending" | "onNavigate"
>) {
    const count = (id: StorePage) => {
        const number =
            id === "installed"
                ? updates
                : id === "services" && administrator
                  ? pending
                  : 0;
        return number > 0 ? (
            <Badge
                label={number > 99 ? "99+" : number.toLocaleString("zh-CN")}
                style={{ flexShrink: 0, fontVariantNumeric: "tabular-nums" }}
            />
        ) : undefined;
    };
    return tabs.map((entry) => (
        <SideNavItem
            key={entry.id}
            label={entry.label}
            aria-label={entry.label}
            icon={entry.icon}
            selectedIcon={entry.selectedIcon}
            isSelected={page === entry.id}
            endContent={count(entry.id)}
            onClick={() => onNavigate(entry.id)}
        />
    ));
}

function AccountFooter({
    username,
    collapsed = false,
}: {
    username: string;
    collapsed?: boolean;
}) {
    if (collapsed) {
        return <Avatar name={username} size={24} tooltip={username} />;
    }
    return (
        <HStack gap={2} vAlign="center" width="100%">
            <Avatar name={username} size={24} tooltip={false} />
            <Text size="sm" weight="medium" maxLines={1}>
                {username}
            </Text>
        </HStack>
    );
}

export function AppCenterSideNav({
    page,
    administrator,
    username,
    updates,
    pending,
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
            footer={
                username ? (
                    <AccountFooter username={username} collapsed={collapsed} />
                ) : undefined
            }
            footerIcons={
                collapsed && username ? (
                    <AccountFooter username={username} collapsed />
                ) : undefined
            }
            collapsible={{ hasButton: false }}
            resizable={{
                defaultWidth: 216,
                minWidth: 184,
                maxWidth: 280,
                autoSaveId: "skynet.app-center.sidebar",
                isCollapsed: collapsed,
                onCollapseChange: onCollapse,
            }}
        >
            {renderNavItems({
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
            width={268}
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
                        <VStack
                            as="nav"
                            aria-label="应用中心导航"
                            gap={1}
                            width="100%"
                        >
                            {renderNavItems({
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
                    </LayoutContent>
                }
                footer={
                    username ? (
                        <LayoutFooter hasDivider>
                            <AccountFooter username={username} />
                        </LayoutFooter>
                    ) : undefined
                }
            />
        </Drawer>
    );
}
