import { useCallback, useEffect, useMemo, useState } from "react";
import { requestRaw } from "@skynet/app-sdk";

type CacheEntry = {
    url: string;
    isBlob: boolean;
    refs: number;
};

const MAX_CACHE_ENTRIES = 48;
const assetCache = new Map<string, CacheEntry>();
const inflightRequests = new Map<
    string,
    Promise<{ url: string; isBlob: boolean }>
>();

function cacheKeyOf(appId: string, digest: string, path: string): string {
    return `${appId}:${digest}:${path}`;
}

function evictCacheIfNeeded(protectedKey?: string) {
    if (assetCache.size <= MAX_CACHE_ENTRIES) return;
    for (const [key, entry] of assetCache.entries()) {
        if (assetCache.size <= MAX_CACHE_ENTRIES) break;
        if (key === protectedKey || entry.refs > 0) continue;
        assetCache.delete(key);
        if (entry.isBlob) {
            URL.revokeObjectURL(entry.url);
        }
    }
}

function retainEntry(key: string): CacheEntry | undefined {
    const entry = assetCache.get(key);
    if (!entry) return undefined;
    // Refresh LRU order.
    assetCache.delete(key);
    entry.refs += 1;
    assetCache.set(key, entry);
    return entry;
}

function releaseEntry(key: string) {
    const entry = assetCache.get(key);
    if (!entry) return;
    entry.refs = Math.max(0, entry.refs - 1);
    evictCacheIfNeeded();
}

async function fetchCatalogAsset(
    appId: string,
    digest: string,
    path: string,
): Promise<{ url: string; isBlob: boolean }> {
    const key = cacheKeyOf(appId, digest, path);
    const existing = assetCache.get(key);
    if (existing) {
        return { url: existing.url, isBlob: existing.isBlob };
    }
    let promise = inflightRequests.get(key);
    if (!promise) {
        promise = requestRaw("app-center.asset", {
            appId,
            digest,
            path,
        })
            .then((raw) => {
                if (raw.blob instanceof Blob) {
                    return {
                        url: URL.createObjectURL(raw.blob),
                        isBlob: true,
                    };
                }
                if (typeof raw.url === "string" && raw.url.length > 0) {
                    return { url: raw.url, isBlob: false };
                }
                throw new Error("宿主未返回有效的展示素材地址");
            })
            .then((resolved) => {
                const already = assetCache.get(key);
                if (already) {
                    if (resolved.isBlob) URL.revokeObjectURL(resolved.url);
                    return { url: already.url, isBlob: already.isBlob };
                }
                assetCache.set(key, {
                    url: resolved.url,
                    isBlob: resolved.isBlob,
                    refs: 0,
                });
                evictCacheIfNeeded(key);
                return resolved;
            })
            .finally(() => {
                if (inflightRequests.get(key) === promise) {
                    inflightRequests.delete(key);
                }
            });
        inflightRequests.set(key, promise);
    }
    return promise;
}

export interface CatalogAssetState {
    url?: string;
    loading: boolean;
    error: string | null;
    retry: () => void;
}

export function useCatalogAsset(
    appId?: string,
    digest?: string,
    path?: string,
): CatalogAssetState {
    const enabled =
        typeof window !== "undefined" &&
        Boolean(appId) &&
        Boolean(digest) &&
        Boolean(path);
    const key = enabled ? cacheKeyOf(appId!, digest!, path!) : "";
    const [attempt, setAttempt] = useState(0);
    const [state, setState] = useState<{
        key: string;
        url?: string;
        loading: boolean;
        error: string | null;
    }>(() => {
        if (!enabled) return { key: "", loading: false, error: null };
        const cached = assetCache.get(key);
        if (cached) {
            return { key, url: cached.url, loading: false, error: null };
        }
        return { key, loading: true, error: null };
    });

    useEffect(() => {
        if (!enabled || !key) return;
        let active = true;
        let retained = false;

        const immediate = retainEntry(key);
        if (immediate) {
            retained = true;
            setState({ key, url: immediate.url, loading: false, error: null });
            return () => {
                active = false;
                if (retained) releaseEntry(key);
            };
        }

        setState({ key, loading: true, error: null });
        void fetchCatalogAsset(appId!, digest!, path!).then(
            () => {
                if (!active) return;
                const entry = retainEntry(key);
                if (entry) {
                    retained = true;
                    setState({
                        key,
                        url: entry.url,
                        loading: false,
                        error: null,
                    });
                }
            },
            (err) => {
                if (!active) return;
                setState({
                    key,
                    loading: false,
                    error: err instanceof Error ? err.message : String(err),
                });
            },
        );
        return () => {
            active = false;
            if (retained) releaseEntry(key);
        };
    }, [appId, digest, path, key, enabled, attempt]);

    const retry = useCallback(() => {
        setAttempt((n) => n + 1);
    }, []);

    if (!enabled) {
        return { url: undefined, loading: false, error: null, retry };
    }
    if (state.key !== key) {
        const cached = assetCache.get(key);
        return {
            url: cached?.url,
            loading: !cached,
            error: null,
            retry,
        };
    }
    return {
        url: state.url,
        loading: state.loading,
        error: state.error,
        retry,
    };
}

