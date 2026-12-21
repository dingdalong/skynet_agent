import { useState, type CSSProperties } from "react";
import {
    AspectRatio,
    Badge,
    Card,
    Grid,
    Heading,
    HStack,
    Icon,
    SegmentedControl,
    SegmentedControlItem,
    SelectableCard,
    StatusDot,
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
import {
    APPEARANCE_OPTIONS,
    WALLPAPER_OPTIONS,
    wallpaperMeta,
} from "./presentation";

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
    const activeWallpaper = wallpaperMeta(preferences.wallpaper);
    const effectiveDark =
        preferences.appearance === "dark" ||
        (preferences.appearance === "system" && systemPrefersDark);
    const effectiveLabel = effectiveDark ? "深色" : "浅色";

    return (
        <VStack gap={4} width="100%">
            <Card padding={0} elevation="low" width="100%">
                <VStack
                    padding={compact ? 3 : 4}
                    gap={3}
                    width="100%"
                    aria-hidden="true"
                    style={wallpaperPreviewStyle(
                        preferences.wallpaper,
                        effectiveDark,
                    )}
                >
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                        wrap="wrap"
                    >
                        <Card padding={2} elevation="med">
                            <HStack gap={2} vAlign="center">
                                <StatusDot
                                    variant={
                                        effectiveDark ? "accent" : "success"
                                    }
                                    label={effectiveLabel}
                                />
                                <Text type="label" weight="semibold" size="sm">
                                    {activeWallpaper.label} · {effectiveLabel}
                                </Text>
                            </HStack>
                        </Card>
                        <Card padding={1.5} elevation="med">
                            <HStack gap={1.5} vAlign="center">
                                <StatusDot variant="accent" label="Agent" />
                                <StatusDot variant="success" label="应用中心" />
                                <StatusDot variant="neutral" label="设置" />
                            </HStack>
                        </Card>
                    </HStack>
                </VStack>
            </Card>

            <Card padding={4} width="100%">
                <VStack gap={3}>
                    <Heading level={2}>外观模式</Heading>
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
                </VStack>
            </Card>

            <Card padding={4} width="100%">
                <VStack gap={3}>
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
                                    label={option.label}
                                    isSelected={selected}
                                    padding={0}
                                    elevation={selected ? "low" : "none"}
                                    onChange={() => {
                                        setPickedWallpaper(option.value);
                                        onChangeWallpaper(option.value);
                                    }}
                                >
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
                                                    color="accent"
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
                                </SelectableCard>
                            );
                        })}
                    </Grid>
                </VStack>
            </Card>

            <Card padding={4} width="100%">
                <VStack gap={2}>
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                        wrap="wrap"
                    >
                        <HStack gap={2} vAlign="center">
                            <Heading level={2}>动态效果</Heading>
                            <Badge
                                variant={
                                    systemReduced
                                        ? "info"
                                        : preferences.reduceMotion
                                          ? "success"
                                          : "neutral"
                                }
                                label={
                                    systemReduced
                                        ? "系统优先"
                                        : preferences.reduceMotion
                                          ? "已减少"
                                          : "标准"
                                }
                            />
                        </HStack>
                    </HStack>
                    <Switch
                        label="减少动态效果"
                        description="关闭缩放和位移动画（系统设置优先）"
                        labelPosition="start"
                        labelSpacing="spread"
                        value={preferences.reduceMotion}
                        onChange={onChangeReduceMotion}
                    />
                </VStack>
            </Card>
        </VStack>
    );
}
