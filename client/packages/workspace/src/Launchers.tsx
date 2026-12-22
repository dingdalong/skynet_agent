import {
    useEffect,
    useLayoutEffect,
    useRef,
    useState,
    type CSSProperties,
    type PointerEvent,
} from "react";
import {
    Avatar,
    Button,
    Card,
    DropdownMenu,
    Grid,
    HStack,
    Icon,
    IconButton,
    Kbd,
    Text,
    Toolbar,
    useToast,
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    ArrowRightStartOnRectangleIcon,
    Cog6ToothIcon,
    CubeIcon,
    MagnifyingGlassIcon,
    RectangleStackIcon,
} from "@heroicons/react/24/outline";
import type {
    AppSummary,
    HostSnapshot,
    Json,
    LayoutTier,
    WorkspaceCommandName,
} from "@skynet/contracts";
import { builtinAppArtworkSrc } from "../../tokens/artwork";
import {
    canAcceptDrop,
    commitLauncherMove,
    computeReleaseVelocity,
    createPresentDockSlots,
    DOCK_LIMITS,
    insertionBefore,
    launcherDragCenter,
    nextPreviewPlacement,
    previewPlacement,
    reconcileDockSlots,
    resolveTierDockSlots,
    settleCommittedPlacement,
    TIER_DOCK_HALF_GAP,
    TIER_GRID_COLUMNS,
    type Destination,
    type DockSlotPhase,
    type LauncherArea,
    type Placement,
    type PointerSample,
    type TierDockState,
} from "./launcherLayout";
import {
    attachDockLiquidGlass,
    type DockLiquidGlassHandle,
} from "./dockLiquidGlass";
import { formatServerHost } from "./presentation";
import { useLauncherMotion } from "./useLauncherMotion";
import { wallpaperArtworkSrc, wallpaperBackgroundStyle } from "./wallpaper";
import "./launcher.css";

const launcherIconSize = 60 as const;
const touchHoldDelayMs = 220;

export function AppArtwork({
    app,
    size = launcherIconSize,
}: {
    app: AppSummary;
    size?: 24 | 32 | 48 | 60;
}) {
    const artworkSrc = builtinAppArtworkSrc(app);
    if (artworkSrc) {
        return (
            <HStack
                as="span"
                width={size}
                height={size}
                align="center"
                justify="center"
                aria-hidden="true"
                data-app-artwork="tile"
                data-app-artwork-id={app.id}
            >
                <Avatar
                    src={artworkSrc}
                    name={app.name}
                    alt=""
                    size={size}
                    shape="square"
                    tooltip={false}
                />
            </HStack>
        );
    }
    return (
        <HStack
            as="span"
            width={size}
            height={size}
            align="center"
            justify="center"
            aria-hidden="true"
            data-app-artwork="fallback"
            data-app-artwork-id={app.id}
        >
            <Icon
                icon={CubeIcon}
                color="secondary"
                style={{ width: "56%", height: "56%" }}
            />
        </HStack>
    );
}

type Gesture = {
    app: AppSummary;
    pointer: number;
    startX: number;
    startY: number;
    x: number;
    y: number;
    centerAt: ReturnType<typeof launcherDragCenter>;
    active: boolean;
    armed: boolean;
    holdTimer?: number;
    samples: PointerSample[];
};

