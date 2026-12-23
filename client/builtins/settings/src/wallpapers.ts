import type { Wallpaper } from "@skynet/contracts";
import coastDark from "./wallpapers/coast-dark.webp?inline";
import coastLight from "./wallpapers/coast-light.webp?inline";
import duskDark from "./wallpapers/dusk-dark.webp?inline";
import duskLight from "./wallpapers/dusk-light.webp?inline";
import forestDark from "./wallpapers/forest-dark.webp?inline";
import forestLight from "./wallpapers/forest-light.webp?inline";

const WALLPAPER_THUMBNAILS: Record<Wallpaper, { light: string; dark: string }> =
    {
        coast: { light: coastLight, dark: coastDark },
        dusk: { light: duskLight, dark: duskDark },
        forest: { light: forestLight, dark: forestDark },
    };

export function wallpaperThumbnailSrc(
    wallpaper: Wallpaper,
    dark: boolean,
): string {
    const entry = WALLPAPER_THUMBNAILS[wallpaper] ?? WALLPAPER_THUMBNAILS.coast;
    return dark ? entry.dark : entry.light;
}
