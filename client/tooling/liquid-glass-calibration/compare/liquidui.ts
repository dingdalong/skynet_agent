/**
 * Isolated loader & lifecycle wrapper for upstream prebuilt LiquidUI (Leo66Gao/Liquid-Glass).
 * - Loaded strictly via runtime ESM import from an isolated local test-artifact URL so product bundles
 *   never reference or bundle third-party code.
 * - Exposes explicit mount, drawn-settlement, telemetry snapshot, frame-completion subscription,
 *   and zero-leak teardown.
 */

export type LiquidUIMaterial = "regular" | "clear";
export type LiquidUIAppearance = "light" | "dark";

export interface LiquidUITelemetryCounter {
    readonly count: number;
    readonly ms: number;
}

export type LiquidUITelemetryCounters = Record<
    string,
    LiquidUITelemetryCounter
>;

export interface LiquidUITelemetryReport {
    readonly at: number;
    readonly intervalMs: number;
    readonly counters: LiquidUITelemetryCounters;
}

export interface LiquidUITelemetry {
    readonly enabled: boolean;
    subscribe(listener: (report: LiquidUITelemetryReport) => void): () => void;
    subscribeWorker(
        listener: (counters: LiquidUITelemetryCounters) => void,
    ): () => void;
    subscribeFrames(
        listener: (at: number, redrawn: readonly number[]) => void,
    ): () => void;
    setEnabled(enabled: boolean): void;
}

export interface LiquidUISurfaceHandle {
    readonly id: number;
    readonly element: HTMLElement;
    readonly tone: LiquidUIAppearance;
    remove(): void;
}

export interface LiquidUIScene {
    readonly root: HTMLElement;
    readonly telemetry: LiquidUITelemetry;
    readonly material: LiquidUIMaterial;
    readonly appearance: LiquidUIAppearance;
    readonly platform: string;
    readonly error: string | null;
    addSurface(
        element: HTMLElement,
        options?: {
            readonly radius?: "capsule" | number;
            readonly material?: LiquidUIMaterial;
            readonly smoothing?: number;
            readonly adaptive?: boolean;
            readonly roomy?: boolean;
        },
    ): LiquidUISurfaceHandle;
    invalidate(element?: Element): void;
    requestFrame(): void;
    drawn(): Promise<void>;
    destroy(): void;
}

interface LiquidUIModule {
    createGlassScene(options?: {
        readonly root?: HTMLElement;
        readonly material?: LiquidUIMaterial;
        readonly appearance?: LiquidUIAppearance | "auto";
        readonly tintAmount?: "clear" | "default" | "tinted" | number;
        readonly telemetry?: boolean;
        readonly adaptive?: boolean;
        readonly toneFlips?: boolean | "auto";
        readonly platform?: "mac" | "ios" | "auto";
        readonly specular?: boolean;
    }): LiquidUIScene;
}

export interface LiquidUISurfaceTarget {
    readonly id: string;
    readonly element: HTMLElement;
    readonly radius: "capsule" | number;
    readonly roomy?: boolean;
}

export interface LiquidUIMark {
    readonly name: string;
    readonly startTimeMs: number;
}

export interface LiquidUIDiagnostics {
    readonly error: string | null;
    readonly platform: string;
    readonly material: LiquidUIMaterial;
    readonly appearance: LiquidUIAppearance;
    readonly canvasCount: number;
    readonly enteredCount: number;
    readonly surfaceCount: number;
    readonly tones: Record<string, string>;
    readonly marks: LiquidUIMark[];
    readonly telemetryTotals: LiquidUITelemetryCounters;
    readonly workerTotals: LiquidUITelemetryCounters;
    readonly frameCallbacks: number;
}

export interface MountedLiquidUIScene {
    readonly scene: LiquidUIScene;
    readonly handles: Map<string, LiquidUISurfaceHandle>;
    waitDrawn(timeoutMs?: number): Promise<{ settled: boolean; ms: number }>;
    resetCounters(): void;
    getFrameTimestamps(): number[];
    getDiagnostics(): LiquidUIDiagnostics;
    destroy(): { remainingCanvases: number };
}

const moduleCache = new Map<string, Promise<LiquidUIModule>>();

// Dynamic ESM import evaluated via Function so esbuild never statically bundles external artifacts.
const dynamicImport = new Function(
    "specifier",
    "return import(specifier);",
) as (specifier: string) => Promise<unknown>;

export async function loadLiquidUIModule(
    moduleUrl: string,
): Promise<LiquidUIModule> {
    let pending = moduleCache.get(moduleUrl);
    if (!pending) {
        pending = dynamicImport(moduleUrl).then((mod) => {
            const typed = mod as Partial<LiquidUIModule>;
            if (typeof typed.createGlassScene !== "function") {
                throw new Error(
                    `LiquidUI module at ${moduleUrl} missing createGlassScene export`,
                );
            }
            return typed as LiquidUIModule;
        });
        moduleCache.set(moduleUrl, pending);
    }
    return pending;
}

