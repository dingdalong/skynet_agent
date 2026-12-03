import {
    Fragment,
    useCallback,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
    type PointerEvent as ReactPointerEvent,
    type ReactNode,
} from "react";
import {
    AlertDialog,
    AspectRatio,
    Badge,
    Button,
    Card,
    Carousel,
    Center,
    ClickableCard,
    Divider,
    DropdownMenu,
    EmptyState,
    Grid,
    Heading,
    HStack,
    Icon,
    IconButton,
    List,
    ListItem,
    MoreMenu,
    OverflowList,
    ResizeHandle,
    Section,
    StatusDot,
    Text,
    TextInput,
    Thumbnail,
    ToggleButton,
    ToggleButtonGroup,
    Toolbar,
    useSnapPaging,
    useToast,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    Bars3BottomLeftIcon,
    Cog6ToothIcon,
    ExclamationTriangleIcon,
    HomeIcon,
    ListBulletIcon,
    MagnifyingGlassIcon,
    PencilSquareIcon,
    RectangleStackIcon,
    SignalIcon,
    Squares2X2Icon,
    TrashIcon,
} from "@heroicons/react/24/outline";
import { useHotkeys, usePanGesture } from "@astryxdesign/core/hooks";
import type {
    AppSummary,
    HostSnapshot,
    Json,
    PaneToolbar,
    PaneToolbarIcon,
    PaneToolbarItem,
    WorkspaceCommandName,
} from "@skynet/contracts";
import { tokens } from "@skynet/tokens";
import { CommandPaletteModal } from "./CommandPaletteModal";
import { AppArtwork, Launchers } from "./Launchers";
import {
    beginDividerDrag,
    gripPlacement,
    moveDividerDrag,
    splitFrames,
    type DividerDrag,
    type Placement,
} from "./geometry";
import {
    activePaneId,
    defaultOverviewViewMode,
    filterAndSortOverviewApps,
    formatServerHost,
    isOverviewSplitApp,
    overviewFilterCounts,
    overviewSplitPlan,
    splitRatioPercentages,
    type CommandStep,
    type OverviewFilter,
    type OverviewViewMode,
    type PaletteAction,
} from "./presentation";
import { useOverviewMotion } from "./useOverviewMotion";

type Execute = (
    name: WorkspaceCommandName,
    input?: Record<string, Json>,
) => Promise<boolean>;
type ShellProps = {
    snapshot: HostSnapshot;
    execute: Execute;
    errors: Record<string, string>;
    retry: (id: string) => void;
    toolbars: Record<string, PaneToolbar>;
    previews?: Record<string, string>;
    activate: (appId: string, document: string, action: string) => void;
};

const TOOLBAR_ICON_MAP: Record<PaneToolbarIcon, typeof HomeIcon> = {
    sidebar: Bars3BottomLeftIcon,
    newChat: PencilSquareIcon,
    refresh: ArrowPathIcon,
    settings: Cog6ToothIcon,
    connection: SignalIcon,
    search: MagnifyingGlassIcon,
};

const control = (
    label: string,
    icon:
        "chevronLeft" | "chevronsLeft" | "chevronsRight" | "close" | "overview",
    click: () => void,
) => (
    <IconButton
        icon={
            <Icon
                icon={
                    icon === "chevronLeft"
                        ? HomeIcon
                        : icon === "overview"
                          ? RectangleStackIcon
                          : icon
                }
            />
        }
        label={label}
        tooltip={label}
        variant="ghost"
        onClick={click}
    />
);

