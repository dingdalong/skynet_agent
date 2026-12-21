import type { CSSProperties } from "react";
import type { Wallpaper } from "@skynet/contracts";
import coastDark from "./artwork/coast-dark.webp";
import coastLight from "./artwork/coast-light.webp";
import duskDark from "./artwork/dusk-dark.webp";
import duskLight from "./artwork/dusk-light.webp";
import forestDark from "./artwork/forest-dark.webp";
import forestLight from "./artwork/forest-light.webp";

const WALLPAPER_ARTWORK: Record<Wallpaper, { light: string; dark: string }> = {
    coast: { light: coastLight, dark: coastDark },
    dusk: { light: duskLight, dark: duskDark },
    forest: { light: forestLight, dark: forestDark },
};

export function wallpaperArtworkSrc(
    wallpaper: Wallpaper,
    dark: boolean,
): string {
    const entry = WALLPAPER_ARTWORK[wallpaper] ?? WALLPAPER_ARTWORK.coast;
    return dark ? entry.dark : entry.light;
}

export function wallpaperBackgroundStyle(
    wallpaper: Wallpaper,
    dark: boolean,
): CSSProperties {
    const src = wallpaperArtworkSrc(wallpaper, dark);
    return {
        backgroundColor: "var(--color-background-body)",
        backgroundImage: `url("${src}"), var(--wallpaper-${wallpaper})`,
        backgroundSize: "cover",
        backgroundPosition: "center",
        backgroundRepeat: "no-repeat",
    };
}
