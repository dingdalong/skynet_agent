import { useEffect, useRef, useState, type CSSProperties } from "react";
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
import {
    APPEARANCE_OPTIONS,
    formatGlassIntensityLabel,
    resolveGlassPreviewVars,
    WALLPAPER_OPTIONS,
} from "./presentation";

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
    "系统已开启降低透明度或增强对比度，当前以实底显示；关闭后将自动恢复已保存的质感设置";

function wallpaperPreviewStyle(
    wallpaper: Wallpaper,
    dark: boolean,
): CSSProperties {
    const mode = dark ? "dark" : "light";
    return {
        background: `url("./wallpapers/${wallpaper}-${mode}.webp") center / cover no-repeat, var(--wallpaper-${wallpaper})`,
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
    const commitSeqRef = useRef(0);
    const savedIntensityRef = useRef(savedIntensity);
    savedIntensityRef.current = savedIntensity;

    useEffect(() => {
        if (!draggingRef.current && !savingIntensity) {
            setDraftIntensity(savedIntensity);
        }
    }, [savedIntensity, savingIntensity]);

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

    const commitIntensity = (rawValue: number) => {
        const next = normalizeGlassIntensity(rawValue);
        draggingRef.current = false;
        setDraftIntensity(next);
        if (next === savedIntensityRef.current) return;
        const seq = ++commitSeqRef.current;
        setSavingIntensity(true);
        void onChangeGlassIntensity(next).then((ok) => {
            if (commitSeqRef.current !== seq) return;
            setSavingIntensity(false);
            if (!ok) {
                setDraftIntensity(savedIntensityRef.current);
            }
        });
    };

    const previewVars = resolveGlassPreviewVars(draftIntensity);
    const previewStyle = {
        ...wallpaperPreviewStyle(preferences.wallpaper, effectiveDark),
        "--skynet-preview-alpha-light": previewVars.alphaLight,
        "--skynet-preview-alpha-dark": previewVars.alphaDark,
        "--skynet-preview-blur": previewVars.blur,
        "--skynet-preview-rim-light": previewVars.rimLight,
        "--skynet-preview-rim-dark": previewVars.rimDark,
    } as CSSProperties;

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
                    <VStack gap={0.5} style={{ minWidth: 0 }}>
                        <Heading level={2}>外观模式</Heading>
                        {preferences.appearance === "system" && (
                            <Text type="supporting" color="secondary">
                                当前跟随系统：{effectiveLabel}
                            </Text>
                        )}
                    </VStack>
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
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            <Heading level={2}>液态玻璃</Heading>
                            <Text
                                type="supporting"
                                color="secondary"
                                data-glass-intensity-value=""
                            >
                                {formatGlassIntensityLabel(draftIntensity)}
                            </Text>
                        </HStack>
                        <Button
                            label="恢复默认"
                            variant="ghost"
                            size="sm"
                            isDisabled={
                                transparencyBlocked ||
                                savingIntensity ||
                                (draftIntensity === DEFAULT_GLASS_INTENSITY &&
                                    savedIntensity === DEFAULT_GLASS_INTENSITY)
                            }
                            onClick={() =>
                                commitIntensity(DEFAULT_GLASS_INTENSITY)
                            }
                        />
                    </HStack>

                    <HStack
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
                        width="100%"
                        style={previewStyle}
                    >
                        <HStack
                            className="skynet-glass-preview-pill"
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
                        </HStack>
                        <HStack
                            className="skynet-glass-preview-pill"
                            vAlign="center"
                            gap={1.5}
                            paddingInline={2}
                            height={30}
                        >
                            <Icon icon={RectangleStackIcon} size="sm" />
                            <Text type="supporting" weight="medium">
                                桌面胶囊
                            </Text>
                        </HStack>
                    </HStack>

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
                            draggingRef.current = true;
                            setDraftIntensity(normalizeGlassIntensity(value));
                        }}
                        onChangeEnd={(value: number) => commitIntensity(value)}
                    />

                    <Text type="supporting" color="secondary">
                        {transparencyBlocked
                            ? REDUCED_TRANSPARENCY_REASON
                            : "松手保存后同步更新桌面顶栏、Dock 与宿主浮层；实时预览为轻量磨砂近似效果"}
                    </Text>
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
                                                        ...wallpaperPreviewStyle(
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
                                                style={wallpaperPreviewStyle(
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
                <Text
                    data-macos-section-label="true"
                    type="label"
                    weight="semibold"
                    color="secondary"
                >
                    动态效果
                </Text>
                <VStack data-macos-group="true" padding={4} width="100%">
                    <Switch
                        label="减少动态效果"
                        description={
                            systemReduced
                                ? "系统已开启减少动态效果，当前优先遵循系统设置"
                                : "关闭缩放和位移动画，系统开启减少动态效果时优先遵循系统设置"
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