function OverviewCard({
    app,
    execute,
    compact,
    tall,
    preview,
    statusLabel,
    statusVariant,
    reduceMotion,
}: {
    app: AppSummary;
    execute: Execute;
    compact: boolean;
    tall?: boolean;
    preview?: string;
    statusLabel?: string;
    statusVariant?: "info" | "success" | "warning" | "error" | "neutral";
    reduceMotion: boolean;
}) {
    const ref = useRef<HTMLDivElement>(null);
    const dragRef = useRef<{
        pointerId: number;
        startX: number;
        startY: number;
        lastY: number;
        lastTime: number;
        velocityY: number;
        locked: "none" | "up" | "ignore";
    } | null>(null);
    const suppressClick = useRef(false);
    const [dragOffset, setDragOffset] = useState(0);
    const [dismissing, setDismissing] = useState(false);

    const dismiss = useCallback(() => {
        if (dismissing) return;
        if (reduceMotion) {
            void execute("close", { appId: app.id });
            return;
        }
        setDismissing(true);
        setTimeout(() => {
            void execute("close", { appId: app.id });
        }, 160);
    }, [app.id, dismissing, execute, reduceMotion]);

    const onPointerDownCapture = (event: ReactPointerEvent<HTMLElement>) => {
        if (dismissing || !event.isPrimary || event.button !== 0) return;
        const target = event.target as Element | null;
        if (target?.closest("[data-overview-close]")) return;
        suppressClick.current = false;
        dragRef.current = {
            pointerId: event.pointerId,
            startX: event.clientX,
            startY: event.clientY,
            lastY: event.clientY,
            lastTime: event.timeStamp,
            velocityY: 0,
            locked: "none",
        };
    };

    const onPointerMoveCapture = (event: ReactPointerEvent<HTMLElement>) => {
        const drag = dragRef.current;
        if (
            !drag ||
            drag.pointerId !== event.pointerId ||
            drag.locked === "ignore"
        ) {
            return;
        }
        const dx = event.clientX - drag.startX;
        const dy = event.clientY - drag.startY;
        if (drag.locked === "none") {
            if (Math.hypot(dx, dy) < 6) return;
            if (compact && Math.abs(dx) > Math.abs(dy)) {
                drag.locked = "ignore";
                return;
            }
            if (dy < 0 && Math.abs(dy) >= Math.abs(dx)) {
                drag.locked = "up";
                suppressClick.current = true;
                try {
                    event.currentTarget.setPointerCapture(event.pointerId);
                } catch {
                    // Synthetic pointer events in tests may not have an active pointer id.
                }
            } else {
                drag.locked = "ignore";
                return;
            }
        }
        const dt = Math.max(1, event.timeStamp - drag.lastTime);
        drag.velocityY = (event.clientY - drag.lastY) / dt;
        drag.lastY = event.clientY;
        drag.lastTime = event.timeStamp;
        setDragOffset(Math.min(0, dy));
    };

    const finishDrag = (
        event: ReactPointerEvent<HTMLElement>,
        cancelled: boolean,
    ) => {
        const drag = dragRef.current;
        if (!drag || drag.pointerId !== event.pointerId) return;
        dragRef.current = null;
        if (drag.locked !== "up") return;
        if (event.currentTarget.hasPointerCapture?.(event.pointerId)) {
            event.currentTarget.releasePointerCapture(event.pointerId);
        }
        const dy = event.clientY - drag.startY;
        if (!cancelled && (dy < -72 || (dy < -36 && drag.velocityY < -0.45))) {
            dismiss();
        } else {
            setDragOffset(0);
        }
        window.setTimeout(() => {
            suppressClick.current = false;
        }, 0);
    };

    const dragProgress = Math.min(1, Math.abs(dragOffset) / 160);
    const transform = dismissing
        ? "translateY(-220px)"
        : dragOffset < 0
          ? `translateY(${dragOffset}px)`
          : undefined;
    const opacity = dismissing ? 0 : 1 - dragProgress * 0.55;

    return (
        <VStack
            ref={ref}
            data-overview-card={app.id}
            width={tall ? "min(320px, 84vw)" : "100%"}
            onPointerDownCapture={onPointerDownCapture}
            onPointerMoveCapture={onPointerMoveCapture}
            onPointerUpCapture={(event) => finishDrag(event, false)}
            onPointerCancel={(event) => finishDrag(event, true)}
            onLostPointerCapture={(event) => finishDrag(event, true)}
            onDragStart={(event) => event.preventDefault()}
            style={{
                flexShrink: 0,
                transform,
                opacity,
                transition: dragOffset < 0 && !dismissing ? "none" : undefined,
                touchAction: compact ? "pan-x" : "none",
            }}
        >
            <ClickableCard
                label={`打开${app.name}`}
                padding={0}
                elevation="med"
                width="100%"
                onClick={() => {
                    if (suppressClick.current || dismissing) return;
                    void execute("restore", { appId: app.id });
                }}
            >
                <VStack gap={0} width="100%" hAlign="stretch">
                    <HStack
                        data-overview-header=""
                        padding={2}
                        paddingInline={3}
                        align="center"
                        justify="between"
                        gap={1.5}
                    >
                        <HStack
                            align="center"
                            gap={2}
                            style={{ flex: 1, minWidth: 0 }}
                        >
                            <AppArtwork app={app} size={24} />
                            <Text weight="semibold" size="sm" maxLines={1}>
                                {app.name}
                            </Text>
                        </HStack>
                        {statusLabel && (
                            <Badge
                                variant={statusVariant ?? "info"}
                                label={statusLabel}
                            />
                        )}
                        <IconButton
                            data-overview-close=""
                            icon={<Icon icon="close" size="sm" />}
                            label={`关闭${app.name}`}
                            tooltip={`关闭${app.name}`}
                            variant="ghost"
                            size="sm"
                            onClick={(event) => {
                                event.stopPropagation();
                                dismiss();
                            }}
                        />
                    </HStack>
                    <Divider />
                    <AspectRatio
                        ratio={tall ? 9 / 14 : 16 / 10}
                        data-overview-preview={app.id}
                    >
                        {preview ? (
                            <Thumbnail
                                className="skynet-overview-thumb"
                                src={preview}
                                alt=""
                            />
                        ) : (
                            <Section
                                variant="muted"
                                width="100%"
                                height="100%"
                                padding={4}
                            >
                                <Center axis="both" height="100%">
                                    <VStack align="center" gap={2}>
                                        <AppArtwork app={app} size={60} />
                                        <Text
                                            size="xsm"
                                            color="secondary"
                                            maxLines={1}
                                        >
                                            {app.status === "failed"
                                                ? "运行异常"
                                                : statusLabel || "运行中"}
                                        </Text>
                                    </VStack>
                                </Center>
                            </Section>
                        )}
                    </AspectRatio>
                </VStack>
            </ClickableCard>
        </VStack>
    );
}

function PlacementControl({
    app,
    width,
    side,
    execute,
}: {
    app: AppSummary;
    width: number;
    side: number;
    execute: Execute;
}) {
    const ref = useRef<HTMLButtonElement>(null);
    const start = useRef(0);
    const moved = useRef(false);
    const [preview, setPreview] = useState<Placement>();
    const place = (edge: Placement) =>
        execute("split", { appId: app.id, edge });
    usePanGesture(ref, {
        axis: "x",
        onPan: ({ state, translation }) => {
            if (state === "began") {
                const rect = ref.current!.getBoundingClientRect();
                start.current = rect.left + rect.width / 2;
                moved.current = true;
            }
            const edge = gripPlacement(
                start.current + translation.x,
                translation.x,
                width,
            );
            if (state === "changed") setPreview(edge);
            if (state === "ended" || state === "cancelled") {
                setPreview(undefined);
                if (state === "ended" && edge) place(edge);
            }
        },
    });
    return (
        <IconButton
            ref={ref}
            label={
                preview
                    ? preview === "left"
                        ? "放到左侧"
                        : "放到右侧"
                    : "分屏或交换位置"
            }
            tooltip={
                preview
                    ? preview === "left"
                        ? "放到左侧"
                        : "放到右侧"
                    : "分屏或交换位置"
            }
            icon={
                <Icon
                    icon={
                        preview === "left"
                            ? "chevronsLeft"
                            : preview === "right"
                              ? "chevronsRight"
                              : "viewColumns"
                    }
                />
            }
            variant="ghost"
            onPointerDown={() => {
                moved.current = false;
            }}
            onClick={(event) => {
                if (!moved.current || event.detail === 0)
                    place(side === 0 ? "right" : "left");
            }}
        />
    );
}

