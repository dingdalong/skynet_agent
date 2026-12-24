import {
    useEffect,
    useLayoutEffect,
    useRef,
    useState,
    type CSSProperties,
    type PointerEvent,
    type ReactNode,
} from "react";
import { flushSync } from "react-dom";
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
import {
    normalizeGlassIntensity,
    type AppSummary,
    type HostSnapshot,
    type Json,
    type LayoutTier,
    type WorkspaceCommandName,
} from "@skynet/contracts";
import { builtinAppArtworkSrc } from "../../tokens/artwork";
import {
    canAcceptDrop,
    clearDockGrowReveal,
    commitLauncherMove,
    computeReleaseVelocity,
    createDockShellTrack,
    deriveNextDockShellState,
    DOCK_ICON_SIZE,
    DOCK_LIMITS,
    dockShellWidth,
    insertionBefore,
    launcherDragCenter,
    nextPreviewPlacement,
    previewPlacement,
    settleCommittedPlacement,
    settleDockShellState,
    TIER_DOCK_HALF_GAP,
    TIER_GRID_COLUMNS,
    type Destination,
    type DockShellTrack,
    type LauncherArea,
    type Placement,
    type PointerSample,
} from "./launcherLayout";
import {
    attachDockLiquidGlass,
    type DockLiquidGlassHandle,
} from "./dockLiquidGlass";
import { LiquidGlass } from "@skynet/ui";
import "../../ui/src/liquidGlassRegion.css";
import {
    attachLiquidGlassRegion,
    type LiquidGlassRegionHandle,
} from "../../ui/src/liquidGlassCore";
import { formatServerHost } from "./presentation";
import { LayoutSnapshotBoundary, useLauncherMotion } from "./useLauncherMotion";
import { wallpaperArtworkSrc, wallpaperBackgroundStyle } from "./wallpaper";
import "./launcher.css";

const touchHoldDelayMs = 220;

function isActiveWidthTransition(anim: Animation): boolean {
    return (
        typeof CSSTransition === "function" &&
        anim instanceof CSSTransition &&
        anim.transitionProperty === "width" &&
        (anim.playState === "running" || anim.pending)
    );
}

function trySetPointerCapture(
    el: Element | null | undefined,
    pointerId: number,
): void {
    try {
        el?.setPointerCapture(pointerId);
    } catch {
        // Synthetic or already-ended pointers throw NotFoundError per Pointer Events spec.
    }
}

function tryReleasePointerCapture(
    el: Element | null | undefined,
    pointerId: number,
): void {
    try {
        if (el?.hasPointerCapture(pointerId)) {
            el.releasePointerCapture(pointerId);
        }
    } catch {
        // Ignore already-released capture.
    }
}

export function AppArtwork({
    app,
    iconUrl,
    size = DOCK_ICON_SIZE,
}: {
    app: AppSummary;
    iconUrl?: string;
    size?: 24 | 32 | 48 | 60;
}) {
    const resolvedSrc = builtinAppArtworkSrc(app) ?? iconUrl;
    const [failedSrc, setFailedSrc] = useState<string | null>(null);
    const artworkSrc =
        resolvedSrc && failedSrc !== resolvedSrc ? resolvedSrc : undefined;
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
                onErrorCapture={() => setFailedSrc(artworkSrc)}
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
    captureEl?: Element | null;
    samples: PointerSample[];
};