function mergeCounters(
    target: Record<string, { count: number; ms: number }>,
    delta: LiquidUITelemetryCounters,
): void {
    for (const [key, val] of Object.entries(delta)) {
        const prev = target[key];
        if (prev) {
            prev.count += val.count;
            prev.ms += val.ms;
        } else {
            target[key] = { count: val.count, ms: val.ms };
        }
    }
}

export async function mountLiquidUIScene(options: {
    readonly moduleUrl: string;
    readonly root: HTMLElement;
    readonly material: LiquidUIMaterial;
    readonly appearance: LiquidUIAppearance;
    readonly targets: readonly LiquidUISurfaceTarget[];
    readonly telemetry?: boolean;
}): Promise<MountedLiquidUIScene> {
    const mod = await loadLiquidUIModule(options.moduleUrl);

    // Clear prior liquid-glass marks so cold-start timings remain scoped to this mount.
    if (typeof performance !== "undefined" && performance.clearMarks) {
        for (const entry of performance.getEntriesByType("mark")) {
            if (entry.name.startsWith("liquid-glass:")) {
                performance.clearMarks(entry.name);
            }
        }
    }

    const scene = mod.createGlassScene({
        root: options.root,
        material: options.material,
        appearance: options.appearance,
        tintAmount: "default",
        platform: "mac",
        adaptive: true,
        toneFlips: "auto",
        specular: false,
        telemetry: options.telemetry ?? true,
    });

    const telemetryTotals: Record<string, { count: number; ms: number }> = {};
    const workerTotals: Record<string, { count: number; ms: number }> = {};
    const frameTimestamps: number[] = [];

    const unsubTelemetry = scene.telemetry.subscribe((report) => {
        mergeCounters(telemetryTotals, report.counters);
    });
    const unsubWorker = scene.telemetry.subscribeWorker((counters) => {
        mergeCounters(workerTotals, counters);
    });
    const unsubFrames = scene.telemetry.subscribeFrames((at, redrawn) => {
        if (redrawn.length > 0) {
            frameTimestamps.push(at);
        }
    });

    const handles = new Map<string, LiquidUISurfaceHandle>();
    for (const t of options.targets) {
        const handle = scene.addSurface(t.element, {
            radius: t.radius,
            material: options.material,
            adaptive: true,
            roomy: t.roomy ?? false,
        });
        handles.set(t.id, handle);
    }

    const waitDrawn = async (
        timeoutMs = 8000,
    ): Promise<{ settled: boolean; ms: number }> => {
        const t0 = performance.now();
        let settled = false;
        await Promise.race([
            scene.drawn().then(() => {
                settled = true;
            }),
            new Promise<void>((resolve) => {
                window.setTimeout(resolve, timeoutMs);
            }),
        ]);
        return { settled, ms: Number((performance.now() - t0).toFixed(2)) };
    };

    const resetCounters = () => {
        for (const key of Object.keys(telemetryTotals)) {
            delete telemetryTotals[key];
        }
        for (const key of Object.keys(workerTotals)) {
            delete workerTotals[key];
        }
        frameTimestamps.length = 0;
    };

    const getDiagnostics = (): LiquidUIDiagnostics => {
        const tones: Record<string, string> = {};
        let enteredCount = 0;
        for (const [id, h] of handles.entries()) {
            tones[id] =
                h.element.getAttribute("data-lg-tone") ?? h.tone ?? "unknown";
            if (h.element.hasAttribute("data-lg-entered")) {
                enteredCount += 1;
            }
        }
        const marks: LiquidUIMark[] = performance
            .getEntriesByType("mark")
            .filter((m) => m.name.startsWith("liquid-glass:"))
            .map((m) => ({
                name: m.name,
                startTimeMs: Number(m.startTime.toFixed(2)),
            }));
        const canvasCount = options.root.querySelectorAll(
            "canvas[data-lg-canvas]",
        ).length;
        return {
            error: scene.error,
            platform: scene.platform,
            material: options.material,
            appearance: options.appearance,
            canvasCount,
            enteredCount,
            surfaceCount: handles.size,
            tones,
            marks,
            telemetryTotals: JSON.parse(JSON.stringify(telemetryTotals)),
            workerTotals: JSON.parse(JSON.stringify(workerTotals)),
            frameCallbacks: frameTimestamps.length,
        };
    };

    const destroy = (): { remainingCanvases: number } => {
        unsubTelemetry();
        unsubWorker();
        unsubFrames();
        for (const h of handles.values()) {
            try {
                h.remove();
            } catch {
                // Ignore if already removed during teardown.
            }
        }
        handles.clear();
        scene.destroy();
        const remainingCanvases = document.querySelectorAll(
            "canvas[data-lg-canvas]",
        ).length;
        return { remainingCanvases };
    };

    return {
        scene,
        handles,
        waitDrawn,
        resetCounters,
        getFrameTimestamps: () => [...frameTimestamps],
        getDiagnostics,
        destroy,
    };
}