export interface CatalogAssetListItem {
    path: string;
    url?: string;
    loading: boolean;
    error: string | null;
}

export function useCatalogAssets(
    appId?: string,
    digest?: string,
    paths: readonly string[] = [],
): {
    items: CatalogAssetListItem[];
    retry: (path: string) => void;
} {
    const pathsKey = paths.join("\0");
    const stablePaths = useMemo(
        () => (pathsKey ? pathsKey.split("\0") : []),
        [pathsKey],
    );
    const enabled =
        typeof window !== "undefined" &&
        Boolean(appId) &&
        Boolean(digest) &&
        stablePaths.length > 0;
    const [retryMap, setRetryMap] = useState<Record<string, number>>({});
    const [entries, setEntries] = useState<
        Record<string, { url?: string; loading: boolean; error: string | null }>
    >({});

    const retrySignature = stablePaths
        .map((p) => `${p}:${retryMap[p] ?? 0}`)
        .join("|");

    useEffect(() => {
        if (!enabled) return;
        let active = true;
        const retainedKeys: string[] = [];

        const initial: Record<
            string,
            { url?: string; loading: boolean; error: string | null }
        > = {};
        const toFetch: string[] = [];
        for (const rel of stablePaths) {
            const key = cacheKeyOf(appId!, digest!, rel);
            const cached = retainEntry(key);
            if (cached) {
                retainedKeys.push(key);
                initial[key] = {
                    url: cached.url,
                    loading: false,
                    error: null,
                };
            } else {
                initial[key] = { loading: true, error: null };
                toFetch.push(rel);
            }
        }
        setEntries((prev) => ({ ...prev, ...initial }));

        for (const rel of toFetch) {
            const key = cacheKeyOf(appId!, digest!, rel);
            void fetchCatalogAsset(appId!, digest!, rel).then(
                () => {
                    if (!active) return;
                    const entry = retainEntry(key);
                    if (entry) {
                        retainedKeys.push(key);
                        setEntries((prev) => ({
                            ...prev,
                            [key]: {
                                url: entry.url,
                                loading: false,
                                error: null,
                            },
                        }));
                    }
                },
                (err) => {
                    if (!active) return;
                    setEntries((prev) => ({
                        ...prev,
                        [key]: {
                            loading: false,
                            error:
                                err instanceof Error
                                    ? err.message
                                    : String(err),
                        },
                    }));
                },
            );
        }

        return () => {
            active = false;
            for (const key of retainedKeys) {
                releaseEntry(key);
            }
        };
    }, [appId, digest, enabled, stablePaths, retrySignature]);

    const retry = useCallback((path: string) => {
        setRetryMap((prev) => ({ ...prev, [path]: (prev[path] ?? 0) + 1 }));
    }, []);

    const items = useMemo<CatalogAssetListItem[]>(() => {
        if (!enabled) {
            return stablePaths.map((path) => ({
                path,
                url: undefined,
                loading: false,
                error: null,
            }));
        }
        return stablePaths.map((path) => {
            const key = cacheKeyOf(appId!, digest!, path);
            const current = entries[key];
            if (current) {
                return { path, ...current };
            }
            const cached = assetCache.get(key);
            return {
                path,
                url: cached?.url,
                loading: !cached,
                error: null,
            };
        });
    }, [appId, digest, enabled, entries, stablePaths]);

    return { items, retry };
}
