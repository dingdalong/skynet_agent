import { useState, type CSSProperties } from "react";
import {
    AspectRatio,
    Divider,
    Grid,
    Heading,
    HStack,
    Icon,
    SegmentedControl,
    SegmentedControlItem,
    SelectableCard,
    Switch,
    Text,
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    CheckIcon,
    ComputerDesktopIcon,
    MoonIcon,
    SunIcon,
} from "@heroicons/react/24/outline";
import type { Appearance, Preferences, Wallpaper } from "@skynet/contracts";
import { APPEARANCE_OPTIONS, WALLPAPER_OPTIONS } from "./presentation";

const MODE_ICONS: Record<Appearance, typeof SunIcon> = {
    light: SunIcon,
    dark: MoonIcon,
    system: ComputerDesktopIcon,
};

function wallpaperPreviewStyle(
    wallpaper: Wallpaper,
    dark: boolean,
): CSSProperties {
    const mode = dark ? "dark" : "light";
    return {
        background: `url("./wallpapers/${wallpaper}-${mode}.webp") center / cover no-repeat, var(--wallpaper-${wallpaper})`,
    };
}

export function AppearanceSection({
    preferences,
    compact,
    onChangeAppearance,
    onChangeWallpaper,
    onChangeReduceMotion,
}: {
    preferences: Preferences;
    compact: boolean;
    onChangeAppearance: (appearance: Appearance) => void;
    onChangeWallpaper: (wallpaper: Wallpaper) => void;
    onChangeReduceMotion: (reduceMotion: boolean) => void;
}) {
    const [pickedWallpaper, setPickedWallpaper] = useState<Wallpaper | null>(
        null,
    );
    const systemPrefersDark = useMediaQuery("(prefers-color-scheme: dark)");
    const systemReduced = useMediaQuery("(prefers-reduced-motion: reduce)");
    const coarsePointer = useMediaQuery("(pointer: coarse)");
    const ultraNarrow = useMediaQuery("(max-width: 340px)");
    const effectiveDark =
        preferences.appearance === "dark" ||
        (preferences.appearance === "system" && systemPrefersDark);
    const effectiveLabel = effectiveDark ? "深色" : "浅色";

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
