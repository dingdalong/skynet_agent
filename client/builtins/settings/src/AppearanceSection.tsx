import {
    useCallback,
    useEffect,
    useRef,
    useState,
    type CSSProperties,
} from "react";
import {
    AspectRatio,
    Button,
    Divider,
    Grid,
    Heading,
    HStack,
    Icon,
    SegmentedControl,
    SegmentedControlItem,
    SelectableCard,
    Slider,
    Switch,
    Text,
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    CheckIcon,
    ComputerDesktopIcon,
    MagnifyingGlassIcon,
    MoonIcon,
    RectangleStackIcon,
    SunIcon,
} from "@heroicons/react/24/outline";
import {
    DEFAULT_GLASS_INTENSITY,
    GLASS_INTENSITY_MAX,
    GLASS_INTENSITY_MIN,
    normalizeGlassIntensity,
    type Appearance,
    type Preferences,
    type Wallpaper,
} from "@skynet/contracts";
import { InfoPopover, LiquidGlass } from "@skynet/ui";
import { LiquidGlassRegion } from "@skynet/ui/s1";
import {
    APPEARANCE_OPTIONS,
    formatGlassIntensityLabel,
    WALLPAPER_OPTIONS,
} from "./presentation";
import { wallpaperThumbnailSrc } from "./wallpapers";

const MODE_ICONS: Record<Appearance, typeof SunIcon> = {
    light: SunIcon,
    dark: MoonIcon,
    system: ComputerDesktopIcon,
};

const GLASS_SLIDER_MARKS = [
    { value: GLASS_INTENSITY_MIN, label: "通透" },
    { value: DEFAULT_GLASS_INTENSITY, label: "默认" },
    { value: GLASS_INTENSITY_MAX, label: "厚重" },
];

const REDUCED_TRANSPARENCY_REASON =
    "系统已开启降低透明度或增强对比度，当前以实底显示";

function wallpaperCardStyle(
    wallpaper: Wallpaper,
    dark: boolean,
): CSSProperties {
    const src = wallpaperThumbnailSrc(wallpaper, dark);
    return {
        background: `url("${src}") center / cover no-repeat, var(--wallpaper-${wallpaper})`,
    };
}

function useDataReduceTransparency(): boolean {
    const [active, setActive] = useState(
        () =>
            typeof document !== "undefined" &&
            document.documentElement.dataset.reduceTransparency === "true",
    );
    useEffect(() => {
        if (typeof document === "undefined") return;
        const sync = () =>
            setActive(
                document.documentElement.dataset.reduceTransparency === "true",
            );
        sync();
        if (typeof MutationObserver !== "function") return;
        const observer = new MutationObserver(sync);
        observer.observe(document.documentElement, {
            attributes: true,
            attributeFilter: ["data-reduce-transparency"],
        });
        return () => observer.disconnect();
    }, []);
    return active;
}