export function Launchers({
    snapshot,
    execute,
    appIcons,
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
    appIcons?: Record<string, string>;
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
    const topbarSectionRef = useRef<HTMLDivElement>(null);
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
    const finishRef = useRef<
        (commit: boolean, x?: number, y?: number, releaseTime?: number) => void
    >(() => {});

    const dockLimit = DOCK_LIMITS[layoutTier];
    const dockSlotHalfGap = TIER_DOCK_HALF_GAP[layoutTier];
    const dockSlotPitch = DOCK_ICON_SIZE + dockSlotHalfGap * 2;
    const gridColumns = TIER_GRID_COLUMNS[layoutTier];
    const tierLayout = workspace.layouts[layoutTier];

    const systemPrefersDark = useMediaQuery("(prefers-color-scheme: dark)");
    const effectiveDark =
        preferences.appearance === "dark" ||
        (preferences.appearance === "system" && systemPrefersDark);
    const systemReduceMotion = useMediaQuery(
        "(prefers-reduced-motion: reduce)",
    );
    const reduceMotion = preferences.reduceMotion || systemReduceMotion;

    const tierSynced = prevTierRef.current === layoutTier;
    const activePlacement = tierSynced ? placement : null;
    const activeLiftedApp = tierSynced ? liftedApp : null;
    const activeDockFullHover = tierSynced ? dockFullHover : false;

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

    const dockTargetWidth = dockShellWidth(layout.dock.length, layoutTier);

    const [shellState, setShellState] = useState<DockShellTrack>(() =>
        createDockShellTrack(layoutTier, layout.dock),
    );
    const nextShellState = deriveNextDockShellState(shellState, {
        tier: layoutTier,
        dockIds: layout.dock,
        reduceMotion,
        hidden: typeof document !== "undefined" && document.hidden,
        liftedId: activeLiftedApp?.id ?? null,
    });
    if (nextShellState !== shellState) {
        setShellState(nextShellState);
    }

    const elasticIdSet = new Set(shellState.elasticIds);
    const growRevealIdSet = new Set(shellState.growRevealIds);

    const motionLayoutKey = JSON.stringify([
        desktop,
        layout.dock,
        activeLiftedApp?.id ?? null,
    ]);
    const { landing, captureDockBeforeCommit } = useLauncherMotion(
        root,
        reduceMotion || shellState.noTransition,
        motionLayoutKey,
        layoutTier,
    );

    const setPreviewPlacement = (next: Placement | null) => {
        const resolved = nextPreviewPlacement(placementRef.current, next);
        if (resolved === placementRef.current) return;
        placementRef.current = resolved;
        setPlacementState(resolved);
    };

    const setPendingPlacement = (pending: Placement) => {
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

    useLayoutEffect(() => {
        if (activeLiftedApp && previewRef.current) {
            const { x, y } = liftedPosRef.current;
            previewRef.current.style.transform = `translate3d(${x}px, ${y}px, 0) translate(-50%, -50%)`;
        }
    }, [activeLiftedApp]);

    const dockGlassRef = useRef<DockLiquidGlassHandle | null>(null);
    const topbarGlassRef = useRef<LiquidGlassRegionHandle | null>(null);
    const wallpaperSrc = wallpaperArtworkSrc(
        preferences.wallpaper,
        effectiveDark,
    );
    const glassIntensity = normalizeGlassIntensity(preferences.glassIntensity);

    useLayoutEffect(() => {
        if (embedded) return;
        const rootEl = root.current;
        const dockEl = dockRowRef.current?.querySelector<HTMLElement>(
            '[data-drop-area="dock"]',
        );
        const toolbarEl = topbarSectionRef.current?.querySelector<HTMLElement>(
            '[data-liquid-glass-region="bleed"]',
        );
        if (!rootEl) return;
        const dockHandle = dockEl
            ? attachDockLiquidGlass(
                  rootEl,
                  dockEl,
                  wallpaperSrc,
                  effectiveDark,
                  glassIntensity,
              )
            : null;
        const topbarHandle = toolbarEl
            ? attachLiquidGlassRegion({
                  rootEl,
                  hostEl: toolbarEl,
                  backgroundSrc: wallpaperSrc,
                  dark: effectiveDark,
                  intensity: glassIntensity,
              })
            : null;
        dockGlassRef.current = dockHandle;
        topbarGlassRef.current = topbarHandle;
        return () => {
            dockGlassRef.current = null;
            topbarGlassRef.current = null;
            dockHandle?.destroy();
            topbarHandle?.destroy();
        };
        // eslint-disable-next-line react-hooks/exhaustive-deps -- initial attachment; subsequent updates flow through update()
    }, [embedded]);

    useEffect(() => {
        dockGlassRef.current?.update(
            wallpaperSrc,
            effectiveDark,
            glassIntensity,
        );
        topbarGlassRef.current?.update({
            backgroundSrc: wallpaperSrc,
            dark: effectiveDark,
            intensity: glassIntensity,
        });
    }, [wallpaperSrc, effectiveDark, glassIntensity]);

    useLayoutEffect(() => {
        const switchedTier = prevTierRef.current !== layoutTier;
        prevTierRef.current = layoutTier;
        if (switchedTier) {
            if (gesture.current?.holdTimer) {
                window.clearTimeout(gesture.current.holdTimer);
            }
            if (gesture.current) {
                tryReleasePointerCapture(
                    gesture.current.captureEl,
                    gesture.current.pointer,
                );
                tryReleasePointerCapture(root.current, gesture.current.pointer);
            }
            gesture.current = null;
            placementRef.current = null;
            setPlacementState(null);
            setLiftedApp(null);
            setDockFullHover(false);
        }
        if (shellState.noTransition) {
            const frame = requestAnimationFrame(() => {
                setShellState((prev) =>
                    prev.noTransition ? { ...prev, noTransition: false } : prev,
                );
            });
            return () => cancelAnimationFrame(frame);
        }
    }, [layoutTier, shellState.noTransition]);

    // Event-driven shell settle on the fixed Card itself (zero fixed-delay timers).
    useEffect(() => {
        if (!shellState.transitioning) return;
        const dockEl = dockRowRef.current?.querySelector<HTMLElement>(
            '[data-drop-area="dock"]',
        );
        const settleShell = () => setShellState(settleDockShellState);
        if (reduceMotion || document.hidden || !dockEl) {
            settleShell();
            return;
        }
        const hasActiveWidthTransition = () =>
            typeof dockEl.getAnimations === "function"
                ? dockEl.getAnimations().some(isActiveWidthTransition)
                : false;
        const onWidthTransitionFinish = (event: TransitionEvent) => {
            if (event.target !== dockEl || event.propertyName !== "width") {
                return;
            }
            if (!hasActiveWidthTransition()) {
                settleShell();
            }
        };
        dockEl.addEventListener("transitionend", onWidthTransitionFinish);
        dockEl.addEventListener("transitioncancel", onWidthTransitionFinish);
        const verifyFrame = requestAnimationFrame(() => {
            const parent = dockEl.parentElement;
            const widthClamped =
                parent !== null &&
                dockEl.clientWidth > 0 &&
                dockEl.clientWidth >= parent.clientWidth - 1 &&
                dockTargetWidth > dockEl.clientWidth + 1;
            if (!hasActiveWidthTransition() || widthClamped) {
                settleShell();
            }
        });
        return () => {
            dockEl.removeEventListener(
                "transitionend",
                onWidthTransitionFinish,
            );
            dockEl.removeEventListener(
                "transitioncancel",
                onWidthTransitionFinish,
            );
            cancelAnimationFrame(verifyFrame);
        };
    }, [shellState.transitioning, dockTargetWidth, reduceMotion]);

    useEffect(
        () => () => {
            if (gesture.current?.holdTimer) {
                window.clearTimeout(gesture.current.holdTimer);
            }
        },
        [],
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
        )
            .filter((slot) => {
                // Exclude the dragged icon's own elastic placeholder while expanding so its
                // narrow live width never pulls nearest-slot selection across a neighbor.
                if (
                    area === "dock" &&
                    slot.dataset.launcher === id &&
                    slot.dataset.dockElastic === "true"
                ) {
                    return false;
                }
                return true;
            })
            .map((slot) => ({
                id: slot.dataset.launcher!,
                rect: slot.getBoundingClientRect(),
            }));
        return { area, before: insertionBefore(slots, id, x, y) };
    };

    const activateGesture = (source: Gesture) => {
        if (source.active) return;
        if (source.holdTimer) {
            window.clearTimeout(source.holdTimer);
            source.holdTimer = undefined;
        }
        source.captureEl = null;
        trySetPointerCapture(root.current, source.pointer);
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
        const nowTs = event.timeStamp || performance.now();
        source.samples.push({ x: center.x, y: center.y, t: nowTs });
        if (source.samples.length > 6) source.samples.shift();
        syncPreviewTransform(center.x, center.y);
        const target = destinationAt(source.app.id, source.x, source.y);
        const rejectedDockFull = Boolean(
            target &&
            !canAcceptDrop(tierLayout, source.app.id, target.area, dockLimit),
        );
        if (rejectedDockFull) {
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
        if (!source.active) {
            if (!commit) suppressClick.current = true;
            tryReleasePointerCapture(source.captureEl, source.pointer);
            return;
        }
        const pointerX = x ?? source.x;
        const pointerY = y ?? source.y;
        const id = source.app.id;
        if (!document.hidden) {
            const { vx, vy } = computeReleaseVelocity(
                source.samples,
                releaseTime ?? performance.now(),
            );
            const releaseCenter = source.centerAt(pointerX, pointerY);
            landing.current = {
                id,
                ...releaseCenter,
                vx,
                vy,
            };
        }
        setDockFullHover(false);
        const target = commit ? destinationAt(id, pointerX, pointerY) : null;
        if (target) move(id, target);
        else setPreviewPlacement(null);
        setLiftedApp(null);
        tryReleasePointerCapture(root.current, source.pointer);
    };

    useLayoutEffect(() => {
        finishRef.current = finish;
    });

    useEffect(() => {
        if (embedded) return;
        const onWindowKeyDown = (event: KeyboardEvent) => {
            if (event.key !== "Escape") return;
            if (!gesture.current) return;
            event.preventDefault();
            event.stopPropagation();
            event.stopImmediatePropagation();
            finishRef.current(false);
        };
        const onWindowBlur = (event: FocusEvent) => {
            if (event.target !== window) return;
            finishRef.current(false);
        };
        const onVisibilityChange = () => {
            if (!document.hidden) return;
            flushSync(() => {
                finishRef.current(false);
                setShellState((prev) =>
                    prev.transitioning ||
                    prev.elasticIds.length > 0 ||
                    prev.vacated.length > 0 ||
                    prev.dragInsertedIds.length > 0 ||
                    prev.growRevealIds.length > 0
                        ? createDockShellTrack(prev.tier, prev.dockIds)
                        : prev,
                );
            });
        };
        window.addEventListener("keydown", onWindowKeyDown, { capture: true });
        window.addEventListener("blur", onWindowBlur);
        document.addEventListener("visibilitychange", onVisibilityChange);
        return () => {
            window.removeEventListener("keydown", onWindowKeyDown, {
                capture: true,
            });
            window.removeEventListener("blur", onWindowBlur);
            document.removeEventListener(
                "visibilitychange",
                onVisibilityChange,
            );
        };
    }, [embedded]);

    useLayoutEffect(() => {
        const targetId = pendingFocusAppIdRef.current;
        if (!targetId) return;
        const btn = root.current?.querySelector<HTMLButtonElement>(
            `[data-launcher="${CSS.escape(targetId)}"] [data-launcher-button]`,
        );
        if (!btn) return;
        btn.focus({ preventScroll: true });
        if (document.activeElement === btn) {
            pendingFocusAppIdRef.current = null;
        }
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

    const launcher = (id: string, docked: boolean) => {
        const app = byId.get(id);
        if (!app) return null;
        const running = docked && workspace.recent.includes(id);
        const isElastic = docked && elasticIdSet.has(id);
        const shouldGrowReveal = docked && growRevealIdSet.has(id);
        const size = DOCK_ICON_SIZE;
        return (
            <VStack
                key={id}
                data-launcher={id}
                data-dock-slot={
                    docked ? (isElastic ? "elastic" : "fixed") : undefined
                }
                data-dock-elastic={isElastic ? "true" : undefined}
                data-dock-elastic-reveal={shouldGrowReveal ? "grow" : undefined}
                align="center"
                width={docked ? (isElastic ? undefined : size) : "100%"}
                style={
                    docked
                        ? isElastic
                            ? {
                                  flex: "1 1 0px",
                                  minWidth: 0,
                                  maxWidth: `${dockSlotPitch}px`,
                                  marginInline: "0px",
                                  overflow: "visible",
                              }
                            : {
                                  flex: `0 0 ${size}px`,
                                  minWidth: 0,
                                  marginInline: `${dockSlotHalfGap}px`,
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
                            activeLiftedApp?.id === id ? "hidden" : undefined,
                    }}
                    onAnimationEnd={(event) => {
                        if (
                            shouldGrowReveal &&
                            event.animationName ===
                                "skynet-dock-elastic-reveal-scale"
                        ) {
                            setShellState((prev) =>
                                clearDockGrowReveal(prev, id),
                            );
                        }
                    }}
                >
                    <Button
                        data-launcher-button=""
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
                                nextGesture.captureEl = event.currentTarget;
                                trySetPointerCapture(
                                    event.currentTarget,
                                    event.pointerId,
                                );
                            }
                        }}
                        onClick={(event) => {
                            if (event.detail !== 0 && suppressClick.current) {
                                suppressClick.current = false;
                                return;
                            }
                            suppressClick.current = false;
                            void execute("open", { appId: id });
                        }}
                    >
                        <AppArtwork
                            app={app}
                            iconUrl={appIcons?.[app.id]}
                            size={size}
                        />
                    </Button>
                    {docked ? (
                        <HStack
                            aria-hidden="true"
                            width={4}
                            height={4}
                            data-dock-indicator={running ? "active" : undefined}
                            style={{ opacity: running ? 1 : 0 }}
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

    const dockIdSet = new Set(layout.dock);
    const renderSpacer = (beforeId: string, index: number) => (
        <HStack
            key={`__vacated__${beforeId || "end"}__${index}`}
            aria-hidden="true"
            data-dock-vacated-spacer={beforeId || "end"}
            height={1}
            style={{
                flex: "1 1 0px",
                minWidth: 0,
                pointerEvents: "none",
            }}
        />
    );
    const dockChildren: ReactNode[] = layout.dock.flatMap((id) => [
        ...shellState.vacated.flatMap((beforeId, index) =>
            beforeId === id ? [renderSpacer(beforeId, index)] : [],
        ),
        launcher(id, true),
    ]);
    shellState.vacated.forEach((beforeId, index) => {
        if (!beforeId || !dockIdSet.has(beforeId)) {
            dockChildren.push(renderSpacer(beforeId, index));
        }
    });

    return (
        <LayoutSnapshotBoundary
            layoutKey={motionLayoutKey}
            onBeforeCommit={captureDockBeforeCommit}
        >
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
                    if (gesture.current?.pointer === event.pointerId)
                        finish(false);
                }}
                onLostPointerCapture={(event) => {
                    if (
                        gesture.current?.pointer === event.pointerId &&
                        !root.current?.hasPointerCapture(event.pointerId)
                    )
                        finish(false);
                }}
            >
                {!embedded && (
                    <Toolbar
                        ref={topbarSectionRef}
                        label="桌面"
                        data-liquid-glass-region="bleed"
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
                                    paddingInlineStart:
                                        "var(--window-controls-end, 0px)",
                                }}
                            >
                                {onOpenPalette && (
                                    <LiquidGlass>
                                        {compact ? (
                                            <IconButton
                                                icon={
                                                    <Icon
                                                        icon={
                                                            MagnifyingGlassIcon
                                                        }
                                                    />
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
                                                    <Icon
                                                        icon={
                                                            MagnifyingGlassIcon
                                                        }
                                                    />
                                                }
                                                endContent={
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        ⌘K
                                                    </Text>
                                                }
                                                onClick={onOpenPalette}
                                            />
                                        )}
                                    </LiquidGlass>
                                )}
                            </HStack>
                        }
                        endContent={
                            <LiquidGlass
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
                                                    name={
                                                        snapshot.user.username
                                                    }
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
                                                          onClick:
                                                              onOpenPalette,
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
                                                              void execute(
                                                                  "open",
                                                                  {
                                                                      appId: "settings",
                                                                  },
                                                              ),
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
                                                        : void execute(
                                                              "logout",
                                                          ),
                                            },
                                        ]}
                                    />
                                )}
                            </LiquidGlass>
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
                                maxWidth="100%"
                                data-drop-area="dock"
                                data-layout-tier={layoutTier}
                                data-dock-limit={dockLimit}
                                data-dock-full={
                                    activeDockFullHover ? "true" : undefined
                                }
                                data-dock-no-transition={
                                    shellState.noTransition || reduceMotion
                                        ? "true"
                                        : undefined
                                }
                                style={
                                    {
                                        width: `${dockTargetWidth}px`,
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
                                    width="100%"
                                    paddingBlockStart={2}
                                    style={{
                                        minHeight:
                                            "calc(60px + var(--spacing-4))",
                                        overflow: "visible",
                                    }}
                                >
                                    {dockChildren}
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
                            zIndex: 3,
                        }}
                    >
                        <AppArtwork
                            app={activeLiftedApp}
                            iconUrl={appIcons?.[activeLiftedApp.id]}
                        />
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
        </LayoutSnapshotBoundary>
    );
}
