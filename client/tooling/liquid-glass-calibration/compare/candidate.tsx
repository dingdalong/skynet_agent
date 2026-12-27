import React, { useLayoutEffect, useRef } from "react";
import { LayerProvider, Theme } from "@astryxdesign/core";
import { InternationalizationProvider } from "@astryxdesign/core/i18n";
import chinese from "@astryxdesign/core/locales/zh-CN.generated.js";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";
import type { HostSnapshot, Preferences, Wallpaper } from "@skynet/contracts";
import { applyDocumentGlassIntensity } from "@skynet/ui";
import { Launchers } from "../../../packages/workspace/src/Launchers";
import { dockShellWidth } from "../../../packages/workspace/src/launcherLayout";
import { AppearanceSection } from "../../../builtins/settings/src/AppearanceSection";

export type CandidateDVariant = "d-token" | "d-scrim";

export interface CandidateSceneDescriptor {
    readonly id: string;
    readonly kind: "wallpaper" | "stress" | "optics";
    readonly wallpaper: Wallpaper;
    readonly appearance: "light" | "dark";
    readonly bgFile: string;
}

export interface CandidateViewportDescriptor {
    readonly id: "wide" | "narrow";
    readonly width: number;
    readonly height: number;
    readonly compact: boolean;
    readonly layoutTier: "wide" | "narrow";
    readonly windowControlsEndPx: number;
}

export const HELD_OUT_WALLPAPER_ID: Wallpaper = "dusk";

export const CANDIDATE_VARIANTS: readonly {
    readonly id: CandidateDVariant;
    readonly label: string;
    readonly singleFactorDescription: string;
}[] = [
    {
        id: "d-token",
        label: "D1 前景令牌增强 (Astryx)",
        singleFactorDescription:
            "复用正式 S1 (35) 与正式组件，仅将顶栏及设置预览胶囊内次要文字（⌘K）从 color-text-secondary 切换为 Astryx 主前景语义令牌 var(--color-text-primary)，零着色器改动、零 Dock 改动。",
    },
    {
        id: "d-scrim",
        label: "D2 顶栏局部衬底增强",
        singleFactorDescription:
            "复用正式 S1 (35) 与正式组件，仅对顶栏及设置预览激活态玻璃胶囊叠加单层 Astryx 语义表面轻衬底（浅色 44% / 深色 52% --color-background-surface），保留 S1 边缘折射，不改全局强度与 Dock 默认值。",
    },
];

/**
 * Renders the formal <Launchers /> surface with ONE isolated Candidate D enhancement factor applied
 * via scoped data attribute (`data-compare-candidate="d-token" | "d-scrim"`).
 * Zero product code changes, zero extra WebGL contexts, Dock untouched.
 */