function PanelToolbar({
    app,
    toolbar,
    activate,
    execute,
    wide,
    index,
    width,
    isSplit,
    isActive,
    recentCount,
}: Pick<ShellProps, "activate" | "execute"> & {
    app: AppSummary;
    toolbar?: PaneToolbar;
    wide: boolean;
    index: number;
    width: number;
    isSplit: boolean;
    isActive: boolean;
    recentCount: number;
}) {
    const invoke = (id: string) =>
        toolbar && activate(app.id, toolbar.presentationId, id);
    const menuItem = (choice: PaneToolbarItem) => ({
        id: choice.id,
        label: choice.label,
        icon: choice.selected ? ("check" as const) : undefined,
        onClick: () => invoke(choice.id),
    });

    const renderItemControl = (item: PaneToolbarItem): ReactNode => {
        const choices = item.choices?.map(menuItem);
        if (choices) {
            return (
                <DropdownMenu
                    button={{
                        label: item.label,
                        variant: "ghost",
                        isDisabled: !choices.length,
                    }}
                    items={choices}
                />
            );
        }
        const IconGlyph = item.icon ? TOOLBAR_ICON_MAP[item.icon] : undefined;
        if (IconGlyph) {
            return (
                <IconButton
                    label={item.label}
                    tooltip={item.label}
                    variant={item.selected ? "secondary" : "ghost"}
                    aria-pressed={item.selected}
                    icon={
                        <Icon
                            icon={IconGlyph}
                            className={
                                item.spinning ? "skynet-spin" : undefined
                            }
                        />
                    }
                    onClick={() => invoke(item.id)}
                />
            );
        }
        return (
            <Button
                label={item.label}
                variant={item.selected ? "secondary" : "ghost"}
                aria-pressed={item.selected}
                onClick={() => invoke(item.id)}
            />
        );
    };

    const allItems = toolbar?.items ?? [];
    const startItems = allItems.filter((item) => item.placement === "start");
    const endAppItems = allItems.filter((item) => item.placement !== "start");

    const endActions: {
        id: string;
        control: ReactNode;
        menu: Parameters<typeof MoreMenu>[0]["items"][number];
    }[] = endAppItems.map((item) => {
        const choices = item.choices?.map(menuItem);
        return {
            id: item.id,
            control: renderItemControl(item),
            menu: choices
                ? {
                      type: "section" as const,
                      title: item.label,
                      items: choices,
                  }
                : menuItem(item),
        };
    });

    const overview = () => execute("overview");
    const close = () => execute("close", { appId: app.id });

    if (wide) {
        endActions.push({
            id: "placement",
            control: (
                <PlacementControl
                    app={app}
                    width={width}
                    side={index}
                    execute={execute}
                />
            ),
            menu: {
                label: "分屏或交换位置",
                onClick: () =>
                    void execute("split", {
                        appId: app.id,
                        edge: index === 0 ? "right" : "left",
                    }),
            },
        });
    }
    if (isSplit) {
        const edge: Placement = index === 0 ? "left" : "right";
        const collapse = () => execute("collapse", { edge });
        endActions.push({
            id: "collapse",
            control: control(
                "收起此面板",
                index === 0 ? "chevronsLeft" : "chevronsRight",
                collapse,
            ),
            menu: { label: "收起此面板", onClick: collapse },
        });
    }
    endActions.push(
        {
            id: "overview",
            control: (
                <IconButton
                    icon={<Icon icon={RectangleStackIcon} />}
                    label="后台应用"
                    tooltip={
                        recentCount > 1
                            ? `后台应用（${recentCount} 个）`
                            : "后台应用"
                    }
                    variant="ghost"
                    onClick={overview}
                />
            ),
            menu: { label: "后台应用", onClick: overview },
        },
        {
            id: "close",
            control: control(`关闭${app.name}`, "close", close),
            menu: { label: `关闭${app.name}`, onClick: close },
        },
    );

    return (
        <Toolbar
            label={`${app.name}工具栏`}
            data-pane-toolbar={app.id}
            data-active-pane={isSplit && isActive ? "true" : "false"}
            onFocus={(event) => {
                const target = event.target as HTMLElement;
                if (
                    target.closest('[role="menu"]') ||
                    target.getAttribute("aria-haspopup") === "menu"
                ) {
                    event.preventDefault();
                }
            }}
            style={{
                containerType: "inline-size",
                paddingBlockStart:
                    "var(--safe-area-top, env(safe-area-inset-top, 0px))",
                paddingInlineStart:
                    index === 0
                        ? "var(--safe-area-left, env(safe-area-inset-left, 0px))"
                        : undefined,
                paddingInlineEnd:
                    !isSplit || index === 1
                        ? "var(--safe-area-right, env(safe-area-inset-right, 0px))"
                        : undefined,
                boxShadow:
                    isSplit && isActive
                        ? "inset 0 2px 0 0 var(--color-accent)"
                        : undefined,
            }}
            dividers={["bottom"]}
            startContent={
                <HStack
                    align="center"
                    gap={1}
                    style={{
                        minWidth: 0,
                        paddingInlineStart:
                            index === 0
                                ? "var(--window-controls-end, 0px)"
                                : undefined,
                    }}
                >
                    {control("返回桌面", "chevronLeft", () => execute("home"))}
                    {startItems.map((item) => (
                        <Fragment key={item.id}>
                            {renderItemControl(item)}
                        </Fragment>
                    ))}
                    <HStack
                        align="center"
                        gap={1.5}
                        paddingInlineStart={1}
                        style={{ minWidth: 0 }}
                    >
                        {isSplit && isActive && (
                            <StatusDot variant="accent" label="当前活动面板" />
                        )}
                        <Text
                            maxLines={1}
                            weight={isSplit && isActive ? "semibold" : "medium"}
                            color={
                                isSplit && !isActive ? "secondary" : "primary"
                            }
                        >
                            {app.name}
                        </Text>
                    </HStack>
                </HStack>
            }
            endContent={
                <HStack
                    align="center"
                    justify="end"
                    gap={0.5}
                    style={{ minWidth: 0 }}
                >
                    <OverflowList
                        gap={0.5}
                        overflowRenderer={(hidden) => (
                            <MoreMenu
                                label="更多"
                                alignment="end"
                                items={hidden.map(
                                    ({ index: itemIdx }) =>
                                        endActions[itemIdx].menu,
                                )}
                            />
                        )}
                    >
                        {endActions.map((action) => (
                            <HStack
                                key={action.id}
                                width="max-content"
                                style={{ flexShrink: 0 }}
                            >
                                {action.control}
                            </HStack>
                        ))}
                    </OverflowList>
                </HStack>
            }
        />
    );
}

