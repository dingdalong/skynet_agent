import type { AppSnapshot, Json } from "@skynet/contracts";

declare global {
    interface Window {
        __skynetInitialSnapshot?: AppSnapshot;
        __skynetPresentationId?: string;
        __skynetTransport?: { postMessage(message: unknown): void };
    }
}

type Listener = () => void;
let snapshot: AppSnapshot | undefined =
    typeof window !== "undefined" ? window.__skynetInitialSnapshot : undefined;
const listeners = new Set<Listener>();
function acceptSnapshot(next: AppSnapshot) {
    if (
        snapshot &&
        (next.generation < snapshot.generation ||
            (next.generation === snapshot.generation &&
                next.revision < snapshot.revision))
    )
        return;
    snapshot = next;
    for (const listener of listeners) listener();
}
const pending = new Map<
    string,
    {
        resolve(value: Record<string, unknown>): void;
        reject(error: Error): void;
        timer?: ReturnType<typeof setTimeout>;
    }
>();
// 宿主负责完整事务生命周期与断线兜底的长耗时操作，页面桥接不设 15s 短超时。
const hostTransaction = new Set([
    "apps.install",
    "apps.remove",
    "app-center.set",
    "app-center.remove",
    "app-center.removeTest",
    "app-center.settingsSet",
    "app-center.testSettingsSet",
    "http.request",
    "http.upload",
    "http.uploadBegin",
    "http.uploadChunk",
    "http.uploadCommit",
    "http.uploadAbort",
    "http.download",
    "http.assetUrl",
]);
// 页面等待略长于宿主上限（目录 45s、审批 120s），避免宿主尚未返回前页面抢先报超时。
const longRequests = new Map([
    ["app-center.list", 60_000],
    ["app-center.asset", 30_000],
    ["app-center.runAiReview", 30_000],
    ["settings.onlineVersions", 60_000],
    ["infrastructure.test", 75_000],
    ["infrastructure.saveGitea", 75_000],
    ["app-center.review", 135_000],
]);

if (typeof window !== "undefined") {
    window.addEventListener("skynet:message", (event) => {
        const message = (event as CustomEvent).detail;
        if (!message || typeof message !== "object") return;
        if (message.kind === "snapshot") {
            const next = message.value as AppSnapshot;
            if (
                snapshot &&
                (next.generation < snapshot.generation ||
                    (next.generation === snapshot.generation &&
                        next.revision < snapshot.revision))
            )
                return;
            acceptSnapshot(next);
        } else if (typeof message.requestId === "string") {
            const request = pending.get(message.requestId);
            if (!request) return;
            pending.delete(message.requestId);
            clearTimeout(request.timer);
            if (message.error) request.reject(new Error(message.error));
            else request.resolve(message.value);
        }
    });
}

export function requestRaw(
    kind: string,
    input: Record<string, unknown> = {},
): Promise<Record<string, unknown>> {
    return new Promise((resolve, reject) => {
        const handler =
            typeof window !== "undefined"
                ? window.__skynetTransport
                : undefined;
        if (!handler) {
            reject(new Error("此应用需要在 Skynet 宿主中运行"));
            return;
        }
        if (pending.size >= 64) {
            reject(new Error("待处理请求过多"));
            return;
        }
        const requestId = crypto.randomUUID();
        const timer = hostTransaction.has(kind)
            ? undefined
            : setTimeout(
                  () => {
                      pending.delete(requestId);
                      reject(new Error(`请求超时：${kind}`));
                  },
                  longRequests.get(kind) ?? 15_000,
              );
        pending.set(requestId, { resolve, reject, timer });
        try {
            handler.postMessage({
                requestId,
                kind,
                input,
                presentationId: window.__skynetPresentationId,
            });
        } catch (error) {
            clearTimeout(timer);
            pending.delete(requestId);
            reject(error instanceof Error ? error : new Error(String(error)));
        }
    });
}

export function request(
    kind: string,
    input: Record<string, Json> = {},
): Promise<Record<string, Json>> {
    return requestRaw(kind, input) as Promise<Record<string, Json>>;
}

export function subscribe(listener: Listener): () => void {
    listeners.add(listener);
    return () => listeners.delete(listener);
}
export function getSnapshot(): AppSnapshot | undefined {
    return snapshot;
}

export const app = {
    command: (name: string, payload: Json = null) =>
        request("command", { name, payload }),
    call: (target: string, name: string, input: Json) =>
        request("action", { target, name, input }),
    setPreferences: (value: Record<string, Json>) =>
        request("preferences.set", value),
    install: (
        appId: string,
        digest: string,
        baseDigest: string,
        permissions: string[],
        networkOrigins: string[],
    ) =>
        request("apps.install", {
            appId,
            digest,
            baseDigest,
            permissions,
            networkOrigins,
        }),
    remove: (appId: string) => request("apps.remove", { appId }),
    open: (appId: string) => request("apps.open", { appId }),
    openTest: (appId: string, asAdmin = true) =>
        request("apps.openTest", { appId, asAdmin }),
    cancelTask: (taskId: string) => request("task.cancel", { taskId }),
};

export async function refreshSnapshot(): Promise<void> {
    const value = await request("snapshot");
    acceptSnapshot(value as unknown as AppSnapshot);
}

export {
    AppHttpError,
    http,
    type AppAssetHandle,
    type AppHttpDownloadOptions,
    type AppHttpRequestOptions,
    type AppHttpUploadOptions,
} from "./http";
