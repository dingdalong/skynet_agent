export const STORE_CATEGORIES: readonly string[];
export const MIN_DESCRIPTION_CHARS: number;
export const MAX_DESCRIPTION_CHARS: number;
export const MIN_INTRODUCTION_CHARS: number;
export const MAX_INTRODUCTION_CHARS: number;
export const MIN_RELEASE_NOTES_CHARS: number;
export const MAX_RELEASE_NOTES_CHARS: number;
export const ICON_MIN_PX: number;
export const ICON_MAX_PX: number;
export const ICON_MAX_BYTES: number;
export const SCREENSHOT_MIN_COUNT: number;
export const SCREENSHOT_MAX_COUNT: number;
export const SCREENSHOT_MAX_BYTES: number;
export const SCREENSHOT_MIN_SHORT_PX: number;
export const SCREENSHOT_MIN_LONG_PX: number;
export const SCREENSHOT_MAX_LONG_PX: number;
export const SCREENSHOT_MIN_RATIO: number;
export const SCREENSHOT_MAX_RATIO: number;

export interface ImageInfo {
    format: "png" | "webp" | "jpeg";
    mime: "image/png" | "image/webp" | "image/jpeg";
    width: number;
    height: number;
}

export interface ReleaseReadiness {
    ready: boolean;
    missing: string[];
}

export function isValidStoreCategory(value: unknown): boolean;
export function isValidStorePath(relPath: unknown): boolean;
export function inspectImageBuffer(input: Uint8Array | Buffer): ImageInfo;
export function validateIconBuffer(
    buf: Uint8Array | Buffer,
    relPath?: string,
): ImageInfo;
export function validateScreenshotBuffer(
    buf: Uint8Array | Buffer,
    relPath?: string,
): ImageInfo;
export function checkReleaseReadiness(
    manifest: Record<string, unknown>,
): ReleaseReadiness;
export function validateStoreManifest(
    manifest: Record<string, unknown>,
    clientDir: string,
    options?: { strict?: boolean },
): Promise<{ assetPaths: string[]; readiness: ReleaseReadiness }>;
