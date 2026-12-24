import {
    Fragment,
    useCallback,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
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
import {
    useAnimator,
    useHotkeys,
    useMediaQuery,
    usePanGesture,
} from "@astryxdesign/core/hooks";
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
import { LiquidGlass } from "@skynet/ui";
import { CommandPaletteModal } from "./CommandPaletteModal";
import { AppArtwork, Launchers } from "./Launchers";
import {
    beginDividerDrag,
    gripPlacement,
    moveDividerDrag,
    rubberband,
    splitFrames,
    type DividerDrag,
    type Placement,
} from "./geometry";
import { layoutTierForWidth } from "./launcherLayout";
import {
    activePaneId,
    defaultOverviewViewMode,
    filterAndSortOverviewApps,
    formatServerHost,
    isOverviewSplitApp,
    overviewDismissDurationMs,
    overviewFilterCounts,
    overviewSplitPlan,
    splitRatioPercentages,
    type CommandStep,
    type OverviewFilter,
    type OverviewViewMode,
    type PaletteAction,
} from "./presentation";
import { useOverviewMotion } from "./useOverviewMotion";
import { wallpaperBackgroundStyle } from "./wallpaper";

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
    appIcons?: Record<string, string>;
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
    tooltip = label,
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
        tooltip={tooltip}
        variant="ghost"
        onClick={click}
    />
);

const OVERVIEW_PAGE_SIZE = 24;

function projectMomentum(velocityPxPerSec: number, decelerationRate = 0.99) {
    return (
        ((velocityPxPerSec / 1000) * decelerationRate) / (1 - decelerationRate)
    );
}