export function CandidateDesktopView({
    variant,
    scene,
    viewport,
    snapshot,
    layer,
    motionDx,
    dockExtraWidth,
    reduceTransparency = false,
    reduceMotion = true,
}: {
    variant: CandidateDVariant;
    scene: CandidateSceneDescriptor;
    viewport: CandidateViewportDescriptor;
    snapshot: HostSnapshot;
    layer: "full" | "backdrop" | "mask";
    motionDx: number;
    dockExtraWidth: number;
    reduceTransparency?: boolean;
    reduceMotion?: boolean;
}) {
    const wrapRef = useRef<HTMLDivElement>(null);

    // Synchronously set stress-chart override before <Launchers /> renders.
    (
        window as unknown as { __compareWallpaperOverride?: string | null }
    ).__compareWallpaperOverride =
        scene.kind !== "wallpaper" ? `./${scene.bgFile}` : null;

    useLayoutEffect(() => {
        const root = document.documentElement;
        root.dataset.theme = scene.appearance;
        root.style.setProperty(
            "--window-controls-end",
            `${viewport.windowControlsEndPx + motionDx}px`,
        );
        if (reduceTransparency) {
            root.dataset.reduceTransparency = "true";
        } else {
            delete root.dataset.reduceTransparency;
        }
        if (reduceMotion) {
            root.dataset.reduceMotion = "true";
        } else {
            delete root.dataset.reduceMotion;
        }
        applyDocumentGlassIntensity(35);
    }, [scene, viewport, motionDx, reduceTransparency, reduceMotion]);

    useLayoutEffect(() => {
        if (!wrapRef.current) return;
        const dockEl = wrapRef.current.querySelector<HTMLElement>(
            '[data-drop-area="dock"]',
        );
        if (dockEl) {
            const baseW = dockShellWidth(3, viewport.layoutTier);
            dockEl.style.width = `${baseW + dockExtraWidth}px`;
        }
    }, [dockExtraWidth, viewport.layoutTier]);

    return (
        <div
            ref={wrapRef}
            data-compare-stage-root="true"
            data-compare-layer={layer}
            data-compare-candidate={variant}
            style={{
                width: viewport.width,
                height: viewport.height,
                overflow: "hidden",
                position: "relative",
            }}
        >
            <Theme theme={neutralTheme} mode={scene.appearance}>
                <InternationalizationProvider
                    locale="zh-CN"
                    messages={{ "zh-CN": chinese }}
                >
                    <LayerProvider>
                        <Launchers
                            key={`${variant}-${scene.id}-${viewport.id}`}
                            snapshot={snapshot}
                            execute={async () => true}
                            compact={viewport.compact}
                            layoutTier={viewport.layoutTier}
                            onOpenPalette={() => {}}
                            onRequestLogout={() => {}}
                        />
                    </LayerProvider>
                </InternationalizationProvider>
            </Theme>
        </div>
    );
}

/**
 * Renders the formal Settings <AppearanceSection /> (76px preview + 480x270 thumbnail)
 * under the same scoped Candidate D attribute to audit desktop-vs-settings consistency
 * and accessibility fallbacks without mixing Settings previews into desktop coordinate rankings.
 */
export function CandidateSettingsPreviewView({
    variant,
    wallpaper,
    appearance,
    reduceTransparency = false,
    reduceMotion = false,
    highContrastSimulated = false,
}: {
    variant: CandidateDVariant | "a-35";
    wallpaper: Wallpaper;
    appearance: "light" | "dark";
    reduceTransparency?: boolean;
    reduceMotion?: boolean;
    highContrastSimulated?: boolean;
}) {
    useLayoutEffect(() => {
        const root = document.documentElement;
        root.dataset.theme = appearance;
        if (reduceTransparency || highContrastSimulated) {
            root.dataset.reduceTransparency = "true";
        } else {
            delete root.dataset.reduceTransparency;
        }
        if (reduceMotion) {
            root.dataset.reduceMotion = "true";
        } else {
            delete root.dataset.reduceMotion;
        }
        applyDocumentGlassIntensity(35);
    }, [appearance, reduceTransparency, reduceMotion, highContrastSimulated]);

    const prefs: Preferences = {
        appearance,
        wallpaper,
        reduceMotion,
        glassIntensity: 35,
    };

    return (
        <div
            data-compare-settings-audit="true"
            data-compare-candidate={variant === "a-35" ? undefined : variant}
            style={{
                width: 680,
                padding: 20,
                backgroundColor: appearance === "dark" ? "#1b1b1b" : "#f1f1f1",
            }}
        >
            <Theme theme={neutralTheme} mode={appearance}>
                <InternationalizationProvider
                    locale="zh-CN"
                    messages={{ "zh-CN": chinese }}
                >
                    <LayerProvider>
                        <AppearanceSection
                            preferences={prefs}
                            compact={false}
                            onChangeAppearance={() => {}}
                            onChangeGlassIntensity={async () => true}
                            onChangeWallpaper={() => {}}
                            onChangeReduceMotion={() => {}}
                        />
                    </LayerProvider>
                </InternationalizationProvider>
            </Theme>
        </div>
    );
}