export function AppearanceSection({
    preferences,
    compact,
    onChangeAppearance,
    onChangeGlassIntensity,
    onChangeWallpaper,
    onChangeReduceMotion,
}: {
    preferences: Preferences;
    compact: boolean;
    onChangeAppearance: (appearance: Appearance) => void;
    onChangeGlassIntensity: (glassIntensity: number) => Promise<boolean>;
    onChangeWallpaper: (wallpaper: Wallpaper) => void;
    onChangeReduceMotion: (reduceMotion: boolean) => void;
}) {
    const [pickedWallpaper, setPickedWallpaper] = useState<Wallpaper | null>(
        null,
    );
    const savedIntensity = normalizeGlassIntensity(preferences.glassIntensity);
    const [draftIntensity, setDraftIntensity] = useState(savedIntensity);
    const [savingIntensity, setSavingIntensity] = useState(false);
    const draggingRef = useRef(false);
    const pointerGuardActiveRef = useRef(false);
    const cancelledDragRef = useRef(false);
    const pendingCommitRef = useRef(false);
    const mountedRef = useRef(true);
    const detachCancelGuardsRef = useRef<(() => void) | null>(null);
    const inFlightTargetRef = useRef<number | null>(null);
    const queuedTargetRef = useRef<number | null>(null);
    const savedIntensityRef = useRef(savedIntensity);
    savedIntensityRef.current = savedIntensity;
    const onChangeGlassIntensityRef = useRef(onChangeGlassIntensity);
    onChangeGlassIntensityRef.current = onChangeGlassIntensity;

    const detachCancelGuards = useCallback(() => {
        detachCancelGuardsRef.current?.();
        detachCancelGuardsRef.current = null;
        pointerGuardActiveRef.current = false;
    }, []);

    useEffect(() => {
        mountedRef.current = true;
        return () => {
            mountedRef.current = false;
            // Cancel only an unfinished drag gesture; already-committed operations
            // (a pending pointer-release microtask or queuedTargetRef waiting behind
            // an in-flight save) still flush reliably across section switches.
            if (
                (draggingRef.current || pointerGuardActiveRef.current) &&
                !pendingCommitRef.current
            ) {
                cancelledDragRef.current = true;
            }
            draggingRef.current = false;
            detachCancelGuards();
        };
    }, [detachCancelGuards]);

    useEffect(() => {
        if (
            !draggingRef.current &&
            inFlightTargetRef.current === null &&
            queuedTargetRef.current === null
        ) {
            setDraftIntensity(savedIntensity);
        }
    }, [savedIntensity]);

    const systemPrefersDark = useMediaQuery("(prefers-color-scheme: dark)");
    const systemReduced = useMediaQuery("(prefers-reduced-motion: reduce)");
    const mediaReduceTransparency = useMediaQuery(
        "(prefers-reduced-transparency: reduce)",
    );
    const mediaHighContrast = useMediaQuery("(prefers-contrast: more)");
    const dataReduceTransparency = useDataReduceTransparency();
    const transparencyBlocked =
        mediaReduceTransparency || mediaHighContrast || dataReduceTransparency;
    const coarsePointer = useMediaQuery("(pointer: coarse)");
    const ultraNarrow = useMediaQuery("(max-width: 340px)");
    const effectiveDark =
        preferences.appearance === "dark" ||
        (preferences.appearance === "system" && systemPrefersDark);
    const effectiveLabel = effectiveDark ? "深色" : "浅色";

    const cancelActiveDrag = useCallback(() => {
        if (!draggingRef.current && !detachCancelGuardsRef.current) return;
        cancelledDragRef.current = true;
        draggingRef.current = false;
        detachCancelGuards();
        if (mountedRef.current) {
            setDraftIntensity(
                queuedTargetRef.current ??
                    inFlightTargetRef.current ??
                    savedIntensityRef.current,
            );
        }
    }, [detachCancelGuards]);

    const beginPointerDragGuard = useCallback(() => {
        detachCancelGuards();
        cancelledDragRef.current = false;
        pointerGuardActiveRef.current = true;
        const onCancel = () => cancelActiveDrag();
        const onKeyDown = (event: KeyboardEvent) => {
            if (event.key === "Escape") {
                event.preventDefault();
                cancelActiveDrag();
            }
        };
        const onPointerUp = () => {
            window.setTimeout(() => {
                if (!draggingRef.current) detachCancelGuards();
            }, 0);
        };
        window.addEventListener("pointercancel", onCancel, true);
        window.addEventListener("touchcancel", onCancel, true);
        window.addEventListener("blur", onCancel);
        window.addEventListener("keydown", onKeyDown, true);
        window.addEventListener("pointerup", onPointerUp, true);
        detachCancelGuardsRef.current = () => {
            window.removeEventListener("pointercancel", onCancel, true);
            window.removeEventListener("touchcancel", onCancel, true);
            window.removeEventListener("blur", onCancel);
            window.removeEventListener("keydown", onKeyDown, true);
            window.removeEventListener("pointerup", onPointerUp, true);
        };
    }, [cancelActiveDrag, detachCancelGuards]);

    const runSave = (target: number) => {
        inFlightTargetRef.current = target;
        if (mountedRef.current) setSavingIntensity(true);
        void onChangeGlassIntensityRef
            .current(target)
            .catch(() => false)
            .then((ok) => {
                const persisted = ok ? target : savedIntensityRef.current;
                if (ok) savedIntensityRef.current = target;
                const queued = queuedTargetRef.current;
                queuedTargetRef.current = null;
                if (queued !== null && queued !== persisted) {
                    runSave(queued);
                    return;
                }
                inFlightTargetRef.current = null;
                if (!mountedRef.current) return;
                setSavingIntensity(false);
                if (!draggingRef.current) {
                    setDraftIntensity(queued !== null ? queued : persisted);
                }
            });
    };

    const executeCommit = (rawValue: number) => {
        detachCancelGuards();
        draggingRef.current = false;
        if (cancelledDragRef.current) {
            cancelledDragRef.current = false;
            if (mountedRef.current) {
                setDraftIntensity(
                    queuedTargetRef.current ??
                        inFlightTargetRef.current ??
                        savedIntensityRef.current,
                );
            }
            return;
        }
        const next = normalizeGlassIntensity(rawValue);
        if (mountedRef.current) setDraftIntensity(next);
        if (inFlightTargetRef.current !== null) {
            // Serialize at most one latest target behind the active save so fast reverts (e.g. 35 -> 36 -> 35)
            // never early-return against stale savedIntensity and never race out of order.
            queuedTargetRef.current = next;
            return;
        }
        if (next === savedIntensityRef.current) return;
        runSave(next);
    };

    const commitIntensity = (rawValue: number) => {
        if (cancelledDragRef.current) {
            executeCommit(rawValue);
            return;
        }
        if (pointerGuardActiveRef.current) {
            pendingCommitRef.current = true;
            // Let synchronous pointercancel/touchcancel listeners finish in this event turn before committing.
            queueMicrotask(() => {
                pendingCommitRef.current = false;
                executeCommit(rawValue);
            });
            return;
        }
        executeCommit(rawValue);
    };

    const previewSrc = wallpaperThumbnailSrc(
        preferences.wallpaper,
        effectiveDark,
    );

    return (
        <VStack gap={5} width="100%">
            <VStack data-macos-group="true" padding={4} gap={4} width="100%">
                <HStack
                    hAlign="between"
                    vAlign="center"
                    gap={3}
                    wrap="wrap"
                    width="100%"
                >
                    <HStack
                        gap={2}
                        vAlign="center"
                        wrap="wrap"
                        style={{ minWidth: 0 }}
                    >
                        <Heading level={2}>外观模式</Heading>
                        {preferences.appearance === "system" && (
                            <Text
                                type="supporting"
                                color="secondary"
                                data-appearance-effective=""
                            >
                                当前{effectiveLabel}
                            </Text>
                        )}
                    </HStack>
                    <SegmentedControl
                        label="外观模式"
                        size={coarsePointer ? "lg" : compact ? "sm" : "md"}
                        value={preferences.appearance}
                        onChange={(value) =>
                            onChangeAppearance(value as Appearance)
                        }
                    >
                        {APPEARANCE_OPTIONS.map((option) => (
                            <SegmentedControlItem
                                key={option.value}
                                value={option.value}
                                label={option.label}
                                icon={
                                    <Icon
                                        icon={MODE_ICONS[option.value]}
                                        size="sm"
                                    />
                                }
                            />
                        ))}
                    </SegmentedControl>
                </HStack>

                <Divider />

                <VStack gap={3} width="100%" data-glass-intensity-section="">
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                        wrap="wrap"
                        width="100%"
                    >
                        <HStack gap={1.5} vAlign="center" wrap="wrap">
                            <Heading level={2}>液态玻璃</Heading>
                            <Text
                                type="supporting"
                                color="secondary"
                                data-glass-intensity-value=""
                            >
                                {formatGlassIntensityLabel(draftIntensity)}
                            </Text>
                            <InfoPopover label="液态玻璃说明">
                                松手保存后同步更新桌面顶栏、Dock
                                与浮层；系统开启降低透明度或增强对比度时自动退回实底，关闭后恢复已保存设置。
                            </InfoPopover>
                        </HStack>
                        <Button
                            label="恢复默认"
                            variant="ghost"
                            size="sm"
                            isDisabled={
                                transparencyBlocked ||
                                (!savingIntensity &&
                                    draftIntensity ===
                                        DEFAULT_GLASS_INTENSITY &&
                                    savedIntensity === DEFAULT_GLASS_INTENSITY)
                            }
                            onClick={() => {
                                cancelledDragRef.current = false;
                                commitIntensity(DEFAULT_GLASS_INTENSITY);
                            }}
                        />
                    </HStack>

                    <LiquidGlassRegion
                        backgroundSrc={previewSrc}
                        previewIntensity={draftIntensity}
                        className="skynet-glass-preview-stage"
                        data-glass-preview="true"
                        data-glass-blocked={
                            transparencyBlocked ? "true" : "false"
                        }
                        aria-hidden="true"
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                        paddingInline={3}
                        height={76}
                        width="100%"
                        style={{
                            backgroundColor: `var(--wallpaper-${preferences.wallpaper})`,
                        }}
                    >
                        <LiquidGlass
                            vAlign="center"
                            gap={1.5}
                            paddingInline={2}
                            height={30}
                        >
                            <Icon icon={MagnifyingGlassIcon} size="sm" />
                            <Text type="supporting" weight="medium">
                                搜索
                            </Text>
                            {!ultraNarrow && (
                                <Text type="supporting" color="secondary">
                                    ⌘K
                                </Text>
                            )}
                        </LiquidGlass>
                        <LiquidGlass
                            vAlign="center"
                            gap={1.5}
                            paddingInline={2}
                            height={30}
                        >
                            <Icon icon={RectangleStackIcon} size="sm" />
                            <Text type="supporting" weight="medium">
                                桌面胶囊
                            </Text>
                        </LiquidGlass>
                    </LiquidGlassRegion>

                    <VStack
                        width="100%"
                        onPointerDownCapture={() => {
                            if (!transparencyBlocked) beginPointerDragGuard();
                        }}
                        onKeyDownCapture={(event) => {
                            if (event.key !== "Escape") {
                                cancelledDragRef.current = false;
                            }
                        }}
                    >
                        <Slider
                            label="液态玻璃质感"
                            isLabelHidden
                            width="100%"
                            min={GLASS_INTENSITY_MIN}
                            max={GLASS_INTENSITY_MAX}
                            step={1}
                            value={draftIntensity}
                            valueDisplay="none"
                            marks={GLASS_SLIDER_MARKS}
                            isDisabled={transparencyBlocked}
                            disabledMessage={REDUCED_TRANSPARENCY_REASON}
                            onChange={(value: number) => {
                                if (cancelledDragRef.current) return;
                                draggingRef.current = true;
                                setDraftIntensity(
                                    normalizeGlassIntensity(value),
                                );
                            }}
                            onChangeEnd={(value: number) =>
                                commitIntensity(value)
                            }
                        />
                    </VStack>

                    {transparencyBlocked && (
                        <Text type="supporting" color="secondary">
                            {REDUCED_TRANSPARENCY_REASON}
                        </Text>
                    )}
                </VStack>

                <Divider />

                <VStack gap={3} width="100%">
                    <Heading level={2}>桌面壁纸</Heading>
                    <Grid
                        data-wallpaper-choices
                        columns={{ minWidth: 140, max: 3 }}
                        gap={3}
                        width="100%"
                    >
                        {WALLPAPER_OPTIONS.map((option) => {
                            const selected =
                                preferences.wallpaper === option.value;
                            return (
                                <SelectableCard
                                    key={option.value}
                                    className="skynet-wallpaper-card"
                                    label={option.label}
                                    isSelected={selected}
                                    padding={ultraNarrow ? 2 : 0}
                                    elevation={selected ? "low" : "none"}
                                    onChange={() => {
                                        setPickedWallpaper(option.value);
                                        onChangeWallpaper(option.value);
                                    }}
                                >
                                    {ultraNarrow ? (
                                        <HStack
                                            gap={2}
                                            vAlign="center"
                                            hAlign="between"
                                            width="100%"
                                        >
                                            <HStack
                                                gap={2}
                                                vAlign="center"
                                                style={{
                                                    flex: 1,
                                                    minWidth: 0,
                                                }}
                                            >
                                                <HStack
                                                    width={52}
                                                    height={34}
                                                    data-wallpaper-preview
                                                    aria-hidden="true"
                                                    style={{
                                                        ...wallpaperCardStyle(
                                                            option.value,
                                                            effectiveDark,
                                                        ),
                                                        borderRadius:
                                                            "var(--radius-sm)",
                                                        flexShrink: 0,
                                                    }}
                                                />
                                                <Text
                                                    type="label"
                                                    weight={
                                                        selected
                                                            ? "semibold"
                                                            : "medium"
                                                    }
                                                >
                                                    {option.label}
                                                </Text>
                                            </HStack>
                                            {selected && (
                                                <Icon
                                                    icon={CheckIcon}
                                                    size="sm"
                                                    color="info"
                                                    className={
                                                        pickedWallpaper ===
                                                        option.value
                                                            ? "skynet-pop"
                                                            : undefined
                                                    }
                                                />
                                            )}
                                        </HStack>
                                    ) : (
                                        <VStack gap={0} width="100%">
                                            <AspectRatio
                                                ratio={2.1}
                                                children={null}
                                                data-wallpaper-preview
                                                aria-hidden="true"
                                                style={wallpaperCardStyle(
                                                    option.value,
                                                    effectiveDark,
                                                )}
                                            />
                                            <HStack
                                                padding={2}
                                                hAlign="between"
                                                vAlign="center"
                                                gap={1.5}
                                            >
                                                <Text
                                                    type="label"
                                                    weight={
                                                        selected
                                                            ? "semibold"
                                                            : "medium"
                                                    }
                                                >
                                                    {option.label}
                                                </Text>
                                                {selected && (
                                                    <Icon
                                                        icon={CheckIcon}
                                                        size="sm"
                                                        color="info"
                                                        className={
                                                            pickedWallpaper ===
                                                            option.value
                                                                ? "skynet-pop"
                                                                : undefined
                                                        }
                                                    />
                                                )}
                                            </HStack>
                                        </VStack>
                                    )}
                                </SelectableCard>
                            );
                        })}
                    </Grid>
                </VStack>
            </VStack>

            <VStack gap={2} width="100%">
                <HStack data-macos-section-label="true" gap={1} vAlign="center">
                    <Text type="label" weight="semibold" color="secondary">
                        动态效果
                    </Text>
                    <InfoPopover label="动态效果说明">
                        系统开启「减少动态效果」时优先遵循系统设置。
                    </InfoPopover>
                </HStack>
                <VStack data-macos-group="true" padding={4} width="100%">
                    <Switch
                        label="减少动态效果"
                        description={
                            systemReduced
                                ? "已遵循系统设置"
                                : "关闭缩放和位移动画"
                        }
                        labelPosition="start"
                        labelSpacing="spread"
                        value={preferences.reduceMotion}
                        onChange={onChangeReduceMotion}
                    />
                </VStack>
            </VStack>
        </VStack>
    );
}