export function Workspace(props: ShellProps) {
    const { snapshot, execute, previews = {} } = props;
    const container = useRef<HTMLElement>(null);
    const overviewGridRef = useRef<HTMLDivElement>(null);
    const [width, setWidth] = useState(window.innerWidth);
    const [paletteOpen, setPaletteOpen] = useState(false);
    const [logoutOpen, setLogoutOpen] = useState(false);
    const [loggingOut, setLoggingOut] = useState(false);
    const [closingAll, setClosingAll] = useState(false);
    const [overviewQuery, setOverviewQuery] = useState("");
    const [overviewFilter, setOverviewFilter] = useState<OverviewFilter>("all");
    const [overviewModeOverride, setOverviewModeOverride] =
        useState<OverviewViewMode | null>(null);
    const showToast = useToast();
    const snapPaging = useSnapPaging({ pages: "item" });

    useLayoutEffect(() => {
        const element = container.current!;
        const measure = () => setWidth(element.clientWidth);
        const observer = new ResizeObserver(measure);
        measure();
        observer.observe(element);
        return () => observer.disconnect();
    }, []);
    const { workspace, preferences } = snapshot;
    const compact = width > 0 && width < 520;
    const wide =
        snapshot.capabilities.splitView &&
        width >= 2 * tokens.shell.comfortablePane + tokens.shell.divider;
    const panes = visiblePanes(workspace, wide);
    const activePane = activePaneId(workspace, panes);
    const recentApps = useMemo(
        () =>
            workspace.recent
                .map((id) => snapshot.apps.find((app) => app.id === id))
                .filter((app): app is AppSummary => Boolean(app)),
        [workspace.recent, snapshot.apps],
    );
    const filterCounts = useMemo(
        () => overviewFilterCounts(recentApps, workspace),
        [recentApps, workspace],
    );
    const filteredRecentApps = useMemo(
        () =>
            filterAndSortOverviewApps(
                recentApps,
                workspace,
                overviewQuery,
                overviewFilter,
            ),
        [recentApps, workspace, overviewQuery, overviewFilter],
    );
    const overviewMode: OverviewViewMode =
        overviewModeOverride ??
        defaultOverviewViewMode(recentApps.length, compact);
    const effectiveOverviewMode: OverviewViewMode = compact
        ? overviewMode === "grid" || overviewMode === "list"
            ? "grid"
            : "carousel"
        : overviewMode === "list"
          ? "list"
          : "cards";

    useOverviewMotion(
        overviewGridRef,
        preferences.reduceMotion,
        filteredRecentApps.map((item) => item.id).join("|") +
            ":" +
            effectiveOverviewMode,
    );

    useEffect(() => {
        if (workspace.mode !== "overview") {
            setOverviewQuery("");
            setOverviewFilter("all");
            setOverviewModeOverride(null);
        }
    }, [workspace.mode]);

    useEffect(() => {
        if (overviewFilter !== "all" && filterCounts[overviewFilter] === 0) {
            setOverviewFilter("all");
        }
    }, [filterCounts, overviewFilter]);

    const runSteps = useCallback(
        async (steps: CommandStep[]) => {
            for (const step of steps) {
                const ok = await execute(step.name, step.input);
                if (!ok) return false;
            }
            return true;
        },
        [execute],
    );

    const handleCloseAll = useCallback(async () => {
        if (closingAll || !workspace.recent.length) return;
        setClosingAll(true);
        try {
            let closed = 0;
            for (const id of [...workspace.recent]) {
                const ok = await execute("close", { appId: id });
                if (!ok) break;
                closed++;
            }
            if (closed > 0) {
                showToast({
                    type: "info",
                    body: "已关闭全部后台应用",
                    uniqueID: "workspace-close-all",
                    autoHideDuration: 2200,
                });
            }
        } finally {
            setClosingAll(false);
        }
    }, [closingAll, workspace.recent, execute, showToast]);

    const handlePaletteAction = useCallback(
        (action: PaletteAction) => {
            if (action.kind === "steps") {
                void runSteps(action.steps);
            } else if (action.kind === "closeAll") {
                void handleCloseAll();
            } else if (action.kind === "requestLogout") {
                setLogoutOpen(true);
            }
        },
        [runSteps, handleCloseAll],
    );

    useHotkeys([
        {
            keys: "mod+k",
            onPress: () => setPaletteOpen((open) => !open),
            isDisabled: logoutOpen,
        },
        {
            keys: "Escape",
            onPress: () => {
                const emptyIndex = panes.indexOf(null);
                if (panes.length === 2 && emptyIndex >= 0) {
                    void execute("collapse", {
                        edge: emptyIndex === 0 ? "left" : "right",
                    });
                }
            },
            isDisabled:
                paletteOpen ||
                logoutOpen ||
                panes.length !== 2 ||
                !panes.includes(null),
        },
    ]);

    useEffect(() => {
        const onNativePalette = () => {
            if (!logoutOpen) setPaletteOpen((open) => !open);
        };
        const onRequestLogout = () => {
            setPaletteOpen(false);
            setLogoutOpen(true);
        };
        window.addEventListener("workspace:commandPalette", onNativePalette);
        window.addEventListener("workspace:requestLogout", onRequestLogout);
        return () => {
            window.removeEventListener(
                "workspace:commandPalette",
                onNativePalette,
            );
            window.removeEventListener(
                "workspace:requestLogout",
                onRequestLogout,
            );
        };
    }, [logoutOpen]);

    const toggleOverviewViewMode = () => {
        if (compact) {
            setOverviewModeOverride(
                effectiveOverviewMode === "carousel" ? "grid" : "carousel",
            );
        } else {
            setOverviewModeOverride(
                effectiveOverviewMode === "cards" ? "list" : "cards",
            );
        }
    };

    const showOverviewFilters = recentApps.length > 4 || Boolean(overviewQuery);

    const statusMetaForApp = (app: AppSummary) => {
        if (app.status === "failed") {
            return { label: "运行异常", variant: "error" as const };
        }
        if (isOverviewSplitApp(workspace, app.id)) {
            return { label: "分屏中", variant: "info" as const };
        }
        if (workspace.recent[0] === app.id) {
            return { label: "最近", variant: "neutral" as const };
        }
        return { label: undefined, variant: "neutral" as const };
    };

    const [animateDesktopEnter, setAnimateDesktopEnter] = useState(false);
    const prevModeRef = useRef(workspace.mode);
    useLayoutEffect(() => {
        if (prevModeRef.current !== workspace.mode) {
            setAnimateDesktopEnter(workspace.mode === "desktop");
            prevModeRef.current = workspace.mode;
        }
    }, [workspace.mode]);

    return (
        <VStack
            ref={container}
            height="100dvh"
            gap={0}
            style={{
                overflow: "hidden",
                background:
                    workspace.mode === "apps"
                        ? undefined
                        : `var(--wallpaper-${preferences.wallpaper})`,
            }}
        >
            {workspace.mode === "desktop" ? (
                <Launchers
                    snapshot={snapshot}
                    execute={execute}
                    compact={compact}
                    animateEnter={animateDesktopEnter}
                    onOpenPalette={() => setPaletteOpen(true)}
                    onRequestLogout={() => setLogoutOpen(true)}
                />
            ) : workspace.mode === "overview" ? (
                <VStack
                    height="100%"
                    gap={0}
                    style={{
                        minHeight: 0,
                        background: `var(--wallpaper-${preferences.wallpaper})`,
                    }}
                >
                    <VStack
                        height="100%"
                        gap={0}
                        className="skynet-overview-scrim skynet-pane-enter"
                        data-overview-backdrop=""
                        style={{ minHeight: 0 }}
                        onClick={(event) => {
                            const target = event.target as HTMLElement | null;
                            if (
                                !target ||
                                target.closest(
                                    '[data-overview-card], [role="toolbar"], [data-overview-controls], button, input, a, [role="button"], [role="menu"], dialog',
                                )
                            ) {
                                return;
                            }
                            void execute("home");
                        }}
                    >
                        <Toolbar
                            label="后台应用"
                            dividers={["bottom"]}
                            style={{
                                paddingBlockStart:
                                    "var(--safe-area-top, env(safe-area-inset-top, 0px))",
                                paddingInlineStart:
                                    "var(--safe-area-left, env(safe-area-inset-left, 0px))",
                                paddingInlineEnd:
                                    "var(--safe-area-right, env(safe-area-inset-right, 0px))",
                            }}
                            startContent={
                                <HStack
                                    align="center"
                                    gap={2}
                                    style={{
                                        paddingInlineStart:
                                            "var(--window-controls-end, 0px)",
                                    }}
                                >
                                    {control("返回桌面", "chevronLeft", () =>
                                        execute("home"),
                                    )}
                                    <Heading level={3} accessibilityLevel={1}>
                                        后台应用
                                    </Heading>
                                    {recentApps.length > 0 && (
                                        <Badge
                                            variant="neutral"
                                            label={`${recentApps.length}`}
                                        />
                                    )}
                                </HStack>
                            }
                            endContent={
                                <HStack align="center" gap={1}>
                                    {recentApps.length > 1 && (
                                        <IconButton
                                            icon={
                                                <Icon
                                                    icon={
                                                        compact
                                                            ? effectiveOverviewMode ===
                                                              "carousel"
                                                                ? Squares2X2Icon
                                                                : RectangleStackIcon
                                                            : effectiveOverviewMode ===
                                                                "cards"
                                                              ? ListBulletIcon
                                                              : Squares2X2Icon
                                                    }
                                                />
                                            }
                                            label={
                                                compact
                                                    ? effectiveOverviewMode ===
                                                      "carousel"
                                                        ? "切换为双列网格"
                                                        : "切换为横向卡片"
                                                    : effectiveOverviewMode ===
                                                        "cards"
                                                      ? "切换为紧凑列表"
                                                      : "切换为卡片预览"
                                            }
                                            tooltip={
                                                compact
                                                    ? effectiveOverviewMode ===
                                                      "carousel"
                                                        ? "双列网格"
                                                        : "横向卡片"
                                                    : effectiveOverviewMode ===
                                                        "cards"
                                                      ? "紧凑列表"
                                                      : "卡片预览"
                                            }
                                            variant="ghost"
                                            onClick={toggleOverviewViewMode}
                                        />
                                    )}
                                    <IconButton
                                        icon={
                                            <Icon icon={MagnifyingGlassIcon} />
                                        }
                                        label="快捷命令"
                                        tooltip="快捷命令"
                                        variant="ghost"
                                        onClick={() => setPaletteOpen(true)}
                                    />
                                    {recentApps.length > 0 && (
                                        <IconButton
                                            icon={<Icon icon={TrashIcon} />}
                                            label="全部关闭"
                                            tooltip="全部关闭"
                                            variant="ghost"
                                            isLoading={closingAll}
                                            onClick={() =>
                                                void handleCloseAll()
                                            }
                                        />
                                    )}
                                </HStack>
                            }
                        />
                        {showOverviewFilters && (
                            <HStack
                                data-overview-controls=""
                                paddingInline={compact ? 3 : 5}
                                paddingBlock={2}
                                gap={2}
                                wrap="wrap"
                                align="center"
                                justify="between"
                            >
                                <TextInput
                                    type="search"
                                    label="搜索后台应用"
                                    isLabelHidden
                                    size="sm"
                                    placeholder="搜索后台应用…"
                                    startIcon="search"
                                    hasClear
                                    width={compact ? "100%" : 260}
                                    value={overviewQuery}
                                    onChange={setOverviewQuery}
                                />
                                <ToggleButtonGroup
                                    label="筛选后台应用"
                                    value={overviewFilter}
                                    onChange={(value) =>
                                        setOverviewFilter(
                                            (value ?? "all") as OverviewFilter,
                                        )
                                    }
                                >
                                    <HStack gap={1} wrap="wrap">
                                        <ToggleButton
                                            value="all"
                                            size="sm"
                                            label={`全部 (${filterCounts.all})`}
                                        />
                                        {filterCounts.split > 0 && (
                                            <ToggleButton
                                                value="split"
                                                size="sm"
                                                label={`分屏中 (${filterCounts.split})`}
                                            />
                                        )}
                                        {filterCounts.running > 0 && (
                                            <ToggleButton
                                                value="running"
                                                size="sm"
                                                label={`运行中 (${filterCounts.running})`}
                                            />
                                        )}
                                        {filterCounts.failed > 0 && (
                                            <ToggleButton
                                                value="failed"
                                                size="sm"
                                                label={`异常 (${filterCounts.failed})`}
                                            />
                                        )}
                                    </HStack>
                                </ToggleButtonGroup>
                            </HStack>
                        )}
                        <VStack
                            ref={overviewGridRef}
                            padding={compact ? 3 : 5}
                            isScrollable
                            style={{
                                flex: 1,
                                minHeight: 0,
                                paddingBlockEnd:
                                    "max(var(--spacing-5), var(--safe-area-bottom, env(safe-area-inset-bottom, 0px)))",
                            }}
                        >
                            {recentApps.length === 0 ? (
                                <Center height="100%" padding={6}>
                                    <EmptyState
                                        icon={
                                            <Icon
                                                icon={RectangleStackIcon}
                                                size="lg"
                                            />
                                        }
                                        title="暂无后台应用"
                                        description="打开的应用会在这里展示实时预览。"
                                        actions={
                                            <Button
                                                label="返回桌面"
                                                variant="primary"
                                                onClick={() =>
                                                    void execute("home")
                                                }
                                            />
                                        }
                                    />
                                </Center>
                            ) : filteredRecentApps.length === 0 ? (
                                <Center height="100%" padding={6}>
                                    <EmptyState
                                        icon={
                                            <Icon
                                                icon={MagnifyingGlassIcon}
                                                size="lg"
                                            />
                                        }
                                        title="没有匹配的后台应用"
                                        actions={
                                            <Button
                                                label="重置筛选"
                                                variant="secondary"
                                                size="sm"
                                                onClick={() => {
                                                    setOverviewQuery("");
                                                    setOverviewFilter("all");
                                                }}
                                            />
                                        }
                                    />
                                </Center>
                            ) : effectiveOverviewMode === "list" ? (
                                <Card padding={2} elevation="low" width="100%">
                                    <List
                                        aria-label="后台应用列表"
                                        density="compact"
                                        hasDividers
                                        edge="flush"
                                    >
                                        {filteredRecentApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <ListItem
                                                    key={app.id}
                                                    data-overview-card={app.id}
                                                    label={app.name}
                                                    description={
                                                        meta.label ?? "运行中"
                                                    }
                                                    startContent={
                                                        <AppArtwork
                                                            app={app}
                                                            size={24}
                                                        />
                                                    }
                                                    onClick={() =>
                                                        void execute(
                                                            "restore",
                                                            { appId: app.id },
                                                        )
                                                    }
                                                    endContent={
                                                        <HStack
                                                            gap={1}
                                                            align="center"
                                                        >
                                                            {wide &&
                                                                snapshot
                                                                    .capabilities
                                                                    .splitView && (
                                                                    <IconButton
                                                                        icon={
                                                                            <Icon
                                                                                icon="viewColumns"
                                                                                size="sm"
                                                                            />
                                                                        }
                                                                        label={`分屏打开${app.name}`}
                                                                        tooltip="一键分屏"
                                                                        variant="ghost"
                                                                        size="sm"
                                                                        onClick={(
                                                                            event,
                                                                        ) => {
                                                                            event.stopPropagation();
                                                                            void runSteps(
                                                                                overviewSplitPlan(
                                                                                    workspace,
                                                                                    app.id,
                                                                                ),
                                                                            );
                                                                        }}
                                                                    />
                                                                )}
                                                            <IconButton
                                                                icon={
                                                                    <Icon
                                                                        icon="close"
                                                                        size="sm"
                                                                    />
                                                                }
                                                                label={`关闭${app.name}`}
                                                                tooltip={`关闭${app.name}`}
                                                                variant="ghost"
                                                                size="sm"
                                                                onClick={(
                                                                    event,
                                                                ) => {
                                                                    event.stopPropagation();
                                                                    void execute(
                                                                        "close",
                                                                        {
                                                                            appId: app.id,
                                                                        },
                                                                    );
                                                                }}
                                                            />
                                                        </HStack>
                                                    }
                                                />
                                            );
                                        })}
                                    </List>
                                </Card>
                            ) : effectiveOverviewMode === "carousel" ? (
                                <Center axis="vertical" height="100%">
                                    <Carousel
                                        gap={3}
                                        padding={2}
                                        hasSnap={snapPaging}
                                        hasButtons={false}
                                        hasEdgeFade={false}
                                        aria-label="后台应用卡片"
                                    >
                                        {filteredRecentApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <OverviewCard
                                                    key={app.id}
                                                    app={app}
                                                    execute={execute}
                                                    compact={compact}
                                                    tall
                                                    preview={previews[app.id]}
                                                    statusLabel={meta.label}
                                                    statusVariant={meta.variant}
                                                    reduceMotion={
                                                        preferences.reduceMotion
                                                    }
                                                />
                                            );
                                        })}
                                    </Carousel>
                                </Center>
                            ) : (
                                <Center
                                    axis="both"
                                    width="100%"
                                    style={{
                                        flex: "1 0 auto",
                                        minHeight: "100%",
                                    }}
                                >
                                    <Grid
                                        columns={
                                            compact
                                                ? { minWidth: 156, max: 2 }
                                                : filteredRecentApps.length ===
                                                    1
                                                  ? { minWidth: 320, max: 1 }
                                                  : filteredRecentApps.length ===
                                                      2
                                                    ? { minWidth: 420, max: 2 }
                                                    : { minWidth: 360, max: 3 }
                                        }
                                        gap={compact ? 2 : 5}
                                        width="100%"
                                        style={{
                                            maxWidth: compact
                                                ? undefined
                                                : filteredRecentApps.length ===
                                                    1
                                                  ? 720
                                                  : filteredRecentApps.length ===
                                                      2
                                                    ? 1180
                                                    : 1320,
                                        }}
                                    >
                                        {filteredRecentApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <OverviewCard
                                                    key={app.id}
                                                    app={app}
                                                    execute={execute}
                                                    compact={compact}
                                                    preview={previews[app.id]}
                                                    statusLabel={meta.label}
                                                    statusVariant={meta.variant}
                                                    reduceMotion={
                                                        preferences.reduceMotion
                                                    }
                                                />
                                            );
                                        })}
                                    </Grid>
                                </Center>
                            )}
                        </VStack>
                    </VStack>
                </VStack>
            ) : (
                <Panes
                    key={panes.join("|")}
                    {...{
                        ...props,
                        width,
                        wide,
                        panes,
                        activePane,
                    }}
                />
            )}
            <CommandPaletteModal
                isOpen={paletteOpen}
                onOpenChange={setPaletteOpen}
                snapshot={snapshot}
                wide={wide}
                activePane={activePane}
                onSelectAction={handlePaletteAction}
            />
            <AlertDialog
                isOpen={logoutOpen}
                onOpenChange={setLogoutOpen}
                title="确认退出登录？"
                description={
                    snapshot.user
                        ? `将断开与 ${formatServerHost(snapshot.user.url)}（${snapshot.user.username}）的连接并返回登录页。`
                        : "将断开当前工作区连接并返回登录页。"
                }
                cancelLabel="取消"
                actionLabel="退出登录"
                actionVariant="destructive"
                isActionLoading={loggingOut}
                onAction={async () => {
                    setLoggingOut(true);
                    try {
                        const ok = await execute("logout");
                        if (ok) setLogoutOpen(false);
                    } finally {
                        setLoggingOut(false);
                    }
                }}
            />
        </VStack>
    );
}

