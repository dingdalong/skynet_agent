import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    AlertDialog,
    AppShell,
    Badge,
    Banner,
    Button,
    Dialog,
    DialogHeader,
    Heading,
    HStack,
    Icon,
    LayerProvider,
    Layout,
    LayoutContent,
    LayoutFooter,
    LayoutHeader,
    TextInput,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { ChevronLeftIcon } from "@heroicons/react/24/outline";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import { app, refreshSnapshot, request } from "@skynet/app-sdk";
import {
    AppBoundary,
    useAppSnapshot,
    usePaneToolbar,
} from "@skynet/app-sdk/react";
import {
    permissionLabel,
    type Json,
    type PaneToolbarItem,
} from "@skynet/contracts";
import {
    AppCenterDrawer,
    AppCenterSideNav,
    StoreSearch,
    storePageLabel,
    type StorePage,
} from "./AppCenterNav";
import { AppPage } from "./AppPage";
import { DiscoverPage } from "./DiscoverPage";
import { InstalledPage } from "./InstalledPage";
import { ServiceDetailPage, type ActionOutcome } from "./ServiceDetailPage";
import { ServicesPage } from "./ServicesPage";
import {
    addedGrants,
    availableCategories,
    buildStoreApps,
    defaultServiceScope,
    featuredStoreApps,
    filterStoreApps,
    installedStoreApps,
    LIST_PAGE_SIZE,
    nextListVisibleLimit,
    serviceDisplayName,
    serviceHeaderStatusMeta,
    serviceScopeLabel,
    storeAction,
    type Directory,
    type Service,
    type ServiceDetailScope,
    type ServiceFilter,
    type SettingInput,
    type StoreApp,
    type StoreCategoryFilter,
} from "./presentation";
import "../../../packages/tokens/theme.css";
import "./styles.css";

type Confirmation = {
    id: string;
    title: string;
    detail: string;
    label: string;
    destructive?: boolean;
    run: () => Promise<unknown>;
};

function focusAfterModalClose(focusTarget: () => void): (() => void) | void {
    const modalDialog =
        document.querySelector<HTMLDialogElement>("dialog[open]");
    if (modalDialog) {
        modalDialog.addEventListener("close", focusTarget, { once: true });
        return () => {
            modalDialog.removeEventListener("close", focusTarget);
        };
    }
    focusTarget();
}

