import type { Json } from "@skynet/contracts";
import { getSnapshot, request, requestRaw } from "./bridge";

const DEFAULT_APPLE_UPLOAD_CHUNK_BYTES = 256 * 1024;
const MAX_HTTP_UPLOAD_BYTES = 64 * 1024 * 1024;

export class AppHttpError extends Error {
    readonly status: number;
    readonly body: unknown;

    constructor(status: number, message: string, body?: unknown) {
        super(message);
        this.name = "AppHttpError";
        this.status = status;
        this.body = body;
    }
}

export interface AppHttpRequestOptions {
    method: "GET" | "POST" | "PUT" | "DELETE";
    path: string;
    body?: Json | string;
    headers?: Record<string, string>;
    responseType?: "json" | "text";
}

export interface AppHttpUploadOptions {
    path: string;
    file: Blob | File;
    headers?: Record<string, string>;
    responseType?: "json" | "text";
}

export interface AppHttpDownloadOptions {
    path: string;
    filename: string;
}

export interface AppAssetHandle {
    url: string;
    revoke(): void;
}

function encodeBytesBase64(bytes: Uint8Array): string {
    const chunkSize = 0x8000;
    const parts: string[] = [];
    for (let offset = 0; offset < bytes.length; offset += chunkSize) {
        parts.push(
            String.fromCharCode(...bytes.subarray(offset, offset + chunkSize)),
        );
    }
    return btoa(parts.join(""));
}

function parseHttpResult<T>(
    raw: Record<string, unknown>,
    responseType: "json" | "text" = "json",
): T {
    const status =
        typeof raw.status === "number" && Number.isFinite(raw.status)
            ? raw.status
            : 200;
    const text = typeof raw.body === "string" ? raw.body : "";
    const contentType =
        typeof raw.contentType === "string" ? raw.contentType : "";

    let parsedJson: unknown = undefined;
    const looksJson =
        contentType.toLowerCase().includes("application/json") ||
        (responseType === "json" && text.trim().length > 0);
    if (looksJson && text.length > 0) {
        try {
            parsedJson = JSON.parse(text);
        } catch {
            parsedJson = undefined;
        }
    }

    if (status < 200 || status >= 300) {
        const errMessage =
            parsedJson &&
            typeof parsedJson === "object" &&
            !Array.isArray(parsedJson) &&
            typeof (parsedJson as Record<string, unknown>).error === "string"
                ? String((parsedJson as Record<string, unknown>).error)
                : parsedJson &&
                    typeof parsedJson === "object" &&
                    !Array.isArray(parsedJson) &&
                    typeof (parsedJson as Record<string, unknown>).message ===
                        "string"
                  ? String((parsedJson as Record<string, unknown>).message)
                  : text.trim() || `请求失败（HTTP ${status}）`;
        throw new AppHttpError(status, errMessage, parsedJson ?? text);
    }

    if (responseType === "text") {
        return text as unknown as T;
    }
    if (parsedJson !== undefined) {
        return parsedJson as T;
    }
    return (text.length === 0 ? {} : text) as unknown as T;
}

function isWebPlatform(): boolean {
    return getSnapshot()?.capabilities?.platform === "web";
}

function sanitizeHeaders(
    headers?: Record<string, string>,
): Record<string, string> | undefined {
    if (!headers) return undefined;
    const out: Record<string, string> = {};
    for (const [key, value] of Object.entries(headers)) {
        if (typeof value === "string") out[key] = value;
    }
    return out;
}

export const http = {
    async request<T = unknown>(options: AppHttpRequestOptions): Promise<T> {
        const headers = sanitizeHeaders(options.headers) ?? {};
        let encodedBody: string | undefined;
        if (options.body !== undefined) {
            if (typeof options.body === "string") {
                encodedBody = options.body;
            } else {
                encodedBody = JSON.stringify(options.body);
                if (
                    !Object.keys(headers).some(
                        (k) => k.toLowerCase() === "content-type",
                    )
                ) {
                    headers["Content-Type"] = "application/json";
                }
            }
        }
        const payload: Record<string, Json> = {
            method: options.method,
            path: options.path,
            headers,
        };
        if (encodedBody !== undefined) {
            payload.body = encodedBody;
        }
        const raw = await request("http.request", payload);
        return parseHttpResult<T>(raw, options.responseType ?? "json");
    },

    async upload<T = unknown>(options: AppHttpUploadOptions): Promise<T> {
        const { path, file } = options;
        if (!(file instanceof Blob)) {
            throw new Error("无效的上传文件对象");
        }
        if (file.size > MAX_HTTP_UPLOAD_BYTES) {
            throw new AppHttpError(413, "上传文件超过 64 MiB 上限");
        }
        const headers = sanitizeHeaders(options.headers) ?? {};
        if (isWebPlatform()) {
            const raw = await requestRaw("http.upload", {
                path,
                file,
                headers,
            });
            return parseHttpResult<T>(raw, options.responseType ?? "json");
        }

        // Apple 端（WKScriptMessageHandler 仅支持 JSON）：走 4 步背压分块上传协议。
        const begin = await request("http.uploadBegin", {
            path,
            headers,
            totalBytes: file.size,
            contentType: file.type || "application/octet-stream",
        });
        const uploadId =
            typeof begin.uploadId === "string" ? begin.uploadId : "";
        if (!uploadId) {
            throw new Error("宿主未返回有效的上传会话标识");
        }
        const chunkBytes =
            typeof begin.chunkBytes === "number" &&
            Number.isInteger(begin.chunkBytes) &&
            begin.chunkBytes > 0
                ? Math.min(begin.chunkBytes, DEFAULT_APPLE_UPLOAD_CHUNK_BYTES)
                : DEFAULT_APPLE_UPLOAD_CHUNK_BYTES;

        let committed: Record<string, Json>;
        try {
            let seq = 0;
            for (let offset = 0; offset < file.size; offset += chunkBytes) {
                const slice = file.slice(offset, offset + chunkBytes);
                const buffer = await slice.arrayBuffer();
                await request("http.uploadChunk", {
                    uploadId,
                    seq,
                    dataBase64: encodeBytesBase64(new Uint8Array(buffer)),
                });
                seq += 1;
            }
            committed = await request("http.uploadCommit", { uploadId });
        } catch (error) {
            void request("http.uploadAbort", { uploadId }).catch(() => {});
            throw error;
        }
        return parseHttpResult<T>(committed, options.responseType ?? "json");
    },

    async download(options: AppHttpDownloadOptions): Promise<{
        cancelled?: boolean;
    }> {
        const result = await request("http.download", {
            path: options.path,
            filename: options.filename,
        });
        return {
            cancelled: result.cancelled === true,
        };
    },

    async assetUrl(options: { path: string }): Promise<AppAssetHandle> {
        const raw = await requestRaw("http.assetUrl", { path: options.path });
        if (typeof raw.status === "number" && Number.isFinite(raw.status)) {
            const msg =
                typeof raw.error === "string" && raw.error
                    ? raw.error
                    : `资源加载失败（HTTP ${raw.status}）`;
            throw new AppHttpError(raw.status, msg);
        }
        if (raw.blob instanceof Blob) {
            const url = URL.createObjectURL(raw.blob);
            let revoked = false;
            return {
                url,
                revoke() {
                    if (revoked) return;
                    revoked = true;
                    URL.revokeObjectURL(url);
                },
            };
        }
        if (typeof raw.url === "string" && raw.url.length > 0) {
            return {
                url: raw.url,
                revoke() {},
            };
        }
        throw new Error("宿主未返回有效的资源地址");
    },
};