export function visiblePanes(
    workspace: HostSnapshot["workspace"],
    wide: boolean,
) {
    if (workspace.mode !== "apps") return [];
    if (wide || workspace.panes.length !== 2) return workspace.panes;
    return [
        workspace.panes.find((id) => id === workspace.recent[0]) ??
            workspace.panes.find(Boolean) ??
            null,
    ];
}

function Panes({
    snapshot,
    execute,
    errors,
    retry,
    toolbars,
    activate,
    width,
    wide,
    panes,
    activePane,
}: ShellProps & {
    width: number;
    wide: boolean;
    panes: (string | null)[];
    activePane: string | null;
}) {
    const drag = useRef<DividerDrag | null>(null);
    const [preview, setPreview] = useState<DividerDrag["preview"]>();
    const { ratio } = snapshot.workspace;
    const isSplit = panes.length === 2;
    const frames = splitFrames(
        width,
        preview?.ratio ?? ratio,
        preview?.collapse,
    );
    const available = width - tokens.shell.divider;
    const feedback = preview
        ? splitRatioPercentages(preview.ratio, preview.collapse)
        : null;
    const separator = (
        <ResizeHandle
            label="调整分屏比例"
            hasDivider
            pillPlacement="center"
            onKeyDownCapture={(event) => {
                const edge =
                    event.key === "ArrowLeft" && ratio <= 1 / 3
                        ? "left"
                        : event.key === "ArrowRight" && ratio >= 2 / 3
                          ? "right"
                          : undefined;
                if (edge) {
                    event.preventDefault();
                    event.stopPropagation();
                    execute("collapse", { edge });
                }
            }}
            resizable={{
                _isResizableProps: true,
                _size: frames.panes[0].width,
                _minSizePx: available / 3,
                _maxSizePx: (2 * available) / 3,
                _snaps: [available / 3, available / 2, (2 * available) / 3],
                _collapsible: false,
                _isCollapsed: false,
                _collapsedSize: 0,
                _onResizeStart: () => {
                    drag.current = beginDividerDrag(ratio, width);
                },
                _onResizeMove: (delta) => {
                    if (drag.current) {
                        drag.current = moveDividerDrag(drag.current, delta);
                        setPreview(drag.current.preview);
                    }
                },
                _onResizeCancel: () => {
                    drag.current = null;
                    setPreview(undefined);
                },
                _onResizeEnd: () => {
                    const end = drag.current?.preview;
                    drag.current = null;
                    setPreview(undefined);
                    if (end?.collapse)
                        execute("collapse", { edge: end.collapse });
                    else if (end) execute("resize", { ratio: end.ratio });
                },
            }}
        />
    );
    return (
        <HStack
            gap={0}
            width="100%"
            height="100%"
            style={{ position: "relative" }}
        >
            {panes.map((id, index) => {
                const app = snapshot.apps.find((entry) => entry.id === id);
                const isActive = Boolean(app && app.id === activePane);
                return (
                    <Fragment key={id ?? "launcher"}>
                        {index === 1 && (
                            <HStack
                                width={frames.divider.width}
                                height="100%"
                                justify="center"
                                style={{ flexShrink: 0 }}
                            >
                                {separator}
                            </HStack>
                        )}
                        <VStack
                            width={isSplit ? frames.panes[index].width : "100%"}
                            height="100%"
                            gap={0}
                            className="skynet-pane-enter"
                            data-pane-id={app?.id ?? "empty"}
                            data-pane-active={String(isActive)}
                            onPointerDownCapture={() => {
                                if (isSplit && app && !isActive) {
                                    void execute("restore", { appId: app.id });
                                }
                            }}
                            style={{
                                minWidth: 0,
                                overflow: "hidden",
                                flexShrink: 0,
                            }}
                        >
                            {app ? (
                                <>
                                    <PanelToolbar
                                        {...{
                                            app,
                                            index,
                                            wide,
                                            width,
                                            execute,
                                            activate,
                                            isSplit,
                                            isActive,
                                        }}
                                        recentCount={
                                            snapshot.workspace.recent.length
                                        }
                                        toolbar={toolbars[app.id]}
                                    />
                                    <VStack
                                        data-app-slot={app.id}
                                        style={{
                                            flex: 1,
                                            minHeight: 0,
                                            marginBlockEnd:
                                                "var(--safe-area-bottom, env(safe-area-inset-bottom, 0px))",
                                        }}
                                    >
                                        {errors[app.id] && (
                                            <Center height="100%" padding={6}>
                                                <EmptyState
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                ExclamationTriangleIcon
                                                            }
                                                            size="lg"
                                                        />
                                                    }
                                                    title={errors[app.id]}
                                                    description="子应用界面遇到异常，重新载入不会中断正在运行的任务。"
                                                    actions={
                                                        <Button
                                                            label="重新载入界面"
                                                            variant="primary"
                                                            onClick={() =>
                                                                retry(app.id)
                                                            }
                                                        />
                                                    }
                                                />
                                            </Center>
                                        )}
                                    </VStack>
                                </>
                            ) : (
                                <VStack height="100%" gap={0}>
                                    <Toolbar
                                        label="分屏选择工具栏"
                                        dividers={["bottom"]}
                                        style={{
                                            paddingBlockStart:
                                                "var(--safe-area-top, env(safe-area-inset-top, 0px))",
                                            paddingInlineStart:
                                                index === 0
                                                    ? "var(--safe-area-left, env(safe-area-inset-left, 0px))"
                                                    : undefined,
                                            paddingInlineEnd:
                                                !isSplit || index === 1
                                                    ? "var(--safe-area-right, env(safe-area-inset-right, 0px))"
                                                    : undefined,
                                        }}
                                        startContent={
                                            <HStack
                                                align="center"
                                                gap={2}
                                                style={{
                                                    paddingInlineStart:
                                                        index === 0
                                                            ? "var(--window-controls-end, 0px)"
                                                            : undefined,
                                                }}
                                            >
                                                <Text
                                                    weight="semibold"
                                                    maxLines={1}
                                                >
                                                    选择并排应用
                                                </Text>
                                            </HStack>
                                        }
                                        endContent={
                                            <Button
                                                label="取消分屏"
                                                variant="ghost"
                                                icon={<Icon icon="close" />}
                                                onClick={() =>
                                                    void execute("collapse", {
                                                        edge:
                                                            index === 0
                                                                ? "left"
                                                                : "right",
                                                    })
                                                }
                                            />
                                        }
                                    />
                                    <VStack style={{ flex: 1, minHeight: 0 }}>
                                        <Launchers
                                            snapshot={snapshot}
                                            execute={execute}
                                            embedded
                                        />
                                    </VStack>
                                </VStack>
                            )}
                        </VStack>
                    </Fragment>
                );
            })}
            {isSplit && feedback && (
                <Card
                    padding={1.5}
                    elevation="med"
                    role="status"
                    data-workspace-overlay="split-preview"
                    style={{
                        position: "absolute",
                        left: Math.max(
                            88,
                            Math.min(
                                Math.max(88, width - 88),
                                frames.divider.left + frames.divider.width / 2,
                            ),
                        ),
                        top: "50%",
                        transform: "translate(-50%, -50%)",
                        pointerEvents: "none",
                        zIndex: 20,
                    }}
                >
                    <Badge
                        variant={feedback.collapsing ? "warning" : "neutral"}
                        label={feedback.label}
                    />
                </Card>
            )}
        </HStack>
    );
}