function OverviewCard({
    app,
    iconUrl,
    execute,
    compact,
    mode,
    tall,
    preview,
    statusLabel,
    statusVariant,
    reduceMotion,
}: {
    app: AppSummary;
    iconUrl?: string;
    execute: Execute;
    compact: boolean;
    mode: OverviewViewMode;
    tall?: boolean;
    preview?: string;
    statusLabel?: string;
    statusVariant?: "info" | "success" | "warning" | "error" | "neutral";
    reduceMotion: boolean;
}) {
    const innerRef = useRef<HTMLDivElement>(null);
    const emptyPanRef = useRef<HTMLDivElement>(null);
    const coarsePointer = useMediaQuery("(pointer: coarse)");
    const allowSwipeDismiss = mode !== "grid" || !coarsePointer;
    const animator = useAnimator(innerRef);
    const suppressClick = useRef(false);
    const ignorePan = useRef(false);
    const panStartY = useRef(0);
    const dismissToken = useRef(0);
    const dismissing = useRef(false);
    const exitAnimRef = useRef<Animation | null>(null);

    const cancelExitAnimation = useCallback(() => {
        const anim = exitAnimRef.current;
        if (!anim) return;
        exitAnimRef.current = null;
        const node = innerRef.current;
        let live: { y: number; opacity: number } | null = null;
        if (node) {
            const style = getComputedStyle(node);
            const opacity = Number.parseFloat(style.opacity);
            let y = 0;
            if (style.translate && style.translate !== "none") {
                const parts = style.translate.trim().split(/\s+/);
                const parsed = Number.parseFloat(parts[1] ?? "0");
                if (Number.isFinite(parsed)) y = parsed;
            }
            live = { y, opacity: Number.isFinite(opacity) ? opacity : 1 };
        }
        anim.cancel();
        if (live) {
            animator.set(live);
        }
    }, [animator]);

    useEffect(
        () => () => {
            exitAnimRef.current?.cancel();
            exitAnimRef.current = null;
        },
        [],
    );

    const commitDismiss = useCallback(
        (velocityY = 0) => {
            if (dismissing.current) return;
            dismissing.current = true;
            const token = ++dismissToken.current;
            const finishClose = () => {
                if (dismissToken.current !== token) return;
                const rollback = () => {
                    if (dismissToken.current !== token) return;
                    dismissing.current = false;
                    cancelExitAnimation();
                    void animator.animate({ y: 0, opacity: 1 });
                };
                void execute("close", { appId: app.id })
                    .then((ok) => {
                        if (!ok) rollback();
                    })
                    .catch(rollback);
            };
            const node = innerRef.current;
            if (
                reduceMotion ||
                matchMedia("(prefers-reduced-motion: reduce)").matches ||
                !node ||
                typeof node.animate !== "function"
            ) {
                finishClose();
                return;
            }
            const current = animator.get();
            animator.stop();
            const cardHeight = Math.max(
                180,
                node.getBoundingClientRect().height || 240,
            );
            const endY = -(cardHeight + 48);
            const duration = overviewDismissDurationMs(
                endY - current.y,
                velocityY,
            );
            const animation = node.animate(
                [
                    {
                        translate: `0px ${current.y}px`,
                        opacity: current.opacity,
                    },
                    {
                        translate: `0px ${endY}px`,
                        opacity: 0,
                    },
                ],
                {
                    duration,
                    easing:
                        velocityY < -200
                            ? "cubic-bezier(0.16, 1, 0.3, 1)"
                            : "cubic-bezier(0.22, 1, 0.36, 1)",
                    fill: "forwards",
                },
            );
            exitAnimRef.current = animation;
            void animation.finished
                .then(() => {
                    finishClose();
                })
                .catch(() => {
                    // Interrupted by grabbing the card back mid-exit or unmount.
                });
        },
        [animator, app.id, cancelExitAnimation, execute, reduceMotion],
    );

    usePanGesture(allowSwipeDismiss ? innerRef : emptyPanRef, {
        axis: "y",
        onPan: ({ state, translation, velocity }) => {
            if (ignorePan.current) {
                if (state === "ended" || state === "cancelled") {
                    ignorePan.current = false;
                }
                return;
            }
            if (state === "began") {
                // Interruptible: grabbing a dismissing or snapping card mid-flight cancels close.
                if (dismissing.current) {
                    dismissing.current = false;
                    dismissToken.current += 1;
                    cancelExitAnimation();
                }
                animator.stop();
                panStartY.current = animator.get().y;
                suppressClick.current = true;
            }
            const rawY = panStartY.current + translation.y;
            if (state === "began" || state === "changed") {
                const displayY = rawY > 0 ? rubberband(rawY, 160) : rawY;
                const progress =
                    displayY < 0 ? Math.min(1, Math.abs(displayY) / 180) : 0;
                animator.set({ y: displayY, opacity: 1 - progress * 0.55 });
                return;
            }
            const cardHeight = Math.max(
                180,
                innerRef.current?.getBoundingClientRect().height ?? 240,
            );
            const distanceThreshold = Math.min(cardHeight * 0.32, 84);
            const projectedY = rawY + projectMomentum(velocity.y);
            const shouldDismiss =
                state === "ended" &&
                (rawY <= -distanceThreshold ||
                    projectedY <= -cardHeight * 0.5 ||
                    (rawY < -20 && velocity.y < -450));
            if (shouldDismiss) {
                commitDismiss(velocity.y);
            } else {
                void animator.animate(
                    { y: 0, opacity: 1 },
                    { velocity: { y: velocity.y } },
                );
            }
            window.setTimeout(() => {
                suppressClick.current = false;
            }, 0);
        },
    });

    const visibleBadgeLabel =
        compact && mode === "grid" && statusLabel === "最近"
            ? undefined
            : statusLabel;

    return (
        <VStack
            data-overview-card={app.id}
            width={
                tall
                    ? "min(20rem, 84vw)"
                    : mode === "cards"
                      ? "min(25rem, 100%)"
                      : "100%"
            }
            style={{ flexShrink: 0 }}
        >
            <VStack data-overview-motion="" width="100%">
                <VStack
                    ref={innerRef}
                    width="100%"
                    onPointerDownCapture={(event) => {
                        const target = event.target as Element | null;
                        ignorePan.current =
                            !allowSwipeDismiss ||
                            Boolean(target?.closest("[data-overview-close]"));
                        suppressClick.current = false;
                    }}
                    onDragStart={(event) => event.preventDefault()}
                    style={
                        allowSwipeDismiss ? undefined : { touchAction: "pan-y" }
                    }
                >
                    <ClickableCard
                        label={`打开${app.name}`}
                        padding={0}
                        elevation="med"
                        width="100%"
                        onClick={() => {
                            if (suppressClick.current || dismissing.current)
                                return;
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
                                    <AppArtwork
                                        app={app}
                                        iconUrl={iconUrl}
                                        size={24}
                                    />
                                    <Text
                                        weight="semibold"
                                        size="sm"
                                        maxLines={1}
                                    >
                                        {app.name}
                                    </Text>
                                </HStack>
                                {visibleBadgeLabel && (
                                    <Badge
                                        variant={statusVariant ?? "info"}
                                        label={visibleBadgeLabel}
                                        style={{ flexShrink: 0 }}
                                    />
                                )}
                                <IconButton
                                    data-overview-close=""
                                    icon={<Icon icon="close" size="sm" />}
                                    label={`关闭${app.name}`}
                                    tooltip={`关闭${app.name}`}
                                    variant="ghost"
                                    size="sm"
                                    style={{ flexShrink: 0 }}
                                    onClick={(event) => {
                                        event.stopPropagation();
                                        commitDismiss(0);
                                    }}
                                />
                            </HStack>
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
                                                <AppArtwork
                                                    app={app}
                                                    iconUrl={iconUrl}
                                                    size={60}
                                                />
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    maxLines={1}
                                                >
                                                    {app.status === "failed"
                                                        ? "运行异常"
                                                        : statusLabel ||
                                                          "运行中"}
                                                </Text>
                                            </VStack>
                                        </Center>
                                    </Section>
                                )}
                            </AspectRatio>
                        </VStack>
                    </ClickableCard>
                </VStack>
            </VStack>
        </VStack>
    );
}

