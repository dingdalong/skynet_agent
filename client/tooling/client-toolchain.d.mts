import type { ReleaseReadiness } from "./store-assets.mjs";

export function formatStoreReadinessHint(readiness: ReleaseReadiness): string;

export function validateManifest(
    clientDir: string,
    options?: { strict?: boolean },
): Promise<{
    manifest: Record<string, unknown>;
    storeResult: { assetPaths: string[]; readiness: ReleaseReadiness };
}>;
