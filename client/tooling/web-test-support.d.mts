export function parseTimeoutScale(raw?: string): number;
export const TEST_TIMEOUT_SCALE: number;
export const TEST_TIMEOUTS: Readonly<{
    ui: number;
    sync: number;
    rollout: number;
    liveModel: number;
}>;
export const RECOVERABLE_SURFACE_TIMEOUT_TITLE: string;
export function logTimeoutScaleOnce(): void;
export function createBrowserContext(browser: unknown): Promise<unknown>;
export function readSurfaceErrorTitle(
    page: unknown,
    appId: string,
): Promise<string | null>;
export function waitOrSurfaceError<T>(
    page: unknown,
    appId: string,
    target: Promise<T> | ((signal: AbortSignal) => Promise<T>),
    label: string,
    options?: { timeout?: number; pollMs?: number },
): Promise<T>;
export function waitAppSnapshot<T>(
    page: unknown,
    title: string,
    predicate: (snapshot: unknown) => T | Promise<T>,
    label: string,
    options?: { timeout?: number; signal?: AbortSignal; appId?: string },
): Promise<T>;