function PlacementControl({
    app,
    width,
    side,
    execute,
    onPreviewChange,
}: {
    app: AppSummary;
    width: number;
    side: number;
    execute: Execute;
    onPreviewChange?: (edge: Placement | undefined) => void;
}) {
    const ref = useRef<HTMLButtonElement>(null);
    const animator = useAnimator(ref);
    const start = useRef(0);
    const moved = useRef(false);
    const latestEdge = useRef<Placement | undefined>(undefined);
    const [preview, setPreview] = useState<Placement>();
    const place = (edge: Placement) =>
        execute("split", { appId: app.id, edge });
    useEffect(() => () => onPreviewChange?.(undefined), [onPreviewChange]);
    usePanGesture(ref, {
        axis: "x",
        onPan: ({ state, translation }) => {
            if (state === "began") {
                const node = ref.current;
                if (!node) return;
                const rect = node.getBoundingClientRect();
                start.current = rect.left + rect.width / 2;
                moved.current = true;
            }
            const edge = gripPlacement(
                start.current + translation.x,
                translation.x,
                width,
            );
            latestEdge.current = edge;
            if (state === "began" || state === "changed") {
                animator.set({ x: rubberband(translation.x, 12) });
                setPreview(edge);
                onPreviewChange?.(edge);
            }
            if (state === "ended" || state === "cancelled") {
                const committed = latestEdge.current;
                latestEdge.current = undefined;
                void animator.animate({ x: 0 });
                setPreview(undefined);
                onPreviewChange?.(undefined);
                if (state === "ended" && committed) place(committed);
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
    showOverview,
    recentCount,
    onPlacementPreview,
}: Pick<ShellProps, "activate" | "execute"> & {
    app: AppSummary;
    toolbar?: PaneToolbar;
    wide: boolean;
    index: number;
    width: number;
    isSplit: boolean;
    isActive: boolean;
    showOverview: boolean;
    recentCount: number;
    onPlacementPreview?: (edge: Placement | undefined) => void;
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
                    onPreviewChange={onPlacementPreview}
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
                "收起此面板（保留后台运行）",
            ),
            menu: {
                label: "收起此面板",
                description: "退出分屏并保留在后台运行",
                onClick: collapse,
            },
        });
    }
    if (showOverview) {
        endActions.push({
            id: "overview",
            control: (
                <IconButton
                    icon={<Icon icon={RectangleStackIcon} />}
                    label="后台应用"
                    tooltip={
                        recentCount > 1
                            ? `后台应用（${recentCount.toLocaleString("zh-CN")} 个）`
                            : "后台应用"
                    }
                    variant="ghost"
                    onClick={overview}
                />
            ),
            menu: { label: "后台应用", onClick: overview },
        });
    }
    endActions.push({
        id: "close",
        control: control(`关闭${app.name}`, "close", close),
        menu: {
            label: `关闭${app.name}`,
            description: "退出并关闭应用",
            variant: "destructive" as const,
            onClick: close,
        },
    });

    return (
        <Toolbar
            label={`${app.name}工具栏`}
            className="skynet-pane-toolbar"
            data-pane-toolbar={app.id}
            data-single-row-toolbar=""
            data-split-pane={isSplit ? "true" : "false"}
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
            }}
            startContent={
                <HStack
                    align="center"
                    gap={2}
                    style={{
                        minWidth: 0,
                        paddingInlineStart:
                            index === 0
                                ? "var(--window-controls-end, 0px)"
                                : undefined,
                    }}
                >
                    <HStack
                        data-toolbar-capsule="start"
                        align="center"
                        gap={0.5}
                        style={{ flexShrink: 0 }}
                    >
                        {control("返回桌面", "chevronLeft", () =>
                            execute("home"),
                        )}
                        {startItems.map((item) => (
                            <Fragment key={item.id}>
                                {renderItemControl(item)}
                            </Fragment>
                        ))}
                    </HStack>
                    <HStack
                        align="center"
                        gap={1.5}
                        paddingInlineStart={0.5}
                        style={{ minWidth: 0 }}
                    >
                        {isSplit && isActive && (
                            <StatusDot
                                variant="accent"
                                label="当前活动面板"
                                style={{ backgroundColor: "var(--color-info)" }}
                            />
                        )}
                        <Text
                            maxLines={1}
                            weight={
                                !isSplit || isActive ? "semibold" : "medium"
                            }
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
            }
        />
    );
}

