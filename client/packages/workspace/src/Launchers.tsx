import {
    useEffect,
    useLayoutEffect,
    useRef,
    useState,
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
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    ArrowRightStartOnRectangleIcon,
    Cog6ToothIcon,
    CubeIcon,
    MagnifyingGlassIcon,
    RectangleStackIcon,
    Squares2X2Icon,
} from "@heroicons/react/24/outline";
import { SparklesIcon } from "@heroicons/react/24/solid";
import type {
    AppSummary,
    HostSnapshot,
    Json,
    WorkspaceCommandName,
} from "@skynet/contracts";
import {
    insertionBefore,
    launcherDragCenter,
    previewPlacement,
    type Destination,
    type LauncherArea,
} from "./launcherLayout";
import { dockMetrics, formatServerHost } from "./presentation";
import { useLauncherMotion } from "./useLauncherMotion";
import "./launcher.css";

const launcherIconSize = 60;
const touchHoldDelayMs = 220;

export function AppArtwork({
    app,
    size = launcherIconSize,
}: {
    app: AppSummary;
    size?: number;
}) {
    const agent = app.source === "builtin" && app.id === "agent";
    const glyph = agent
        ? SparklesIcon
        : app.source === "builtin" && app.id === "settings"
          ? Cog6ToothIcon
          : app.source === "builtin" && app.id === "app-center"
            ? Squares2X2Icon
            : CubeIcon;
    return (
        <HStack
            as="span"
            width={size}
            height={size}
            align="center"
            justify="center"
            aria-hidden="true"
            data-app-artwork={agent ? "graphite" : "silver"}
        >
            <Icon icon={glyph} style={{ width: "56%", height: "56%" }} />
        </HStack>
    );
}