function AppCenter() {
    const snapshot = useAppSnapshot<{ revision: number }>();
    const iosPlatform = snapshot?.capabilities?.platform === "ios";
    const user = snapshot?.user;
    const wide = useMediaQuery("(min-width: 720px)");
    const toast = useToast();
    const [page, setPage] = useState<StorePage>("explore");
    const [selected, setSelected] = useState<string>();
    const [serviceId, setServiceId] = useState<string>();
    const [serviceScope, setServiceScope] =
        useState<ServiceDetailScope>("production");
    const [collapsed, setCollapsed] = useState(false);
    const [drawerOpen, setDrawerOpen] = useState(false);
    const [filter, setFilter] = useState<ServiceFilter>("all");
    const [category, setCategory] = useState<StoreCategoryFilter>("all");
    const [queries, setQueries] = useState<Record<StorePage, string>>({
        explore: "",
        installed: "",
        services: "",
    });
    const [visibleLimits, setVisibleLimits] = useState<
        Record<StorePage, number>
    >({
        explore: LIST_PAGE_SIZE,
        installed: LIST_PAGE_SIZE,
        services: LIST_PAGE_SIZE,
    });
    const [serviceDirty, setServiceDirty] = useState(false);
    const [pendingLeave, setPendingLeave] = useState<{
        run: () => void;
    } | null>(null);
    const [directory, setDirectory] = useState<Directory>();
    const [loadError, setLoadError] = useState("");
    const [refreshing, setRefreshing] = useState(false);
    const [reload, setReload] = useState(0);
    const [confirmation, setConfirmation] = useState<Confirmation>();
    const [creatingApp, setCreatingApp] = useState(false);
    const [createAppId, setCreateAppId] = useState("");
    const [createAppName, setCreateAppName] = useState("");
    const [createAppDesc, setCreateAppDesc] = useState("");
    const [createError, setCreateError] = useState("");
    const [busyId, setBusyId] = useState<string>();
    const operation = useRef(false);
    const loadingList = useRef(false);
    const contentRef = useRef<HTMLDivElement>(null);
    const detailBackButtonRef = useRef<HTMLButtonElement>(null);
    const savedScrollRef = useRef(0);
    const lastOpenedAppIdRef = useRef<string | null>(null);
    const pendingReturnFocusRef = useRef<string | null>(null);
    const savedServiceScrollRef = useRef(0);
    const lastOpenedServiceIdRef = useRef<string | null>(null);
    const pendingReturnServiceRef = useRef<string | null>(null);
    const query = queries[page];
    const setQuery = (value: string) => {
        setQueries((prev) => ({ ...prev, [page]: value }));
        setVisibleLimits((prev) => ({ ...prev, [page]: LIST_PAGE_SIZE }));
    };
    const updateFilter = (next: ServiceFilter) => {
        setFilter(next);
        setVisibleLimits((prev) => ({ ...prev, services: LIST_PAGE_SIZE }));
    };
    const updateCategory = (next: StoreCategoryFilter) => {
        setCategory(next);
        setVisibleLimits((prev) => ({ ...prev, explore: LIST_PAGE_SIZE }));
    };
    const showMoreOn = (target: StorePage) => {
        setVisibleLimits((prev) => ({
            ...prev,
            [target]: nextListVisibleLimit(prev[target]),
        }));
    };
    const administrator = directory?.administrator === true;
    const canInstall = snapshot?.capabilities?.installApplications === true;
    const distributor = snapshot?.apps.find(
        (item) => item.source === "catalog",
    )?.distributor;
    const sameDistributor = !distributor || distributor === user?.url;
    const catalog = buildStoreApps(directory, snapshot?.apps, user?.url);
    const categories = availableCategories(catalog);
    const featured = featuredStoreApps(catalog);
    const installed = installedStoreApps(
        catalog,
        snapshot?.apps ?? [],
        user?.url,
    );
    const services = directory?.services ?? [];
    const updates = installed.filter(
        (item) => storeAction(item, canInstall, sameDistributor) === "update",
    );
    const visibleApp = (page === "installed" ? installed : catalog).find(
        (item) => item.appId === selected,
    );
    const detailService =
        services.find((item) => item.app_id === serviceId) ?? null;
    const currentPage = page;

    useEffect(() => {
        if (wide) setDrawerOpen(false);
    }, [wide]);

    useEffect(() => {
        if (!user) return;
        let active = true;
        loadingList.current = true;
        setRefreshing(true);
        void request("app-center.list")
            .then(
                (result) => {
                    if (!active) return;
                    setDirectory(result as unknown as Directory);
                    setLoadError("");
                },
                (error) => {
                    if (active)
                        setLoadError(
                            error instanceof Error
                                ? error.message
                                : String(error),
                        );
                },
            )
            .finally(() => {
                if (active) {
                    loadingList.current = false;
                    setRefreshing(false);
                }
            });
        return () => {
            active = false;
            loadingList.current = false;
        };
    }, [user?.userId, user?.url, snapshot?.state?.revision, reload]);

    useEffect(() => {
        if (currentPage !== "services") return;
        const timer = setInterval(() => {
            if (!document.hidden && !operation.current && !loadingList.current)
                setReload((value) => value + 1);
        }, 3000);
        return () => clearInterval(timer);
    }, [currentPage]);

    const toolbar: PaneToolbarItem[] = useMemo(
        () => [
            {
                id: "sidebar",
                label: "应用中心导航",
                icon: "sidebar",
                placement: "start",
                selected: wide ? !collapsed : drawerOpen,
            },
            {
                id: "refresh",
                label: "刷新",
                icon: "refresh",
                placement: "end",
                spinning: refreshing,
            },
        ],
        [wide, collapsed, drawerOpen, refreshing],
    );
    usePaneToolbar(toolbar, (id) => {
        if (id === "sidebar") {
            if (wide) setCollapsed((value) => !value);
            else setDrawerOpen((value) => !value);
        }
        if (id === "refresh") setReload((value) => value + 1);
    });

    function executeNavigate(next: StorePage, search?: string) {
        if (next === currentPage && search === undefined) {
            if (selected) {
                pendingReturnFocusRef.current = lastOpenedAppIdRef.current;
            }
            if (serviceId) {
                pendingReturnServiceRef.current =
                    lastOpenedServiceIdRef.current;
            }
        }
        setPage(next);
        setSelected(undefined);
        setServiceId(undefined);
        setServiceDirty(false);
        if (search !== undefined) {
            setQueries((prev) => ({ ...prev, [next]: search }));
            setVisibleLimits((prev) => ({ ...prev, [next]: LIST_PAGE_SIZE }));
        }
        if (next !== currentPage || search !== undefined) {
            setFilter("all");
            setCategory("all");
        }
    }

    function requestLeaveServiceDetail(action: () => void) {
        if (currentPage === "services" && detailService && serviceDirty) {
            setDrawerOpen(false);
            setPendingLeave({ run: action });
            return;
        }
        action();
    }

    function navigate(next: StorePage, search?: string) {
        requestLeaveServiceDetail(() => executeNavigate(next, search));
    }

    function openDetail(item: StoreApp) {
        savedScrollRef.current = contentRef.current?.scrollTop ?? 0;
        lastOpenedAppIdRef.current = item.appId;
        setSelected(item.appId);
    }

    function closeDetail() {
        pendingReturnFocusRef.current = lastOpenedAppIdRef.current;
        setSelected(undefined);
    }

    function openServiceDetail(service: Service, scope?: ServiceDetailScope) {
        savedServiceScrollRef.current = contentRef.current?.scrollTop ?? 0;
        lastOpenedServiceIdRef.current = service.app_id;
        setServiceDirty(false);
        setServiceScope(defaultServiceScope(service, scope));
        setServiceId(service.app_id);
        if (contentRef.current) contentRef.current.scrollTop = 0;
    }

    function closeServiceDetail() {
        requestLeaveServiceDetail(() => {
            pendingReturnServiceRef.current = lastOpenedServiceIdRef.current;
            setServiceDirty(false);
            setServiceId(undefined);
        });
    }

    useLayoutEffect(() => {
        if (!visibleApp && !detailService) return;
        return focusAfterModalClose(() => {
            detailBackButtonRef.current?.focus({ preventScroll: true });
        });
    }, [visibleApp?.appId, detailService?.app_id]);

    useLayoutEffect(() => {
        if (visibleApp || !pendingReturnFocusRef.current) return;
        const returnId = pendingReturnFocusRef.current;
        pendingReturnFocusRef.current = null;
        if (contentRef.current) {
            contentRef.current.scrollTop = savedScrollRef.current;
        }
        const scope = contentRef.current ?? document;
        const focusReturnRow = () => {
            if (currentPage === "installed") {
                const row = Array.from(
                    scope.querySelectorAll<HTMLElement>("[data-installed-app]"),
                ).find((el) => el.dataset.installedApp === returnId);
                const trigger =
                    row?.querySelector<HTMLElement>(
                        "button[data-app-more-trigger]",
                    ) ?? row?.querySelector<HTMLElement>("button");
                trigger?.focus({ preventScroll: true });
                return;
            }
            const row = Array.from(
                scope.querySelectorAll<HTMLElement>("[data-discover-app]"),
            ).find((el) => el.dataset.discoverApp === returnId);
            const trigger = row?.querySelector<HTMLElement>(
                "button:not([data-discover-action])",
            );
            trigger?.focus({ preventScroll: true });
        };
        return focusAfterModalClose(focusReturnRow);
    }, [visibleApp, currentPage]);

    useLayoutEffect(() => {
        if (detailService || !pendingReturnServiceRef.current) return;
        const returnId = pendingReturnServiceRef.current;
        pendingReturnServiceRef.current = null;
        if (contentRef.current) {
            contentRef.current.scrollTop = savedServiceScrollRef.current;
        }
        const scope = contentRef.current ?? document;
        const focusReturnService = () => {
            const row = Array.from(
                scope.querySelectorAll<HTMLElement>("[data-service-id]"),
            ).find((el) => el.dataset.serviceId === returnId);
            const trigger =
                row?.querySelector<HTMLElement>(
                    "button[data-service-inspect]",
                ) ?? row?.querySelector<HTMLElement>("button");
            trigger?.focus({ preventScroll: true });
        };
        return focusAfterModalClose(focusReturnService);
    }, [detailService]);

    async function perform(
        id: string,
        run: () => Promise<unknown>,
        refresh: "local" | "remote" | "none",
        success?: string | ((result: unknown) => string | undefined),
    ): Promise<ActionOutcome> {
        if (operation.current) return { ok: false };
        operation.current = true;
        setBusyId(id);
        try {
            const result = await run();
            if (!(
                result &&
                typeof result === "object" &&
                "cancelled" in result &&
                result.cancelled === true
            )) {
                if (refresh === "local") await refreshSnapshot();
                if (refresh === "remote") setReload((value) => value + 1);
                const message =
                    typeof success === "function" ? success(result) : success;
                if (message)
                    toast({
                        type: "info",
                        body: message,
                        uniqueID: "store-success",
                    });
            }
            return { ok: true };
        } catch (error) {
            const msg = error instanceof Error ? error.message : String(error);
            toast({
                type: "error",
                body: msg,
                uniqueID: "store-error",
            });
            if (refresh === "local") {
                void refreshSnapshot().catch(() => {});
                setReload((value) => value + 1);
            }
            return { ok: false, error: msg };
        } finally {
            operation.current = false;
            setBusyId(undefined);
            setConfirmation(undefined);
        }
    }

    function install(item: StoreApp) {
        const pkg = item.client;
        if (!pkg) return;
        const { permissions, origins } = addedGrants(pkg, item.localApp);
        const base = item.localApp?.digest ?? "";
        const label = item.localApp ? "更新" : "获取";
        const run = () =>
            app.install(
                item.appId,
                pkg.digest,
                base,
                pkg.permissions ?? [],
                pkg.network_origins ?? [],
            );
        if (permissions.length || origins.length) {
            setConfirmation({
                id: item.appId,
                title: label + "「" + item.name + "」？",
                label,
                run,
                detail: [
                    permissions.length &&
                        "新增权限：" +
                            permissions.map(permissionLabel).join("、"),
                    origins.length && "新增网络来源：" + origins.join("、"),
                ]
                    .filter(Boolean)
                    .join("。"),
            });
        } else void perform(item.appId, run, "local");
    }

    function open(item: StoreApp) {
        void perform(item.appId, () => app.open(item.appId), "none");
    }

    function remove(item: StoreApp) {
        setConfirmation({
            id: item.appId,
            title: "卸载「" + item.name + "」？",
            label: "卸载",
            destructive: true,
            detail: "应用数据会保留。同来源的应用重新安装后可继续使用。",
            run: () => app.remove(item.appId),
        });
    }

    function actionFor(item: StoreApp) {
        return storeAction(item, canInstall, sameDistributor);
    }

    function handleAction(item: StoreApp) {
        const action = actionFor(item);
        if (action === "open") open(item);
        else if (action === "get" || action === "update") install(item);
    }

    function serviceRequest(
        service: Service,
        kind: string,
        fields: Record<string, Json> = {},
    ) {
        return () =>
            request("app-center." + kind, {
                app_id: service.app_id,
                ...fields,
            });
    }

    function review(
        service: Service,
        accept: boolean,
        settings?: SettingInput[],
        forceApprove?: boolean,
    ): Promise<ActionOutcome> {
        if (!service.pending?.request_id) return Promise.resolve({ ok: false });
        const fields: Record<string, Json> = {
            request_id: service.pending.request_id,
            approve: accept,
        };
        if (accept && forceApprove) {
            fields.force_approve = true;
        }
        if (accept && settings && settings.length > 0) {
            fields.settings = settings.map((item) => ({
                key: item.key,
                ...(item.value !== undefined ? { value: item.value } : {}),
                ...(item.clear ? { clear: true } : {}),
            }));
        }
        return perform(
            service.app_id,
            serviceRequest(service, "review", fields),
            "remote",
            accept ? "已批准上架申请" : "已拒绝上架申请",
        );
    }

    function saveSettings(
        service: Service,
        settings: SettingInput[],
    ): Promise<ActionOutcome> {
        if (!settings.length) return Promise.resolve({ ok: false });
        return perform(
            service.app_id,
            serviceRequest(service, "settingsSet", {
                settings: settings.map((item) => ({
                    key: item.key,
                    ...(item.value !== undefined ? { value: item.value } : {}),
                    ...(item.clear ? { clear: true } : {}),
                })),
            }),
            "remote",
            "运行参数已保存",
        );
    }

    function saveTestSettings(
        service: Service,
        settings: SettingInput[],
    ): Promise<ActionOutcome> {
        return perform(
            service.app_id,
            serviceRequest(service, "testSettingsSet", {
                settings: settings.map((item) => ({
                    key: item.key,
                    ...(item.value !== undefined ? { value: item.value } : {}),
                    ...(item.clear ? { clear: true } : {}),
                })),
            }),
            "remote",
            "测试槽运行参数已保存",
        );
    }

    function toggle(service: Service, enabled: boolean) {
        const run = serviceRequest(service, "set", { enabled });
        if (enabled) void perform(service.app_id, run, "remote", "已提交启用");
        else
            setConfirmation({
                id: service.app_id,
                title: "停用「" + serviceDisplayName(service) + "」？",
                label: "停用",
                detail: "服务会结束在途任务。数据库账号、库数据、私有数据卷及运行参数都会保留。",
                destructive: true,
                run,
            });
    }

    function removeService(service: Service) {
        setConfirmation({
            id: service.app_id,
            title: "下架「" + serviceDisplayName(service) + "」？",
            label: "彻底下架",
            detail: "将停止并删除正式版与测试槽容器，永久删除专属 Git 仓库、容器镜像、专属数据库、私有数据卷及已保存的运行参数（含密钥），并收回该应用的立项状态与管理员权限，且无法恢复。客户端包将不再分发。",
            destructive: true,
            run: serviceRequest(service, "remove", {
                expected_lifecycle_id: service.lifecycle_id ?? "",
            }),
        });
    }

    function reviewCreate(service: Service, accept: boolean) {
        if (!service.pending_create?.request_id) return;
        void perform(
            service.app_id,
            serviceRequest(service, "reviewCreate", {
                request_id: service.pending_create.request_id,
                approve: accept,
            }),
            "remote",
            accept ? "已批准立项申请并授予初始应用管理员" : "已拒绝立项申请",
        );
    }

    function reviewTestQuota(service: Service, accept: boolean) {
        if (!service.pending_test_quota?.request_id) return;
        void perform(
            service.app_id,
            serviceRequest(service, "reviewTestQuota", {
                request_id: service.pending_test_quota.request_id,
                approve: accept,
            }),
            "remote",
            accept ? "已批准测试资源额度申请" : "已拒绝测试资源额度申请",
        );
    }

    function openTest(service: Service, asAdmin: boolean) {
        void perform(
            service.app_id,
            () => app.openTest(service.app_id, asAdmin),
            "none",
            "已在独立测试子域打开测试版",
        );
    }

    function runAiReview(service: Service) {
        void perform(
            service.app_id,
            serviceRequest(service, "runAiReview"),
            "remote",
            (res) =>
                res &&
                typeof res === "object" &&
                "status" in res &&
                res.status === "cached"
                    ? "已命中当前测试槽版本的可信 AI 审查缓存"
                    : "已启动全栈 AI 安全审查，完成后将自动刷新",
        );
    }

    function removeTest(service: Service) {
        setConfirmation({
            id: service.app_id,
            title: "清理「" + serviceDisplayName(service) + "」测试槽？",
            label: "清理测试槽",
            detail: "将停止并删除该应用的测试槽容器、测试专属数据库与测试卷，绝不影响正式版运行。",
            destructive: true,
            run: serviceRequest(service, "removeTest"),
        });
    }

    function submitCreateApp() {
        const id = createAppId.trim();
        const name = createAppName.trim();
        const description = createAppDesc.trim();
        if (
            id.length === 0 ||
            id.length > 63 ||
            !/^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/.test(id)
        ) {
            setCreateError(
                "应用 ID 须以小写字母开头，仅含小写字母、数字和单个连字符，长度 1–63",
            );
            return;
        }
        if (!name || [...name].length > 64) {
            setCreateError("请输入 1–64 字的应用名称");
            return;
        }
        setCreateError("");
        void perform(
            "create-app",
            async () => {
                const res = await request("app-center.createApp", {
                    app_id: id,
                    name,
                    description,
                });
                setCreatingApp(false);
                setCreateAppId("");
                setCreateAppName("");
                setCreateAppDesc("");
                return res;
            },
            "remote",
            (res) =>
                res &&
                typeof res === "object" &&
                "auto_approved" in res &&
                res.auto_approved === true
                    ? "该应用已立项"
                    : "已提交新建应用立项申请，等待管理员批准",
        );
    }

    const pendingCount = services.filter(
        (service) =>
            service.pending ||
            service.pending_create ||
            service.pending_test_quota,
    ).length;

    const inServiceDetail =
        currentPage === "services" && Boolean(detailService);
    const activeServiceScope = detailService
        ? defaultServiceScope(detailService, serviceScope)
        : "production";
    const activeServiceStatus = detailService
        ? serviceHeaderStatusMeta(detailService, activeServiceScope)
        : null;

    return (
        <>
            <AppShell
                variant="elevated"
                height="fill"
                style={iosPlatform ? { height: "100%" } : undefined}
                mobileNav={{ breakpoint: "none" }}
                sideNav={
                    wide ? (
                        <AppCenterSideNav
                            page={currentPage}
                            administrator={administrator}
                            username={user?.username}
                            updates={updates.length}
                            pending={pendingCount}
                            onNavigate={navigate}
                            collapsed={collapsed}
                            onCollapse={setCollapsed}
                        />
                    ) : undefined
                }
            >
                <Layout
                    height="fill"
                    contentWidth={
                        visibleApp || inServiceDetail ? "48rem" : "60rem"
                    }
                    header={
                        visibleApp ? (
                            <LayoutHeader
                                padding={wide ? 5 : 4}
                                style={{
                                    paddingBlockStart: "var(--spacing-3)",
                                    paddingBlockEnd: "var(--spacing-1)",
                                }}
                            >
                                <HStack hAlign="start" vAlign="center">
                                    <Button
                                        ref={detailBackButtonRef}
                                        label={
                                            "返回" + storePageLabel(currentPage)
                                        }
                                        variant="ghost"
                                        size="sm"
                                        style={{
                                            marginInlineStart:
                                                "calc(var(--spacing-2) * -1)",
                                        }}
                                        icon={
                                            <Icon
                                                icon={ChevronLeftIcon}
                                                size="sm"
                                            />
                                        }
                                        onClick={closeDetail}
                                    />
                                </HStack>
                            </LayoutHeader>
                        ) : inServiceDetail &&
                          detailService &&
                          activeServiceStatus ? (
                            <LayoutHeader
                                padding={wide ? 5 : 4}
                                style={{
                                    paddingBlockStart: "var(--spacing-3)",
                                    paddingBlockEnd: "var(--spacing-1)",
                                }}
                            >
                                <VStack gap={2} width="100%">
                                    <HStack hAlign="start" vAlign="center">
                                        <Button
                                            ref={detailBackButtonRef}
                                            label="返回服务管理"
                                            variant="ghost"
                                            size="sm"
                                            style={{
                                                marginInlineStart:
                                                    "calc(var(--spacing-2) * -1)",
                                            }}
                                            icon={
                                                <Icon
                                                    icon={ChevronLeftIcon}
                                                    size="sm"
                                                />
                                            }
                                            onClick={closeServiceDetail}
                                        />
                                    </HStack>
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={3}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <Heading
                                            level={1}
                                            style={{
                                                minWidth: 0,
                                                overflowWrap: "anywhere",
                                                fontSize: wide
                                                    ? undefined
                                                    : "var(--font-size-xl)",
                                            }}
                                        >
                                            {`${serviceDisplayName(detailService)} · ${serviceScopeLabel(activeServiceScope)}`}
                                        </Heading>
                                        <HStack
                                            gap={2}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            {serviceDirty && (
                                                <Badge
                                                    variant="info"
                                                    label="未保存修改"
                                                    data-service-dirty-badge="true"
                                                    style={{ flexShrink: 0 }}
                                                />
                                            )}
                                            <Badge
                                                variant={
                                                    activeServiceStatus.badgeVariant
                                                }
                                                label={
                                                    activeServiceStatus.label
                                                }
                                                style={{ flexShrink: 0 }}
                                            />
                                        </HStack>
                                    </HStack>
                                </VStack>
                            </LayoutHeader>
                        ) : (
                            <LayoutHeader
                                padding={wide ? 5 : 4}
                                style={{
                                    paddingBlockEnd: "var(--spacing-1)",
                                }}
                            >
                                {wide ? (
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={4}
                                        width="100%"
                                    >
                                        <Heading level={1}>
                                            {storePageLabel(currentPage)}
                                        </Heading>
                                        <StoreSearch
                                            query={query}
                                            onChange={setQuery}
                                            page={currentPage}
                                            width="16rem"
                                        />
                                    </HStack>
                                ) : (
                                    <VStack gap={3} width="100%">
                                        <Heading level={1}>
                                            {storePageLabel(currentPage)}
                                        </Heading>
                                        <StoreSearch
                                            query={query}
                                            onChange={setQuery}
                                            page={currentPage}
                                            width="100%"
                                        />
                                    </VStack>
                                )}
                            </LayoutHeader>
                        )
                    }
                    content={
                        <LayoutContent
                            ref={contentRef}
                            isScrollable
                            padding={wide ? 5 : 4}
                            style={{
                                paddingBlockStart:
                                    visibleApp || inServiceDetail
                                        ? "var(--spacing-2)"
                                        : 0,
                                overscrollBehavior: "contain",
                            }}
                        >
                            <VStack
                                as="section"
                                data-app-center-content="true"
                                gap={4}
                                width="100%"
                            >
                                {loadError && (
                                    <Banner
                                        data-selectable="true"
                                        status="error"
                                        title="目录加载失败"
                                        description={loadError}
                                        endContent={
                                            <Button
                                                label="重试"
                                                size="sm"
                                                onClick={() =>
                                                    setReload(
                                                        (value) => value + 1,
                                                    )
                                                }
                                            />
                                        }
                                    />
                                )}
                                {currentPage !== "services" &&
                                    (!canInstall || !sameDistributor) && (
                                        <Banner
                                            data-selectable="true"
                                            status="info"
                                            title={
                                                !canInstall
                                                    ? "此设备仅浏览"
                                                    : "分发来源不同"
                                            }
                                            description={
                                                !canInstall
                                                    ? "请在 macOS 或 Web 客户端获取应用。随宿主交付的内置应用仍可打开。"
                                                    : "本机应用由 " +
                                                      distributor +
                                                      " 分发。请在该服务器上获取和更新。"
                                            }
                                        />
                                    )}
                                {visibleApp ? (
                                    <AppPage
                                        key={visibleApp.appId}
                                        item={visibleApp}
                                        action={actionFor(visibleApp)}
                                        busy={busyId === visibleApp.appId}
                                        wide={wide}
                                        onAction={() =>
                                            handleAction(visibleApp)
                                        }
                                        onOpen={() => open(visibleApp)}
                                        onRemove={
                                            visibleApp.localApp &&
                                            visibleApp.localApp.source !==
                                                "builtin"
                                                ? () => remove(visibleApp)
                                                : undefined
                                        }
                                        onService={
                                            administrator && visibleApp.listed
                                                ? () =>
                                                      navigate(
                                                          "services",
                                                          visibleApp.appId,
                                                      )
                                                : undefined
                                        }
                                    />
                                ) : currentPage === "explore" ? (
                                    <DiscoverPage
                                        items={filterStoreApps(
                                            catalog,
                                            query,
                                            category,
                                        )}
                                        featured={featured}
                                        categories={categories}
                                        category={category}
                                        onCategoryChange={updateCategory}
                                        wide={wide}
                                        loading={!directory && !loadError}
                                        query={query}
                                        updates={updates.length}
                                        busyId={busyId}
                                        visibleLimit={visibleLimits.explore}
                                        onShowMore={() => showMoreOn("explore")}
                                        actionFor={actionFor}
                                        onUpdates={() => navigate("installed")}
                                        onClear={() => {
                                            setQuery("");
                                            updateCategory("all");
                                        }}
                                        onSelect={openDetail}
                                        onAction={handleAction}
                                    />
                                ) : currentPage === "installed" ? (
                                    <InstalledPage
                                        items={filterStoreApps(
                                            installed,
                                            query,
                                        )}
                                        updates={filterStoreApps(
                                            updates,
                                            query,
                                        )}
                                        totalCount={installed.length}
                                        query={query}
                                        busyId={busyId}
                                        visibleLimit={visibleLimits.installed}
                                        onShowMore={() =>
                                            showMoreOn("installed")
                                        }
                                        onClear={() => setQuery("")}
                                        onUpdate={install}
                                        onOpen={open}
                                        onDetails={openDetail}
                                        onRemove={remove}
                                    />
                                ) : inServiceDetail && detailService ? (
                                    <ServiceDetailPage
                                        service={detailService}
                                        scope={activeServiceScope}
                                        onScopeChange={setServiceScope}
                                        administrator={administrator}
                                        iosPlatform={iosPlatform}
                                        wide={wide}
                                        busy={!!busyId}
                                        onToggleEnabled={toggle}
                                        onReview={review}
                                        onReviewCreate={reviewCreate}
                                        onReviewTestQuota={reviewTestQuota}
                                        onOpenTest={openTest}
                                        onRemoveTest={removeTest}
                                        onRunAiReview={runAiReview}
                                        onSaveSettings={saveSettings}
                                        onSaveTestSettings={saveTestSettings}
                                        onRequestRemove={removeService}
                                        onDirtyChange={setServiceDirty}
                                    />
                                ) : (
                                    <ServicesPage
                                        services={services}
                                        localApps={snapshot?.apps}
                                        administrator={administrator}
                                        query={query}
                                        filter={filter}
                                        onFilter={updateFilter}
                                        loading={!directory && !loadError}
                                        busyId={busyId}
                                        visibleLimit={visibleLimits.services}
                                        onShowMore={() =>
                                            showMoreOn("services")
                                        }
                                        onCreateApp={() => {
                                            setCreateError("");
                                            setCreatingApp(true);
                                        }}
                                        onInspect={openServiceDetail}
                                        onToggle={toggle}
                                        onReview={review}
                                        onReviewCreate={reviewCreate}
                                        onReviewTestQuota={reviewTestQuota}
                                        onRemove={removeService}
                                        onClear={() => {
                                            setQuery("");
                                            updateFilter("all");
                                        }}
                                    />
                                )}
                            </VStack>
                        </LayoutContent>
                    }
                />
                <Dialog
                    isOpen={creatingApp}
                    width={420}
                    purpose="form"
                    onOpenChange={(open) => {
                        if (!open && !busyId) setCreatingApp(false);
                    }}
                >
                    <Layout
                        header={
                            <DialogHeader
                                title="新建独立应用"
                                hasDivider
                                onOpenChange={(open) => {
                                    if (!open && !busyId) setCreatingApp(false);
                                }}
                            />
                        }
                        content={
                            <LayoutContent>
                                <VStack
                                    as="form"
                                    id="create-app-form"
                                    {...{ noValidate: true }}
                                    gap={3}
                                    onSubmit={(event) => {
                                        event.preventDefault();
                                        submitCreateApp();
                                    }}
                                >
                                    {createError && (
                                        <Banner
                                            data-selectable="true"
                                            status="error"
                                            title={createError}
                                        />
                                    )}
                                    <TextInput
                                        label="应用 ID"
                                        placeholder="例如 my-notes"
                                        description="1–63 位小写字母、数字或连字符，创建后作为唯一路由与存储标识。"
                                        isRequired
                                        autoCapitalize="none"
                                        hasAutoCorrect={false}
                                        hasSpellCheck={false}
                                        isDisabled={!!busyId}
                                        value={createAppId}
                                        onChange={setCreateAppId}
                                    />
                                    <TextInput
                                        label="应用名称"
                                        placeholder="例如 便签助手"
                                        isRequired
                                        isDisabled={!!busyId}
                                        value={createAppName}
                                        onChange={setCreateAppName}
                                    />
                                    <TextInput
                                        label="应用简介"
                                        placeholder="一句话说明应用用途（可选）"
                                        isDisabled={!!busyId}
                                        value={createAppDesc}
                                        onChange={setCreateAppDesc}
                                    />
                                </VStack>
                            </LayoutContent>
                        }
                        footer={
                            <LayoutFooter hasDivider>
                                <HStack hAlign="end" gap={2} width="100%">
                                    <Button
                                        label="取消"
                                        variant="ghost"
                                        isDisabled={!!busyId}
                                        onClick={() => setCreatingApp(false)}
                                    />
                                    <Button
                                        label="提交立项申请"
                                        variant="primary"
                                        type="submit"
                                        form="create-app-form"
                                        isLoading={busyId === "create-app"}
                                        isDisabled={!!busyId}
                                    />
                                </HStack>
                            </LayoutFooter>
                        }
                    />
                </Dialog>
                {pendingLeave && (
                    <AlertDialog
                        isOpen
                        title="放弃未保存的参数修改？"
                        description="当前运行参数修改尚未保存，离开后将丢失这些改动。"
                        actionLabel="放弃修改"
                        cancelLabel="继续编辑"
                        actionVariant="destructive"
                        onOpenChange={(open) => {
                            if (!open) setPendingLeave(null);
                        }}
                        onAction={() => {
                            const action = pendingLeave.run;
                            setPendingLeave(null);
                            action();
                        }}
                    />
                )}
                {confirmation && (
                    <AlertDialog
                        isOpen
                        title={confirmation.title}
                        description={confirmation.detail}
                        actionLabel={confirmation.label}
                        cancelLabel="取消"
                        actionVariant={
                            confirmation.destructive ? "destructive" : "primary"
                        }
                        isActionLoading={!!busyId}
                        onOpenChange={(open) => {
                            if (!open && !busyId) setConfirmation(undefined);
                        }}
                        onAction={() =>
                            void perform(
                                confirmation.id,
                                confirmation.run,
                                currentPage === "services" ? "remote" : "local",
                            )
                        }
                    />
                )}
            </AppShell>
            {!wide && (
                <AppCenterDrawer
                    isOpen={drawerOpen}
                    onOpenChange={setDrawerOpen}
                    page={currentPage}
                    administrator={administrator}
                    username={user?.username}
                    updates={updates.length}
                    pending={pendingCount}
                    onNavigate={navigate}
                />
            )}
        </>
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <LayerProvider toast={{ position: "bottomEnd", maxVisible: 3 }}>
            <AppCenter />
        </LayerProvider>
    </AppBoundary>,
);