export function Launchers({
    snapshot,
    execute,
    embedded = false,
    compact = false,
    layoutTier = "wide",
    animateEnter = false,
    onOpenPalette,
    onRequestLogout,
}: {
    snapshot: HostSnapshot;
    execute: (
        name: WorkspaceCommandName,
        input?: Record<string, Json>,
    ) => Promise<boolean>;
    embedded?: boolean;
    compact?: boolean;
    layoutTier?: LayoutTier;
    animateEnter?: boolean;
    onOpenPalette?: () => void;
    onRequestLogout?: () => void;
}) {
    const { apps, workspace, preferences } = snapshot;
    const hasSettings = apps.some((entry) => entry.id === "settings");
    const showToast = useToast();
    const root = useRef<HTMLElement>(null);
    const dockRowRef = useRef<HTMLElement>(null);
    const previewRef = useRef<HTMLDivElement>(null);
    const liftedPosRef = useRef<{ x: number; y: number }>({ x: 0, y: 0 });
    const placementRef = useRef<Placement | null>(null);
    const gesture = useRef<Gesture | null>(null);
    const suppressClick = useRef(false);
    const prevTierRef = useRef<LayoutTier>(layoutTier);
    const [placement, setPlacementState] = useState<Placement | null>(null);
    const [liftedApp, setLiftedApp] = useState<AppSummary | null>(null);
    const [dockFullHover, setDockFullHover] = useState(false);
    const [notice, setNotice] = useState("");
    const pendingFocusAppIdRef = useRef<string | null>(null);

    const setPreviewPlacement = (next: Placement | null) => {
        const resolved = nextPreviewPlacement(placementRef.current, next);
        if (resolved === placementRef.current) return;
        placementRef.current = resolved;
        setPlacementState(resolved);
    };

    const setPendingPlacement = (pending: Placement) => {
        // Bypass value-equality dedup so `clearPendingPlacement` always matches `pending`
        // by reference and rolls back preview state if the host rejects or throws.
        placementRef.current = pending;
        setPlacementState(pending);
    };

    const clearPendingPlacement = (pending: Placement) => {
        const resolved = settleCommittedPlacement(
            placementRef.current,
            pending,
        );
        placementRef.current = resolved;
        setPlacementState(resolved);
    };

    const syncPreviewTransform = (x: number, y: number) => {
        liftedPosRef.current = { x, y };
        if (previewRef.current) {
            previewRef.current.style.transform = `translate3d(${x}px, ${y}px, 0) translate(-50%, -50%)`;
        }
    };

    const dockLimit = DOCK_LIMITS[layoutTier];
    const dockSlotHalfGap = TIER_DOCK_HALF_GAP[layoutTier];
    const gridColumns = TIER_GRID_COLUMNS[layoutTier];
    const tierLayout = workspace.layouts[layoutTier];

    const [dockState, setDockState] = useState<TierDockState>(() => ({
        tier: layoutTier,
        slots: createPresentDockSlots(tierLayout.dock),
    }));
    const tierSynced = dockState.tier === layoutTier;
    const activePlacement = tierSynced ? placement : null;
    const activeLiftedApp = tierSynced ? liftedApp : null;
    const activeDockFullHover = tierSynced ? dockFullHover : false;

    useLayoutEffect(() => {
        if (activeLiftedApp && previewRef.current) {
            const { x, y } = liftedPosRef.current;
            previewRef.current.style.transform = `translate3d(${x}px, ${y}px, 0) translate(-50%, -50%)`;
        }
    }, [activeLiftedApp]);

    const layout = activePlacement
        ? previewPlacement(
              tierLayout,
              activePlacement.id,
              activePlacement,
              dockLimit,
          )
        : tierLayout;
    const desktop = embedded
        ? [...tierLayout.desktop, ...tierLayout.dock]
        : layout.desktop;

    const systemPrefersDark = useMediaQuery("(prefers-color-scheme: dark)");
    const effectiveDark =
        preferences.appearance === "dark" ||
        (preferences.appearance === "system" && systemPrefersDark);
    const systemReduceMotion = useMediaQuery(
        "(prefers-reduced-motion: reduce)",
    );
    const reduceMotion = preferences.reduceMotion || systemReduceMotion;

    const dockSlots = resolveTierDockSlots(
        dockState,
        layoutTier,
        tierLayout.dock,
    );
    const dockKey = layout.dock.join("\0");
    const dockGlassRef = useRef<DockLiquidGlassHandle | null>(null);
    const wallpaperSrc = wallpaperArtworkSrc(
        preferences.wallpaper,
        effectiveDark,
    );

    useLayoutEffect(() => {
        if (embedded) return;
        const rootEl = root.current;
        const dockEl =
            dockRowRef.current?.querySelector<HTMLElement>(
                '[data-drop-area="dock"]',
            ) ?? null;
        if (!rootEl || !dockEl) return;
        const handle = attachDockLiquidGlass(
            rootEl,
            dockEl,
            wallpaperSrc,
            effectiveDark,
        );
        dockGlassRef.current = handle;
        return () => {
            dockGlassRef.current = null;
            handle.destroy();
        };
        // eslint-disable-next-line react-hooks/exhaustive-deps -- initial attachment; subsequent updates flow through update()
    }, [embedded]);

    useEffect(() => {
        dockGlassRef.current?.update(wallpaperSrc, effectiveDark);
    }, [wallpaperSrc, effectiveDark, layoutTier, dockKey]);

    useLayoutEffect(() => {
        const switchedTier = prevTierRef.current !== layoutTier;
        prevTierRef.current = layoutTier;
        if (switchedTier) {
            if (gesture.current?.holdTimer) {
                window.clearTimeout(gesture.current.holdTimer);
            }
            if (
                gesture.current &&
                root.current?.hasPointerCapture(gesture.current.pointer)
            ) {
                root.current.releasePointerCapture(gesture.current.pointer);
            }
            gesture.current = null;
            placementRef.current = null;
            setPlacementState(null);
            setLiftedApp(null);
            setDockFullHover(false);
            setDockState({
                tier: layoutTier,
                slots: createPresentDockSlots(tierLayout.dock),
            });
            return;
        }
        setDockState((previous) => ({
            tier: layoutTier,
            slots: reconcileDockSlots(
                previous.tier === layoutTier
                    ? previous.slots
                    : createPresentDockSlots(tierLayout.dock),
                layout.dock,
                reduceMotion,
            ),
        }));
        // eslint-disable-next-line react-hooks/exhaustive-deps -- dockKey captures layout.dock order/items
    }, [dockKey, layoutTier, reduceMotion]);

    const dockPhaseKey = dockSlots
        .map((slot) => `${slot.id}:${slot.phase}`)
        .join(",");

    useEffect(() => {
        const hasPendingFrame = dockSlots.some(
            (slot) =>
                slot.phase === "entering" || slot.phase === "leaving-hold",
        );
        if (!hasPendingFrame) return;
        let frame2 = 0;
        const frame1 = requestAnimationFrame(() => {
            frame2 = requestAnimationFrame(() => {
                setDockState((previous) =>
                    previous.tier !== layoutTier
                        ? previous
                        : {
                              tier: previous.tier,
                              slots: previous.slots.map((slot) =>
                                  slot.phase === "entering"
                                      ? { ...slot, phase: "opening" }
                                      : slot.phase === "leaving-hold"
                                        ? { ...slot, phase: "leaving" }
                                        : slot,
                              ),
                          },
                );
            });
        });
        return () => {
            cancelAnimationFrame(frame1);
            cancelAnimationFrame(frame2);
        };
        // eslint-disable-next-line react-hooks/exhaustive-deps -- dockPhaseKey captures every slot phase transition
    }, [dockPhaseKey, layoutTier]);

    useEffect(() => {
        const hasTransitioning = dockSlots.some(
            (slot) => slot.phase === "opening" || slot.phase === "leaving",
        );
        if (!hasTransitioning) return;
        const settle = () => {
            setDockState((previous) =>
                previous.tier !== layoutTier
                    ? previous
                    : {
                          tier: previous.tier,
                          slots: previous.slots
                              .filter((slot) => slot.phase !== "leaving")
                              .map((slot) =>
                                  slot.phase === "opening"
                                      ? { ...slot, phase: "present" }
                                      : slot,
                              ),
                      },
            );
        };
        if (reduceMotion) {
            settle();
            return;
        }
        const dockEl = dockRowRef.current;
        let settled = false;
        const finishSettle = () => {
            if (settled) return;
            settled = true;
            settle();
        };
        const onTransitionEnd = (event: TransitionEvent) => {
            if (
                event.propertyName === "width" &&
                event.target instanceof Element &&
                event.target.hasAttribute("data-dock-slot")
            ) {
                finishSettle();
            }
        };
        dockEl?.addEventListener("transitionend", onTransitionEnd);
        const timer = window.setTimeout(finishSettle, 320);
        return () => {
            dockEl?.removeEventListener("transitionend", onTransitionEnd);
            window.clearTimeout(timer);
        };
        // eslint-disable-next-line react-hooks/exhaustive-deps -- dockPhaseKey captures every slot phase transition
    }, [dockPhaseKey, layoutTier, reduceMotion]);

    useEffect(
        () => () => {
            if (gesture.current?.holdTimer) {
                window.clearTimeout(gesture.current.holdTimer);
            }
        },
        [],
    );

    const dockAnimatingGap = dockSlots.some((slot) => slot.phase !== "present");
    const landing = useLauncherMotion(
        root,
        reduceMotion,
        JSON.stringify([desktop, dockPhaseKey, activeLiftedApp?.id]),
        dockAnimatingGap,
        layoutTier,
    );
    const byId = new Map(apps.map((app) => [app.id, app]));
    const move = (id: string, destination: Destination) => {
        void commitLauncherMove({
            layout: tierLayout,
            id,
            destination,
            tier: layoutTier,
            dockLimit,
            setPending: setPendingPlacement,
            clearPending: clearPendingPlacement,
            execute,
        }).then((outcome) => {
            if (outcome === "noop") {
                setPreviewPlacement(null);
            } else if (outcome === "dock-full") {
                setPreviewPlacement(null);
                const message = `Dock 最多放置 ${dockLimit} 个应用`;
                setNotice(message);
                showToast({
                    type: "info",
                    body: message,
                    uniqueID: "dock-full",
                    autoHideDuration: 2400,
                });
            } else if (outcome === "committed") {
                const { area } = destination;
                const position =
                    previewPlacement(tierLayout, id, destination, dockLimit)[
                        area
                    ].indexOf(id) + 1;
                setNotice(
                    `${byId.get(id)?.name}，${area === "dock" ? "Dock" : "主屏幕"}第 ${position} 位`,
                );
            }
        });
    };
    const destinationAt = (
        id: string,
        x: number,
        y: number,
    ): Destination | null => {
        const element = document
            .elementFromPoint(x, y)
            ?.closest<HTMLElement>("[data-drop-area]");
        if (!element || !root.current?.contains(element)) return null;
        const area = element.dataset.dropArea as LauncherArea;
        const slots = Array.from(
            element.querySelectorAll<HTMLElement>("[data-launcher]"),
            (slot) => ({
                id: slot.dataset.launcher!,
                rect: slot.getBoundingClientRect(),
            }),
        );
        return { area, before: insertionBefore(slots, id, x, y) };
    };
    const activateGesture = (source: Gesture) => {
        if (source.active) return;
        if (source.holdTimer) {
            window.clearTimeout(source.holdTimer);
            source.holdTimer = undefined;
        }
        root.current?.setPointerCapture(source.pointer);
        suppressClick.current = true;
        source.active = true;
        const center = source.centerAt(source.x, source.y);
        syncPreviewTransform(center.x, center.y);
        setLiftedApp(source.app);
    };
    const follow = (event: PointerEvent<HTMLElement>) => {
        const source = gesture.current;
        if (!source || source.pointer !== event.pointerId) return;
        if (!source.active) {
            const moved = Math.hypot(
                event.clientX - source.startX,
                event.clientY - source.startY,
            );
            if (!source.armed) {
                // Touch gesture moved before hold armed: cancel drag so vertical scrolling wins.
                if (moved >= 8) {
                    if (source.holdTimer) {
                        window.clearTimeout(source.holdTimer);
                    }
                    gesture.current = null;
                }
                return;
            }
            if (moved < 8) return;
            source.x = event.clientX;
            source.y = event.clientY;
            activateGesture(source);
        }
        source.x = event.clientX;
        source.y = event.clientY;
        const center = source.centerAt(source.x, source.y);
        source.samples.push({
            x: center.x,
            y: center.y,
            t: event.timeStamp || performance.now(),
        });
        if (source.samples.length > 6) source.samples.shift();
        syncPreviewTransform(center.x, center.y);
        const target = destinationAt(source.app.id, source.x, source.y);
        if (
            target &&
            !canAcceptDrop(tierLayout, source.app.id, target.area, dockLimit)
        ) {
            setDockFullHover(true);
            setPreviewPlacement(null);
            return;
        }
        setDockFullHover(false);
        setPreviewPlacement(target ? { id: source.app.id, ...target } : null);
    };
    useEffect(() => {
        const node = root.current;
        if (!node) return;
        const onTouchMove = (event: TouchEvent) => {
            if (gesture.current?.active && event.cancelable) {
                event.preventDefault();
            }
        };
        node.addEventListener("touchmove", onTouchMove, { passive: false });
        return () => node.removeEventListener("touchmove", onTouchMove);
    }, []);
    const finish = (
        commit: boolean,
        x?: number,
        y?: number,
        releaseTime?: number,
    ) => {
        const source = gesture.current;
        if (!source) return;
        if (source.holdTimer) {
            window.clearTimeout(source.holdTimer);
            source.holdTimer = undefined;
        }
        gesture.current = null;
        if (!source.active) return;
        const pointerX = x ?? source.x;
        const pointerY = y ?? source.y;
        const id = source.app.id;
        const { vx, vy } = computeReleaseVelocity(
            source.samples,
            releaseTime ?? performance.now(),
        );
        landing.current = {
            id,
            ...source.centerAt(pointerX, pointerY),
            vx,
            vy,
        };
        setDockFullHover(false);
        const target = commit && destinationAt(id, pointerX, pointerY);
        if (target) move(id, target);
        else setPreviewPlacement(null);
        setLiftedApp(null);
        if (root.current?.hasPointerCapture(source.pointer))
            root.current.releasePointerCapture(source.pointer);
    };
    useLayoutEffect(() => {
        const targetId = pendingFocusAppIdRef.current;
        if (!targetId) return;
        pendingFocusAppIdRef.current = null;
        root.current
            ?.querySelector<HTMLButtonElement>(
                `[data-launcher="${CSS.escape(targetId)}"] [data-launcher-button]`,
            )
            ?.focus({ preventScroll: true });
    }, [tierLayout.desktop, tierLayout.dock]);

    const moveLauncherByKeyboard = (
        app: AppSummary,
        docked: boolean,
        key: "ArrowLeft" | "ArrowRight" | "ArrowUp" | "ArrowDown",
    ) => {
        const area: LauncherArea = docked ? "dock" : "desktop";
        const list = docked ? tierLayout.dock : tierLayout.desktop;
        const idx = list.indexOf(app.id);
        if (idx < 0) return;

        let destination: Destination | null = null;

        if (key === "ArrowLeft" || key === "ArrowRight") {
            const targetIdx = key === "ArrowLeft" ? idx - 1 : idx + 1;
            if (targetIdx < 0 || targetIdx >= list.length) return;
            const remaining = list.filter((entry) => entry !== app.id);
            const before =
                targetIdx < remaining.length ? remaining[targetIdx] : "";
            destination = { area, before };
        } else if (key === "ArrowDown" && !docked) {
            destination = { area: "dock", before: "" };
        } else if (key === "ArrowUp" && docked) {
            destination = { area: "desktop", before: "" };
        }

        if (!destination) return;
        pendingFocusAppIdRef.current = app.id;
        move(app.id, destination);
    };

    const launcher = (
        id: string,
        docked: boolean,
        slotPhase: DockSlotPhase = "present",
    ) => {
        const app = byId.get(id);
        if (!app) return null;
        const running = docked && workspace.recent.includes(id);
        const isLeaving =
            slotPhase === "leaving" || slotPhase === "leaving-hold";
        const isCollapsed = slotPhase === "entering" || slotPhase === "leaving";
        const size = launcherIconSize;
        return (
            <VStack
                key={id}
                data-launcher={isLeaving ? undefined : id}
                data-dock-slot={docked ? slotPhase : undefined}
                align="center"
                width={docked ? (isCollapsed ? 0 : size) : "100%"}
                style={
                    docked
                        ? {
                              flexShrink: 0,
                              minWidth: 0,
                              marginInline: isCollapsed
                                  ? 0
                                  : `${dockSlotHalfGap}px`,
                              pointerEvents: isLeaving ? "none" : undefined,
                          }
                        : { minWidth: 0 }
                }
            >
                <VStack
                    as={docked ? "div" : "label"}
                    align="center"
                    width={docked ? undefined : "100%"}
                    gap={docked ? 1 : 2}
                    style={{
                        minWidth: 0,
                        visibility:
                            activeLiftedApp?.id === id ||
                            isLeaving ||
                            slotPhase === "entering"
                                ? "hidden"
                                : undefined,
                    }}
                >
                    <Button
                        data-launcher-button={isLeaving ? undefined : ""}
                        label={app.name}
                        tooltip={docked ? app.name : undefined}
                        aria-description={
                            embedded
                                ? running
                                    ? "已打开"
                                    : undefined
                                : running
                                  ? "已打开，按 Alt 加方向键可调整位置"
                                  : "按 Alt 加方向键可调整位置"
                        }
                        variant="ghost"
                        elevation="low"
                        width={size}
                        isDisabled={embedded && workspace.panes.includes(id)}
                        style={{
                            height: size,
                            padding: 0,
                            touchAction: embedded
                                ? undefined
                                : docked
                                  ? "none"
                                  : "pan-y",
                        }}
                        onKeyDown={(event) => {
                            if (
                                embedded ||
                                !event.altKey ||
                                event.ctrlKey ||
                                event.metaKey
                            )
                                return;
                            if (
                                event.key === "ArrowLeft" ||
                                event.key === "ArrowRight" ||
                                event.key === "ArrowUp" ||
                                event.key === "ArrowDown"
                            ) {
                                event.preventDefault();
                                event.stopPropagation();
                                moveLauncherByKeyboard(app, docked, event.key);
                            }
                        }}
                        onPointerDownCapture={(event) => {
                            if (
                                embedded ||
                                gesture.current ||
                                !event.isPrimary ||
                                event.button !== 0
                            )
                                return;
                            suppressClick.current = false;
                            const needsHold =
                                !docked && event.pointerType === "touch";
                            const nextGesture: Gesture = {
                                app,
                                pointer: event.pointerId,
                                startX: event.clientX,
                                startY: event.clientY,
                                x: event.clientX,
                                y: event.clientY,
                                centerAt: launcherDragCenter(
                                    event.currentTarget.getBoundingClientRect(),
                                    event.clientX,
                                    event.clientY,
                                    size,
                                ),
                                active: false,
                                armed: !needsHold,
                                samples: [],
                            };
                            gesture.current = nextGesture;
                            if (needsHold) {
                                nextGesture.holdTimer = window.setTimeout(
                                    () => {
                                        if (gesture.current !== nextGesture)
                                            return;
                                        nextGesture.armed = true;
                                        activateGesture(nextGesture);
                                    },
                                    touchHoldDelayMs,
                                );
                            } else {
                                event.currentTarget.setPointerCapture(
                                    event.pointerId,
                                );
                            }
                        }}
                        onClick={(event) => {
                            if (event.detail === 0 || !suppressClick.current)
                                void execute("open", { appId: id });
                        }}
                    >
                        <AppArtwork app={app} size={size} />
                    </Button>
                    {docked ? (
                        <HStack
                            aria-hidden="true"
                            width={4}
                            height={4}
                            data-dock-indicator={running ? "active" : undefined}
                            style={{
                                opacity: running ? 1 : 0,
                            }}
                        />
                    ) : (
                        <Text
                            maxLines={1}
                            data-desktop-icon-label={
                                effectiveDark ? "grid-dark" : "grid-light"
                            }
                            style={{ maxWidth: "100%" }}
                            justify="center"
                        >
                            {app.name}
                        </Text>
                    )}
                </VStack>
            </VStack>
        );
    };
    return (
        <VStack
            ref={root}
            data-layout-tier={layoutTier}
            className={
                !embedded && animateEnter ? "skynet-pane-enter" : undefined
            }
            height="100%"
            gap={embedded ? 3 : 0}
            padding={embedded ? 3 : 0}
            style={{
                minHeight: 0,
                ...wallpaperBackgroundStyle(
                    preferences.wallpaper,
                    effectiveDark,
                ),
            }}
            onPointerMoveCapture={follow}
            onPointerUpCapture={(event) => {
                if (gesture.current?.pointer === event.pointerId)
                    finish(
                        true,
                        event.clientX,
                        event.clientY,
                        event.timeStamp || performance.now(),
                    );
            }}
            onPointerCancel={(event) => {
                if (gesture.current?.pointer === event.pointerId) finish(false);
            }}
            onLostPointerCapture={(event) => {
                if (
                    gesture.current?.pointer === event.pointerId &&
                    !root.current?.hasPointerCapture(event.pointerId)
                )
                    finish(false);
            }}
            onKeyDownCapture={(event) => {
                if (event.key === "Escape") finish(false);
            }}
        >
            {!embedded && (
                <Toolbar
                    label="桌面"
                    data-single-row-toolbar=""
                    style={{
                        paddingBlockStart:
                            "var(--safe-area-top, env(safe-area-inset-top, 0px))",
                        paddingInlineStart:
                            "var(--safe-area-left, env(safe-area-inset-left, 0px))",
                        paddingInlineEnd:
                            "var(--safe-area-right, env(safe-area-inset-right, 0px))",
                    }}
                    onFocus={(event) => {
                        const target = event.target as HTMLElement;
                        if (
                            target.closest('[role="menu"]') ||
                            target.getAttribute("aria-haspopup") === "menu"
                        ) {
                            event.preventDefault();
                        }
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
                            {onOpenPalette &&
                                (compact ? (
                                    <IconButton
                                        icon={
                                            <Icon icon={MagnifyingGlassIcon} />
                                        }
                                        label="搜索"
                                        tooltip="搜索应用或命令 (⌘K)"
                                        variant="ghost"
                                        onClick={onOpenPalette}
                                    />
                                ) : (
                                    <Button
                                        label="搜索"
                                        tooltip="搜索应用或命令 (⌘K)"
                                        variant="ghost"
                                        size="sm"
                                        icon={
                                            <Icon icon={MagnifyingGlassIcon} />
                                        }
                                        onClick={onOpenPalette}
                                    />
                                ))}
                        </HStack>
                    }
                    endContent={
                        <HStack
                            align="center"
                            gap={1.5}
                            style={{ minWidth: 0, maxWidth: "100%" }}
                        >
                            <IconButton
                                icon={<Icon icon={RectangleStackIcon} />}
                                label="后台应用"
                                tooltip={
                                    workspace.recent.length
                                        ? `后台应用（${workspace.recent.length.toLocaleString("zh-CN")} 个运行中）`
                                        : "后台应用"
                                }
                                variant="ghost"
                                onClick={() => void execute("overview")}
                            />
                            {snapshot.user && (
                                <DropdownMenu
                                    alignment="end"
                                    hasChevron
                                    button={{
                                        label: snapshot.user.username,
                                        variant: "ghost",
                                        size: "sm",
                                        style: {
                                            maxWidth: compact
                                                ? "min(10rem, 46vw)"
                                                : "13.75rem",
                                            minWidth: 0,
                                        },
                                        icon: (
                                            <Avatar
                                                name={snapshot.user.username}
                                                size={20}
                                                tooltip={false}
                                            />
                                        ),
                                    }}
                                    header={
                                        <VStack
                                            gap={0.5}
                                            paddingInline={3}
                                            paddingBlock={2}
                                        >
                                            <Text
                                                weight="semibold"
                                                size="sm"
                                                maxLines={1}
                                            >
                                                {snapshot.user.username}
                                            </Text>
                                            {formatServerHost(
                                                snapshot.user.url,
                                            ) && (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                    maxLines={1}
                                                >
                                                    {formatServerHost(
                                                        snapshot.user.url,
                                                    )}
                                                </Text>
                                            )}
                                        </VStack>
                                    }
                                    items={[
                                        ...(onOpenPalette
                                            ? [
                                                  {
                                                      id: "palette",
                                                      label: "快捷命令",
                                                      icon: (
                                                          <Icon
                                                              icon={
                                                                  MagnifyingGlassIcon
                                                              }
                                                          />
                                                      ),
                                                      endContent: (
                                                          <Kbd keys="mod+k" />
                                                      ),
                                                      onClick: onOpenPalette,
                                                  },
                                              ]
                                            : []),
                                        ...(hasSettings
                                            ? [
                                                  {
                                                      id: "settings",
                                                      label: "打开设置",
                                                      icon: (
                                                          <Icon
                                                              icon={
                                                                  Cog6ToothIcon
                                                              }
                                                          />
                                                      ),
                                                      onClick: () =>
                                                          void execute("open", {
                                                              appId: "settings",
                                                          }),
                                                  },
                                              ]
                                            : []),
                                        { type: "divider" as const },
                                        {
                                            id: "logout",
                                            label: "退出登录",
                                            icon: (
                                                <Icon
                                                    icon={
                                                        ArrowRightStartOnRectangleIcon
                                                    }
                                                />
                                            ),
                                            variant: "destructive" as const,
                                            onClick: () =>
                                                onRequestLogout
                                                    ? onRequestLogout()
                                                    : void execute("logout"),
                                        },
                                    ]}
                                />
                            )}
                        </HStack>
                    }
                />
            )}
            <VStack
                gap={3}
                style={{
                    flex: 1,
                    minHeight: 0,
                    paddingBlockStart: embedded
                        ? undefined
                        : "var(--spacing-3)",
                    paddingBlockEnd: embedded
                        ? undefined
                        : "max(var(--spacing-3), var(--safe-area-bottom, env(safe-area-inset-bottom, 0px)))",
                    paddingInlineStart: embedded
                        ? undefined
                        : "max(var(--spacing-3), var(--safe-area-left, env(safe-area-inset-left, 0px)))",
                    paddingInlineEnd: embedded
                        ? undefined
                        : "max(var(--spacing-3), var(--safe-area-right, env(safe-area-inset-right, 0px)))",
                }}
            >
                <VStack
                    aria-label={embedded ? "选择应用" : "主屏幕"}
                    role="group"
                    align="center"
                    paddingBlock={4}
                    isScrollable
                    style={{
                        flex: 1,
                        minHeight: 0,
                        overscrollBehavior: "contain",
                    }}
                    data-drop-area="desktop"
                >
                    <Grid
                        width="100%"
                        style={{
                            maxWidth: embedded
                                ? "36rem"
                                : layoutTier === "wide"
                                  ? "52rem"
                                  : "32rem",
                        }}
                        columns={
                            embedded
                                ? { minWidth: 88, max: 4, repeat: "fill" }
                                : gridColumns
                        }
                        gap={layoutTier === "wide" ? 3 : 2}
                        rowGap={layoutTier === "wide" ? 6 : 5}
                        justify="center"
                    >
                        {desktop.map((id) => launcher(id, false))}
                    </Grid>
                </VStack>
                {!embedded && (
                    <HStack
                        ref={dockRowRef}
                        justify="center"
                        paddingBlockEnd={2}
                        width="100%"
                        style={{ overflow: "visible" }}
                    >
                        <Card
                            role="group"
                            aria-label="Dock"
                            padding={2}
                            variant="transparent"
                            elevation="med"
                            width="fit-content"
                            maxWidth="100%"
                            data-drop-area="dock"
                            data-layout-tier={layoutTier}
                            data-dock-limit={dockLimit}
                            data-dock-full={
                                activeDockFullHover ? "true" : undefined
                            }
                            style={
                                {
                                    overflow: "visible",
                                    "--dock-slot-half-gap": `${dockSlotHalfGap}px`,
                                } as CSSProperties
                            }
                        >
                            <HStack
                                justify="center"
                                align="end"
                                gap={0}
                                wrap="nowrap"
                                width="fit-content"
                                paddingBlockStart={2}
                                style={{
                                    minWidth:
                                        launcherIconSize + dockSlotHalfGap * 2,
                                    minHeight: "calc(60px + var(--spacing-4))",
                                    overflow: "visible",
                                }}
                            >
                                {dockSlots.map((slot) =>
                                    launcher(slot.id, true, slot.phase),
                                )}
                            </HStack>
                        </Card>
                    </HStack>
                )}
            </VStack>
            {activeLiftedApp && (
                <HStack
                    ref={previewRef}
                    aria-hidden="true"
                    data-drag-preview=""
                    style={{
                        position: "fixed",
                        left: 0,
                        top: 0,
                        pointerEvents: "none",
                        zIndex: 1,
                    }}
                >
                    <AppArtwork app={activeLiftedApp} />
                </HStack>
            )}
            <HStack
                role="status"
                style={{
                    position: "absolute",
                    clipPath: "inset(50%)",
                    width: 1,
                    height: 1,
                    overflow: "hidden",
                }}
            >
                {notice}
            </HStack>
        </VStack>
    );
}