type Placement = Destination & { id: string };
type PointerSample = { x: number; y: number; t: number };
type Gesture = {
    app: AppSummary;
    pointer: number;
    pointerType: string;
    docked: boolean;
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

function computeReleaseVelocity(
    samples: PointerSample[],
    releaseTime: number,
): {
    vx: number;
    vy: number;
} {
    if (samples.length < 2) return { vx: 0, vy: 0 };
    const last = samples[samples.length - 1];
    if (releaseTime - last.t > 100) {
        return { vx: 0, vy: 0 };
    }
    let first = samples[0];
    for (let i = samples.length - 2; i >= 0; i -= 1) {
        first = samples[i];
        if (last.t - first.t >= 60) break;
    }
    const dt = (last.t - first.t) / 1000;
    if (dt < 0.008 || last.t - samples[samples.length - 2].t > 100) {
        return { vx: 0, vy: 0 };
    }
    return {
        vx: Math.max(-2400, Math.min(2400, (last.x - first.x) / dt)),
        vy: Math.max(-2400, Math.min(2400, (last.y - first.y) / dt)),
    };
}
type DockSlotPhase =
    "entering" | "opening" | "present" | "leaving-hold" | "leaving";
type DockSlot = { id: string; phase: DockSlotPhase };

function reconcileDockSlots(
    previous: DockSlot[],
    target: string[],
    reduceMotion: boolean,
): DockSlot[] {
    if (reduceMotion) {
        return target.map((id) => ({ id, phase: "present" }));
    }
    const targetSet = new Set(target);
    const prevById = new Map(previous.map((slot) => [slot.id, slot]));
    const nextPresent: DockSlot[] = target.map((id) => {
        const existing = prevById.get(id);
        if (!existing) return { id, phase: "entering" };
        if (existing.phase === "leaving" || existing.phase === "leaving-hold") {
            return { id, phase: "opening" };
        }
        return existing;
    });

    // Keep vacated Dock slots in place briefly as blank space, then smoothly collapse them
    // so remaining icons and the glass pill move together in lockstep like macOS Dock.
    const result = [...nextPresent];
    previous.forEach((slot, index) => {
        if (targetSet.has(slot.id)) return;
        const nextPhase: DockSlotPhase =
            slot.phase === "leaving" ? "leaving" : "leaving-hold";
        let insertAt = result.length;
        for (let i = index + 1; i < previous.length; i += 1) {
            const anchorIndex = result.findIndex(
                (item) => item.id === previous[i].id,
            );
            if (anchorIndex >= 0) {
                insertAt = anchorIndex;
                break;
            }
        }
        result.splice(insertAt, 0, { id: slot.id, phase: nextPhase });
    });
    return result;
}

export function Launchers({
    snapshot,
    execute,
    embedded = false,
    compact = false,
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
    animateEnter?: boolean;
    onOpenPalette?: () => void;
    onRequestLogout?: () => void;
}) {
    const { apps, workspace, preferences } = snapshot;
    const hasSettings = apps.some((entry) => entry.id === "settings");
    const root = useRef<HTMLElement>(null);
    const dockRowRef = useRef<HTMLElement>(null);
    const previewRef = useRef<HTMLDivElement>(null);
    const liftedPosRef = useRef<{ x: number; y: number }>({ x: 0, y: 0 });
    const placementRef = useRef<Placement | null>(null);
    const gesture = useRef<Gesture | null>(null);
    const suppressClick = useRef(false);
    const [placement, setPlacementState] = useState<Placement | null>(null);
    const [liftedApp, setLiftedApp] = useState<AppSummary | null>(null);
    const [notice, setNotice] = useState("");
    const [dockRowWidth, setDockRowWidth] = useState(0);

    const setPlacement = (
        next:
            | Placement
            | null
            | ((previous: Placement | null) => Placement | null),
    ) => {
        if (typeof next === "function") {
            setPlacementState((previous) => {
                const resolved = next(previous);
                placementRef.current = resolved;
                return resolved;
            });
            return;
        }
        const prev = placementRef.current;
        if (
            prev?.id === next?.id &&
            prev?.area === next?.area &&
            prev?.before === next?.before
        ) {
            return;
        }
        placementRef.current = next;
        setPlacementState(next);
    };

    const syncPreviewTransform = (x: number, y: number) => {
        liftedPosRef.current = { x, y };
        if (previewRef.current) {
            previewRef.current.style.transform = `translate3d(${x}px, ${y}px, 0) translate(-50%, -50%)`;
        }
    };

    useLayoutEffect(() => {
        if (liftedApp && previewRef.current) {
            const { x, y } = liftedPosRef.current;
            previewRef.current.style.transform = `translate3d(${x}px, ${y}px, 0) translate(-50%, -50%)`;
        }
    }, [liftedApp]);

    const tierLayout = workspace.layouts.wide;
    const layout = placement
        ? previewPlacement(tierLayout, placement.id, placement)
        : tierLayout;
    const desktop = embedded
        ? [...tierLayout.desktop, ...tierLayout.dock]
        : layout.desktop;

    const systemReduceMotion = useMediaQuery(
        "(prefers-reduced-motion: reduce)",
    );
    const reduceMotion = preferences.reduceMotion || systemReduceMotion;

    const [dockSlots, setDockSlots] = useState<DockSlot[]>(() =>
        layout.dock.map((id) => ({ id, phase: "present" })),
    );
    const dockKey = layout.dock.join("\0");

    useLayoutEffect(() => {
        setDockSlots((previous) =>
            reconcileDockSlots(previous, layout.dock, reduceMotion),
        );
        // eslint-disable-next-line react-hooks/exhaustive-deps -- dockKey captures layout.dock order/items
    }, [dockKey, reduceMotion]);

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
                setDockSlots((previous) =>
                    previous.map((slot) =>
                        slot.phase === "entering"
                            ? { ...slot, phase: "opening" }
                            : slot.phase === "leaving-hold"
                              ? { ...slot, phase: "leaving" }
                              : slot,
                    ),
                );
            });
        });
        return () => {
            cancelAnimationFrame(frame1);
            cancelAnimationFrame(frame2);
        };
        // eslint-disable-next-line react-hooks/exhaustive-deps -- dockPhaseKey captures every slot phase transition
    }, [dockPhaseKey]);

    useEffect(() => {
        const hasTransitioning = dockSlots.some(
            (slot) => slot.phase === "opening" || slot.phase === "leaving",
        );
        if (!hasTransitioning) return;
        const settle = () => {
            setDockSlots((previous) =>
                previous
                    .filter((slot) => slot.phase !== "leaving")
                    .map((slot) =>
                        slot.phase === "opening"
                            ? { ...slot, phase: "present" }
                            : slot,
                    ),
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
    }, [dockPhaseKey, reduceMotion]);

    useEffect(
        () => () => {
            if (gesture.current?.holdTimer) {
                window.clearTimeout(gesture.current.holdTimer);
            }
        },
        [],
    );

    useLayoutEffect(() => {
        const row = dockRowRef.current;
        if (!row) return;
        const measure = () => setDockRowWidth(row.clientWidth);
        measure();
        const observer = new ResizeObserver(measure);
        observer.observe(row);
        return () => observer.disconnect();
    }, [embedded]);

    const visibleDockCount = Math.max(
        1,
        dockSlots.filter((slot) => slot.phase !== "leaving").length,
    );
    // Shrink Dock tiles automatically when many apps are pinned, just like macOS Dock,
    // so the Dock never overflows or shows scrollbars even at 320px.
    const { iconSize: dockIconSize, slotHalfGap: dockSlotHalfGap } =
        dockMetrics(dockRowWidth, visibleDockCount, launcherIconSize);

    const dockAnimatingGap = dockSlots.some((slot) => slot.phase !== "present");
    const landing = useLauncherMotion(
        root,
        reduceMotion,
        JSON.stringify([desktop, dockPhaseKey, liftedApp?.id]),
        dockAnimatingGap,
    );
    const byId = new Map(apps.map((app) => [app.id, app]));
    const move = (id: string, destination: Destination) => {
        const { area, before } = destination;
        const current = tierLayout[area].indexOf(id);
        if (current >= 0 && (tierLayout[area][current + 1] ?? "") === before) {
            setPlacement(null);
            return;
        }
        const pending = { id, ...destination };
        setPlacement(pending);
        void execute(area === "dock" ? "dock" : "undock", {
            appId: id,
            beforeAppId: before,
            tier: "wide",
        })
            .then(
                (accepted) =>
                    accepted &&
                    setNotice(
                        `${byId.get(id)?.name}，${area === "dock" ? "Dock" : "主屏幕"}第 ${previewPlacement(tierLayout, id, destination)[area].indexOf(id) + 1} 位`,
                    ),
            )
            .finally(() =>
                setPlacement((value) => (value === pending ? null : value)),
            );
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
        try {
            root.current?.setPointerCapture(source.pointer);
        } catch {
            // Synthetic test events may not have an active pointer id.
        }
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
        setPlacement(target ? { id: source.app.id, ...target } : null);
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
        const target = commit && destinationAt(id, pointerX, pointerY);
        if (target) move(id, target);
        else setPlacement(null);
        setLiftedApp(null);
        if (root.current?.hasPointerCapture(source.pointer))
            root.current.releasePointerCapture(source.pointer);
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
        const size = docked ? dockIconSize : launcherIconSize;
        return (
            <VStack
                key={id}
                data-launcher={isLeaving ? undefined : id}
                data-dock-slot={docked ? slotPhase : undefined}
                align="center"
                width={docked ? (isCollapsed ? 0 : size) : 78}
                style={
                    docked
                        ? {
                              flexShrink: 0,
                              marginInline: isCollapsed
                                  ? 0
                                  : `${dockSlotHalfGap}px`,
                              pointerEvents: isLeaving ? "none" : undefined,
                          }
                        : undefined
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
                            liftedApp?.id === id ||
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
                        aria-description={running ? "已打开" : undefined}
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
                                pointerType: event.pointerType,
                                docked,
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
                                try {
                                    event.currentTarget.setPointerCapture(
                                        event.pointerId,
                                    );
                                } catch {
                                    // Synthetic pointer events in tests may not have an active pointer id.
                                }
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
                            style={{
                                borderRadius: "var(--radius-full)",
                                background: running
                                    ? "var(--color-icon-secondary)"
                                    : undefined,
                            }}
                        />
                    ) : (
                        <Text
                            maxLines={1}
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
            className={
                !embedded && animateEnter ? "skynet-pane-enter" : undefined
            }
            height="100%"
            gap={embedded ? 3 : 0}
            padding={embedded ? 3 : 0}
            style={{
                minHeight: 0,
                background: `var(--wallpaper-${preferences.wallpaper})`,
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
                            {onOpenPalette && (
                                <Button
                                    label={compact ? "搜索" : "搜索应用或命令"}
                                    variant="secondary"
                                    size="sm"
                                    icon={<Icon icon={MagnifyingGlassIcon} />}
                                    endContent={
                                        compact ? undefined : (
                                            <Kbd keys="mod+k" />
                                        )
                                    }
                                    onClick={onOpenPalette}
                                />
                            )}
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
                                                ? "min(160px, 46vw)"
                                                : "220px",
                                            minWidth: 0,
                                        },
                                        icon: (
                                            <Avatar
                                                name={snapshot.user.username}
                                                size={20}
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
                                                    size="xsm"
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
                        style={{ maxWidth: "58rem" }}
                        columns={{ minWidth: 94, max: 6, repeat: "fill" }}
                        gap={3}
                        rowGap={6}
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
                            style={{ overflow: "visible" }}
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
                                        dockIconSize + dockSlotHalfGap * 2,
                                    minHeight: dockIconSize + 16,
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
            {liftedApp && (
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
                    <AppArtwork app={liftedApp} />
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