export function Workspace(props: ShellProps) {
    const { snapshot, execute, previews = {}, appIcons = {} } = props;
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
    const [overviewLimit, setOverviewLimit] = useState(OVERVIEW_PAGE_SIZE);
    const showToast = useToast();
    const snapPaging = useSnapPaging({ pages: "item" });
    const systemPrefersDark = useMediaQuery("(prefers-color-scheme: dark)");
    const effectiveDark =
        snapshot.preferences.appearance === "dark" ||
        (snapshot.preferences.appearance === "system" && systemPrefersDark);
    const systemReduceMotion = useMediaQuery(
        "(prefers-reduced-motion: reduce)",
    );
    const effectiveReduceMotion =
        snapshot.preferences.reduceMotion || systemReduceMotion;

    useLayoutEffect(() => {
        const element = container.current!;
        const measure = () => setWidth(element.clientWidth);
        const observer = new ResizeObserver(measure);
        measure();
        observer.observe(element);
        return () => observer.disconnect();
    }, []);
    const { workspace, preferences } = snapshot;
    const layoutTier = layoutTierForWidth(width);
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

    const visibleOverviewApps = useMemo(
        () => filteredRecentApps.slice(0, overviewLimit),
        [filteredRecentApps, overviewLimit],
    );
    const hasMoreOverviewApps =
        filteredRecentApps.length > visibleOverviewApps.length;

    useOverviewMotion(
        overviewGridRef,
        workspace.mode === "overview",
        effectiveReduceMotion,
        visibleOverviewApps.map((item) => item.id).join("|"),
        `${workspace.mode}\0${overviewQuery}\0${overviewFilter}\0${effectiveOverviewMode}\0${overviewLimit}\0${compact}`,
    );

    useEffect(() => {
        if (workspace.mode !== "overview") {
            setOverviewQuery("");
            setOverviewFilter("all");
            setOverviewModeOverride(null);
            setOverviewLimit(OVERVIEW_PAGE_SIZE);
        }
    }, [workspace.mode]);

    useEffect(() => {
        setOverviewLimit(OVERVIEW_PAGE_SIZE);
    }, [overviewQuery, overviewFilter, effectiveOverviewMode]);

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
    const [animateAppsEnter, setAnimateAppsEnter] = useState(false);
    const prevModeRef = useRef(workspace.mode);
    useLayoutEffect(() => {
        if (prevModeRef.current !== workspace.mode) {
            setAnimateDesktopEnter(workspace.mode === "desktop");
            setAnimateAppsEnter(workspace.mode === "apps");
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
                ...(workspace.mode === "apps"
                    ? undefined
                    : wallpaperBackgroundStyle(
                          preferences.wallpaper,
                          effectiveDark,
                      )),
            }}
        >
            {workspace.mode === "desktop" ? (
                <Launchers
                    snapshot={snapshot}
                    execute={execute}
                    appIcons={appIcons}
                    compact={compact}
                    layoutTier={layoutTier}
                    animateEnter={animateDesktopEnter}
                    onOpenPalette={() => setPaletteOpen(true)}
                    onRequestLogout={() => setLogoutOpen(true)}
                />
            ) : workspace.mode === "overview" ? (
                <VStack height="100%" gap={0} style={{ minHeight: 0 }}>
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
                            data-single-row-toolbar=""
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
                                        minWidth: 0,
                                        paddingInlineStart:
                                            "var(--window-controls-end, 0px)",
                                    }}
                                >
                                    <LiquidGlass style={{ flexShrink: 0 }}>
                                        {control(
                                            "返回桌面",
                                            "chevronLeft",
                                            () => execute("home"),
                                        )}
                                    </LiquidGlass>
                                    <Heading
                                        level={3}
                                        accessibilityLevel={1}
                                        maxLines={1}
                                    >
                                        后台应用
                                    </Heading>
                                    {recentApps.length > 0 && (
                                        <Badge
                                            variant="neutral"
                                            label={recentApps.length.toLocaleString(
                                                "zh-CN",
                                            )}
                                            style={{
                                                flexShrink: 0,
                                                fontVariantNumeric:
                                                    "tabular-nums",
                                            }}
                                        />
                                    )}
                                </HStack>
                            }
                            endContent={
                                <LiquidGlass>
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
                                        <MoreMenu
                                            label="更多操作"
                                            alignment="end"
                                            isDisabled={closingAll}
                                            items={[
                                                {
                                                    id: "close-all",
                                                    label: "关闭全部后台应用",
                                                    description: `退出当前 ${recentApps.length.toLocaleString("zh-CN")} 个运行中的应用`,
                                                    icon: (
                                                        <Icon
                                                            icon={TrashIcon}
                                                            size="sm"
                                                        />
                                                    ),
                                                    variant: "destructive",
                                                    onClick: () =>
                                                        void handleCloseAll(),
                                                },
                                            ]}
                                        />
                                    )}
                                </LiquidGlass>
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
                                style={{
                                    paddingInlineStart: compact
                                        ? "max(var(--spacing-3), var(--safe-area-left, env(safe-area-inset-left, 0px)))"
                                        : "max(var(--spacing-5), var(--safe-area-left, env(safe-area-inset-left, 0px)))",
                                    paddingInlineEnd: compact
                                        ? "max(var(--spacing-3), var(--safe-area-right, env(safe-area-inset-right, 0px)))"
                                        : "max(var(--spacing-5), var(--safe-area-right, env(safe-area-inset-right, 0px)))",
                                }}
                            >
                                <TextInput
                                    type="search"
                                    enterKeyHint="search"
                                    label="搜索后台应用"
                                    isLabelHidden
                                    size="sm"
                                    placeholder="搜索后台应用…"
                                    startIcon="search"
                                    hasClear
                                    width={
                                        compact ? "100%" : "min(16.25rem, 100%)"
                                    }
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
                                    <HStack
                                        gap={1}
                                        wrap="wrap"
                                        style={{
                                            fontVariantNumeric: "tabular-nums",
                                        }}
                                    >
                                        <ToggleButton
                                            value="all"
                                            size="sm"
                                            label={`全部 (${filterCounts.all.toLocaleString("zh-CN")})`}
                                        />
                                        {filterCounts.split > 0 && (
                                            <ToggleButton
                                                value="split"
                                                size="sm"
                                                label={`分屏中 (${filterCounts.split.toLocaleString("zh-CN")})`}
                                            />
                                        )}
                                        {filterCounts.running > 0 && (
                                            <ToggleButton
                                                value="running"
                                                size="sm"
                                                label={`运行中 (${filterCounts.running.toLocaleString("zh-CN")})`}
                                            />
                                        )}
                                        {filterCounts.failed > 0 && (
                                            <ToggleButton
                                                value="failed"
                                                size="sm"
                                                label={`异常 (${filterCounts.failed.toLocaleString("zh-CN")})`}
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
                                overscrollBehavior: "contain",
                                paddingInlineStart: compact
                                    ? "max(var(--spacing-3), var(--safe-area-left, env(safe-area-inset-left, 0px)))"
                                    : "max(var(--spacing-5), var(--safe-area-left, env(safe-area-inset-left, 0px)))",
                                paddingInlineEnd: compact
                                    ? "max(var(--spacing-3), var(--safe-area-right, env(safe-area-inset-right, 0px)))"
                                    : "max(var(--spacing-5), var(--safe-area-right, env(safe-area-inset-right, 0px)))",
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
                                <Card
                                    data-macos-group="true"
                                    padding={2}
                                    elevation="low"
                                    width="100%"
                                >
                                    <List
                                        aria-label="后台应用列表"
                                        density="compact"
                                        hasDividers
                                        edge="flush"
                                    >
                                        {visibleOverviewApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <ListItem
                                                    key={app.id}
                                                    label={app.name}
                                                    description={
                                                        meta.label ?? "运行中"
                                                    }
                                                    startContent={
                                                        <AppArtwork
                                                            app={app}
                                                            iconUrl={
                                                                appIcons[app.id]
                                                            }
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
                                        {visibleOverviewApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <OverviewCard
                                                    key={app.id}
                                                    app={app}
                                                    iconUrl={appIcons[app.id]}
                                                    execute={execute}
                                                    compact={compact}
                                                    mode="carousel"
                                                    tall
                                                    preview={previews[app.id]}
                                                    statusLabel={meta.label}
                                                    statusVariant={meta.variant}
                                                    reduceMotion={
                                                        effectiveReduceMotion
                                                    }
                                                />
                                            );
                                        })}
                                    </Carousel>
                                </Center>
                            ) : compact ? (
                                <Center
                                    axis="both"
                                    width="100%"
                                    style={{
                                        flex: "1 0 auto",
                                        minHeight: "100%",
                                    }}
                                >
                                    <Grid
                                        columns={{ minWidth: 156, max: 2 }}
                                        gap={2}
                                        width="100%"
                                    >
                                        {visibleOverviewApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <OverviewCard
                                                    key={app.id}
                                                    app={app}
                                                    iconUrl={appIcons[app.id]}
                                                    execute={execute}
                                                    compact={compact}
                                                    mode={effectiveOverviewMode}
                                                    preview={previews[app.id]}
                                                    statusLabel={meta.label}
                                                    statusVariant={meta.variant}
                                                    reduceMotion={
                                                        effectiveReduceMotion
                                                    }
                                                />
                                            );
                                        })}
                                    </Grid>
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
                                    <HStack
                                        wrap="wrap"
                                        justify="center"
                                        align="start"
                                        gap={5}
                                        width="100%"
                                        style={{ maxWidth: "80rem" }}
                                    >
                                        {visibleOverviewApps.map((app) => {
                                            const meta = statusMetaForApp(app);
                                            return (
                                                <OverviewCard
                                                    key={app.id}
                                                    app={app}
                                                    iconUrl={appIcons[app.id]}
                                                    execute={execute}
                                                    compact={compact}
                                                    mode={effectiveOverviewMode}
                                                    preview={previews[app.id]}
                                                    statusLabel={meta.label}
                                                    statusVariant={meta.variant}
                                                    reduceMotion={
                                                        effectiveReduceMotion
                                                    }
                                                />
                                            );
                                        })}
                                    </HStack>
                                </Center>
                            )}
                            {hasMoreOverviewApps && (
                                <Center paddingBlock={3}>
                                    <Button
                                        size="sm"
                                        variant="secondary"
                                        label={`显示更多（剩余 ${(filteredRecentApps.length - visibleOverviewApps.length).toLocaleString("zh-CN")} 个）`}
                                        onClick={() =>
                                            setOverviewLimit(
                                                (n) => n + OVERVIEW_PAGE_SIZE,
                                            )
                                        }
                                    />
                                </Center>
                            )}
                        </VStack>
                    </VStack>
                </VStack>
            ) : (
                <Panes
                    {...{
                        ...props,
                        width,
                        wide,
                        panes,
                        activePane,
                        animateEnter: animateAppsEnter,
                    }}
                />
            )}
            <CommandPaletteModal
                isOpen={paletteOpen}
                onOpenChange={setPaletteOpen}
                snapshot={snapshot}
                appIcons={appIcons}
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
                        ? formatServerHost(snapshot.user.url)
                            ? `将断开与 ${formatServerHost(snapshot.user.url)}（${snapshot.user.username}）的连接并返回登录页。`
                            : `将退出账号 ${snapshot.user.username} 并返回登录页。`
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
    appIcons,
    activate,
    width,
    wide,
    panes,
    activePane,
    animateEnter,
}: ShellProps & {
    width: number;
    wide: boolean;
    panes: (string | null)[];
    activePane: string | null;
    animateEnter: boolean;
}) {
    const drag = useRef<DividerDrag | null>(null);
    const previewFrame = useRef(0);
    const [preview, setPreview] = useState<DividerDrag["preview"]>();
    const [placementPreview, setPlacementPreview] = useState<
        Placement | undefined
    >(undefined);
    const { ratio } = snapshot.workspace;
    const isSplit = panes.length === 2;

    useEffect(() => {
        if (!isSplit) {
            drag.current = null;
            setPreview(undefined);
        }
    }, [isSplit]);

    useEffect(() => {
        if (!wide) {
            setPlacementPreview(undefined);
        }
    }, [wide]);

    useEffect(
        () => () => {
            if (previewFrame.current) {
                cancelAnimationFrame(previewFrame.current);
            }
        },
        [],
    );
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
                        if (!previewFrame.current) {
                            previewFrame.current = requestAnimationFrame(() => {
                                previewFrame.current = 0;
                                if (drag.current) {
                                    setPreview(drag.current.preview);
                                }
                            });
                        }
                    }
                },
                _onResizeCancel: () => {
                    if (previewFrame.current) {
                        cancelAnimationFrame(previewFrame.current);
                        previewFrame.current = 0;
                    }
                    drag.current = null;
                    setPreview(undefined);
                },
                _onResizeEnd: () => {
                    if (previewFrame.current) {
                        cancelAnimationFrame(previewFrame.current);
                        previewFrame.current = 0;
                    }
                    // L-115: commit the synchronously tracked latest preview even before next rAF.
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
                                data-split-divider=""
                                width={frames.divider.width}
                                height="100%"
                                justify="center"
                                style={{
                                    flexShrink: 0,
                                    transform: preview?.barrierOffset
                                        ? `translateX(${preview.barrierOffset}px)`
                                        : undefined,
                                }}
                            >
                                {separator}
                            </HStack>
                        )}
                        <VStack
                            width={isSplit ? frames.panes[index].width : "100%"}
                            height="100%"
                            gap={0}
                            className={
                                animateEnter ? "skynet-pane-enter" : undefined
                            }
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
                                opacity:
                                    isSplit &&
                                    preview?.barrier &&
                                    preview.barrierProgress &&
                                    ((preview.barrier.edge === "left" &&
                                        index === 0) ||
                                        (preview.barrier.edge === "right" &&
                                            index === 1))
                                        ? 1 - preview.barrierProgress * 0.35
                                        : undefined,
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
                                        showOverview={
                                            !isSplit ||
                                            index === 1 ||
                                            panes[1] === null
                                        }
                                        onPlacementPreview={setPlacementPreview}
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
                                            marginInlineStart:
                                                index === 0
                                                    ? "var(--safe-area-left, env(safe-area-inset-left, 0px))"
                                                    : undefined,
                                            marginInlineEnd:
                                                !isSplit || index === 1
                                                    ? "var(--safe-area-right, env(safe-area-inset-right, 0px))"
                                                    : undefined,
                                            marginBlockEnd:
                                                "var(--safe-area-bottom, env(safe-area-inset-bottom, 0px))",
                                        }}
                                    >
                                        {errors[app.id] && (
                                            <Center height="100%" padding={6}>
                                                <EmptyState
                                                    data-selectable="true"
                                                    style={{
                                                        width: "100%",
                                                        overflowWrap:
                                                            "anywhere",
                                                    }}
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
                                        className="skynet-pane-toolbar"
                                        data-single-row-toolbar=""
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
                                            <HStack
                                                data-toolbar-capsule="end"
                                                align="center"
                                                gap={0.5}
                                                style={{ flexShrink: 0 }}
                                            >
                                                <Button
                                                    label="取消分屏"
                                                    variant="ghost"
                                                    icon={<Icon icon="close" />}
                                                    onClick={() =>
                                                        void execute(
                                                            "collapse",
                                                            {
                                                                edge:
                                                                    index === 0
                                                                        ? "left"
                                                                        : "right",
                                                            },
                                                        )
                                                    }
                                                />
                                            </HStack>
                                        }
                                    />
                                    <VStack style={{ flex: 1, minHeight: 0 }}>
                                        <Launchers
                                            snapshot={snapshot}
                                            execute={execute}
                                            appIcons={appIcons}
                                            layoutTier={layoutTierForWidth(
                                                width,
                                            )}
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
                        left: 0,
                        top: "50%",
                        transform: `translate3d(${Math.max(
                            88,
                            Math.min(
                                Math.max(88, width - 88),
                                frames.divider.left +
                                    frames.divider.width / 2 +
                                    (preview?.barrierOffset ?? 0),
                            ),
                        )}px, -50%, 0) translateX(-50%)`,
                        pointerEvents: "none",
                        zIndex: 20,
                    }}
                >
                    <Badge
                        variant={feedback.collapsing ? "warning" : "info"}
                        label={feedback.label}
                        style={{ fontVariantNumeric: "tabular-nums" }}
                    />
                </Card>
            )}
            {placementPreview && (
                <Card
                    aria-hidden="true"
                    padding={3}
                    elevation="low"
                    data-workspace-overlay="placement-preview"
                    style={{
                        position: "absolute",
                        top: "var(--spacing-3)",
                        bottom: "var(--spacing-3)",
                        left:
                            placementPreview === "left"
                                ? "var(--spacing-3)"
                                : "calc(50% + var(--spacing-2))",
                        width: "calc(50% - var(--spacing-5))",
                        pointerEvents: "none",
                        zIndex: 18,
                    }}
                >
                    <Center axis="both" height="100%">
                        <Badge
                            variant="info"
                            label={
                                placementPreview === "left"
                                    ? "松手放到左侧"
                                    : "松手放到右侧"
                            }
                        />
                    </Center>
                </Card>
            )}
        </HStack>
    );
}
