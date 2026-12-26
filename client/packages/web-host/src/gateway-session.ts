import type { HostTestScope, HostUser } from "@skynet/contracts";
import {
    decodeBody,
    encodePacket,
    ownerOf,
    packFrame,
    unpackFrame,
} from "@skynet/app-sdk/platform";
import { gatewayMaxMessageBytes } from "@skynet/app-sdk/protocol";
import { GatewaySocket, type SocketFactory } from "./gateway-transport";
import { deferred, HostError, object } from "./support";

export type AuthResult =
    | {
          ok: true;
          username: string;
          userId: string;
          gatewayVersion: string;
          testScope?: HostTestScope;
      }
    | {
          ok: false;
          state: "none" | "rejected" | "unavailable";
          message?: string;
      };

export interface AuthClient {
    status(): Promise<{ status: string }>;
    login(
        username: string,
        password: string,
        rememberMe: boolean,
    ): Promise<AuthResult>;
    register(
        username: string,
        password: string,
        bootstrapKey: string,
        rememberMe: boolean,
    ): Promise<AuthResult>;
    resume(): Promise<AuthResult>;
    redeemTestTicket?(ticket: string): Promise<AuthResult>;
    logout(): Promise<void>;
}

export type GatewayEvent =
    | { kind: "online" }
    | { kind: "offline"; message: string }
    | { kind: "rejected"; message: string }
    | { kind: "platform"; name: string; app: string; data: string }
    | { kind: "notification"; app: string; data: string };

const MAX_APP_HTTP_PATH_BYTES = 2048;
const MAX_APP_HTTP_UPLOAD_BYTES = 64 * 1024 * 1024;
const MAX_APP_HTTP_ASSET_BYTES = 5 * 1024 * 1024;
const MAX_APP_HTTP_TEXT_RESPONSE_BYTES = 4 * 1024 * 1024;
const APP_HTTP_HEADER_TIMEOUT_MS = 45_000;
const APP_HTTP_BODY_IDLE_TIMEOUT_MS = 30_000;
const SAFE_ASSET_IMAGE_MIMES = new Set([
    "image/png",
    "image/jpeg",
    "image/webp",
    "image/gif",
]);
const ALLOWED_APP_HTTP_METHODS = new Set(["GET", "POST", "PUT", "DELETE"]);
const FORBIDDEN_APP_HTTP_HEADERS = new Set([
    "authorization",
    "cookie",
    "host",
    "origin",
    "referer",
    "connection",
    "content-length",
    "transfer-encoding",
    "upgrade",
]);

export function validateAppHttpPath(appId: string, rawPath: string): string {
    if (
        typeof rawPath !== "string" ||
        !rawPath.startsWith("/") ||
        rawPath.startsWith("//") ||
        rawPath.length > MAX_APP_HTTP_PATH_BYTES ||
        rawPath.includes("\\") ||
        rawPath.includes("#") ||
        /[\x00-\x1f\x7f]/.test(rawPath)
    ) {
        throw new HostError("http", "应用 HTTP 路径无效");
    }
    const queryIndex = rawPath.indexOf("?");
    const pathname = queryIndex >= 0 ? rawPath.slice(0, queryIndex) : rawPath;
    for (const segment of pathname.split("/")) {
        let decoded: string;
        try {
            decoded = decodeURIComponent(segment);
        } catch {
            throw new HostError("http", "应用 HTTP 路径编码无效");
        }
        if (
            segment === ".." ||
            decoded === ".." ||
            decoded.includes("/") ||
            decoded.includes("\\") ||
            /[\x00-\x1f\x7f]/.test(decoded)
        ) {
            throw new HostError("http", "应用 HTTP 路径包含非法目录跳转");
        }
    }
    const encodedAppId = encodeURIComponent(appId);
    const probeOrigin = "http://skynet.invalid";
    const parsed = new URL(`/apps/${encodedAppId}${rawPath}`, probeOrigin);
    if (
        parsed.origin !== probeOrigin ||
        !parsed.pathname.startsWith(`/apps/${encodedAppId}/`)
    ) {
        throw new HostError("http", "应用 HTTP 路径越界");
    }
    return `${parsed.pathname}${parsed.search}`;
}

function sanitizeAppHttpHeaders(
    headers: Record<string, unknown> | undefined,
    mutating: boolean,
): Record<string, string> {
    const out: Record<string, string> = {};
    if (headers && typeof headers === "object" && !Array.isArray(headers)) {
        for (const [rawKey, rawValue] of Object.entries(headers)) {
            if (typeof rawValue !== "string") continue;
            const key = rawKey.trim();
            const lower = key.toLowerCase();
            if (
                !key ||
                !/^[A-Za-z0-9-]+$/.test(key) ||
                FORBIDDEN_APP_HTTP_HEADERS.has(lower) ||
                lower.startsWith("sec-") ||
                lower.startsWith("x-skynet-") ||
                /[\r\n]/.test(rawValue)
            ) {
                continue;
            }
            out[key] = rawValue;
        }
    }
    if (mutating) {
        out["X-Skynet-Auth"] = "1";
    }
    return out;
}

export function gatewaySocketUrl(serverUrl: string): string {
    const target = new URL("/agent", serverUrl);
    if (target.protocol === "https:") target.protocol = "wss:";
    else if (target.protocol === "http:") target.protocol = "ws:";
    else throw new HostError("network", "服务器地址无效");
    return target.href;
}

export function createCookieAuthClient(
    gatewayUrl: string,
    fetcher: typeof fetch = fetch,
): AuthClient {
    const origin = new URL(gatewayUrl).origin;
    async function postRaw(
        action:
            | "status"
            | "login"
            | "register"
            | "resume"
            | "test-ticket"
            | "logout",
        payload?: Record<string, unknown>,
    ): Promise<{
        status: number;
        body: Record<string, unknown>;
        parsed: boolean;
    }> {
        let response: Response;
        try {
            response = await fetcher(`${origin}/auth/${action}`, {
                method: "POST",
                credentials: "same-origin",
                redirect: "error",
                signal: AbortSignal.timeout(
                    action === "logout" ? 5_000 : 15_000,
                ),
                headers: {
                    "Content-Type": "application/json",
                    "X-Skynet-Auth": "1",
                },
                ...(payload ? { body: JSON.stringify(payload) } : {}),
            });
        } catch {
            return {
                status: 0,
                body: {
                    ok: false,
                    state: "unavailable",
                    message: "暂时无法连接服务器，请稍后重试",
                },
                parsed: false,
            };
        }
        let body: Record<string, unknown> = {};
        let parsed = false;
        try {
            const raw: unknown = await response.json();
            if (raw && typeof raw === "object" && !Array.isArray(raw)) {
                body = raw as Record<string, unknown>;
                parsed = true;
            }
        } catch {
            body = {};
        }
        return { status: response.status, body, parsed };
    }

    async function post(
        action: "login" | "register" | "resume" | "test-ticket" | "logout",
        payload?: Record<string, unknown>,
    ): Promise<AuthResult> {
        const { status, body, parsed } = await postRaw(action, payload);
        if (
            status === 0 ||
            status >= 500 ||
            status === 408 ||
            status === 429 ||
            (status >= 300 && status < 400)
        ) {
            return {
                ok: false,
                state: "unavailable",
                message:
                    typeof body.message === "string" && body.message
                        ? body.message
                        : "服务器暂时不可用，请稍后重试",
            };
        }
        if (status >= 400) {
            if (
                !parsed ||
                body.retryable === true ||
                body.state === "unavailable"
            ) {
                return {
                    ok: false,
                    state: "unavailable",
                    message:
                        typeof body.message === "string" && body.message
                            ? body.message
                            : "服务器暂时不可用，请稍后重试",
                };
            }
            return {
                ok: false,
                state: "rejected",
                message:
                    typeof body.message === "string" && body.message
                        ? body.message
                        : "认证请求被拒绝",
            };
        }
        if (status < 200 || status >= 300 || !parsed) {
            return {
                ok: false,
                state: "unavailable",
                message: "认证服务响应格式无效，请稍后重试",
            };
        }
        if (body.ok === true) {
            if (
                action === "logout" ||
                (typeof body.username === "string" &&
                    typeof body.user_id === "string" &&
                    body.username &&
                    body.user_id)
            ) {
                const rawScope =
                    body.test_scope &&
                    typeof body.test_scope === "object" &&
                    !Array.isArray(body.test_scope)
                        ? (body.test_scope as Record<string, unknown>)
                        : null;
                const testScope: HostTestScope | undefined =
                    rawScope &&
                    typeof rawScope.app_id === "string" &&
                    rawScope.app_id
                        ? {
                              appId: rawScope.app_id,
                              asAdmin: rawScope.as_admin !== false,
                          }
                        : undefined;
                return {
                    ok: true,
                    username:
                        typeof body.username === "string" ? body.username : "",
                    userId:
                        typeof body.user_id === "string" ? body.user_id : "",
                    gatewayVersion:
                        typeof body.gateway_version === "string"
                            ? body.gateway_version
                            : "",
                    ...(testScope ? { testScope } : {}),
                };
            }
            return {
                ok: false,
                state: "unavailable",
                message: "服务器返回的登录身份无效",
            };
        }
        if (body.state === "none") return { ok: false, state: "none" };
        if (body.state === "unavailable" || body.retryable === true) {
            return {
                ok: false,
                state: "unavailable",
                message:
                    typeof body.message === "string" && body.message
                        ? body.message
                        : "暂时无法确认登录状态",
            };
        }
        if (body.state === "rejected" || body.ok === false) {
            return {
                ok: false,
                state: "rejected",
                message:
                    typeof body.message === "string" && body.message
                        ? body.message
                        : "登录会话已过期，请重新登录",
            };
        }
        return {
            ok: false,
            state: "unavailable",
            message: "认证服务响应格式无效，请稍后重试",
        };
    }

    return {
        status: async () => {
            const { status, body, parsed } = await postRaw("status");
            if (
                status >= 200 &&
                status < 300 &&
                parsed &&
                body.ok === true &&
                typeof body.status === "string" &&
                body.status
            ) {
                return { status: body.status };
            }
            const rejected =
                parsed &&
                status >= 400 &&
                status < 500 &&
                status !== 408 &&
                status !== 429 &&
                body.retryable !== true &&
                body.state !== "unavailable";
            throw new HostError(
                rejected ? "rejected" : "unavailable",
                typeof body.message === "string" && body.message
                    ? body.message
                    : "暂时无法读取注册状态",
            );
        },
        login: (username, password, rememberMe) =>
            post("login", { username, password, remember_me: rememberMe }),
        register: (username, password, bootstrapKey, rememberMe) =>
            post("register", {
                username,
                password,
                bootstrap_key: bootstrapKey,
                remember_me: rememberMe,
            }),
        resume: () => post("resume"),
        redeemTestTicket: (ticket) => post("test-ticket", { ticket }),
        logout: async () => {
            const result = await post("logout");
            if (!result.ok)
                throw new HostError(
                    "logout",
                    result.message ?? "退出未确认，请重试",
                );
        },
    };
}

type PendingEntry =
    | {
          mode: "platform";
          app: string;
          name: string;
          reply: ReturnType<typeof deferred<Record<string, unknown>>>;
          timer?: ReturnType<typeof setTimeout>;
      }
    | {
          mode: "app";
          app: string;
          reply: ReturnType<typeof deferred<{ kind: number; data: string }>>;
          timer?: ReturnType<typeof setTimeout>;
      };

export class GatewaySession {
    user?: HostUser;
    version?: string;
    generation = 0;
    #connection?: GatewaySocket;
    #online = false;
    #paused = false;
    #reconnectAttempt = 0;
    #reconnectTimer?: ReturnType<typeof setTimeout>;
    #id = 0;
    #pending = new Map<number, PendingEntry>();
    #httpControllers = new Set<AbortController>();

    readonly socketUrl: string;
    private readonly origin: string;
    private readonly fetcher: typeof fetch;
    httpHeaderTimeoutMs = APP_HTTP_HEADER_TIMEOUT_MS;
    httpBodyIdleTimeoutMs = APP_HTTP_BODY_IDLE_TIMEOUT_MS;

    constructor(
        readonly url: string,
        private readonly factory: SocketFactory,
        private readonly auth: Pick<AuthClient, "resume">,
        private readonly event: (event: GatewayEvent) => void,
        fetcher: typeof fetch = (input, init) => globalThis.fetch(input, init),
    ) {
        this.socketUrl = gatewaySocketUrl(url);
        this.origin = new URL(url).origin;
        this.fetcher = fetcher;
    }

    get isOnline(): boolean {
        return this.#connection !== undefined && this.#online;
    }

    private receive(data: string) {
        const frame = unpackFrame(data, gatewayMaxMessageBytes);
        if (frame.kind === 3) {
            if (frame.app === "user-management" || frame.app === "app-center") {
                const decoded = decodeBody(
                    frame.app,
                    3,
                    frame.body,
                    gatewayMaxMessageBytes,
                );
                this.event({
                    kind: "platform",
                    name: decoded.name,
                    app: frame.app,
                    data: frame.body,
                });
                return;
            }
            this.event({
                kind: "notification",
                app: frame.app,
                data: frame.body,
            });
            return;
        }
        const request = this.#pending.get(frame.id);
        if (!request || request.app !== frame.app) return;
        clearTimeout(request.timer);
        this.#pending.delete(frame.id);
        if (request.mode === "app") {
            request.reply.resolve({ kind: frame.kind, data: frame.body });
            return;
        }
        const decoded = decodeBody(
            frame.app,
            frame.kind,
            frame.body,
            gatewayMaxMessageBytes,
        );
        if (decoded.name === request.name && decoded.body.ret === 1) {
            request.reply.resolve(decoded.body);
            return;
        }
        request.reply.reject(GatewaySession.failure(request.name, decoded));
    }

    // Only a definitive business answer is "rejected"; callers may discard
    // credentials for it. Routing errors and retryable failures are transient.
    private static failure(
        expected: string,
        packet: ReturnType<typeof decodeBody>,
    ) {
        const error = object(packet.body.error);
        const text = String(error.message ?? "服务器拒绝请求");
        if (packet.name === "RoutingError")
            return new HostError("unavailable", text);
        if (packet.name !== expected)
            return new HostError("protocol", "服务器返回的消息类型不符");
        return new HostError(
            error.retryable === true ? "unavailable" : "rejected",
            text,
        );
    }

    private rejectPending(error: HostError) {
        for (const entry of this.#pending.values()) {
            clearTimeout(entry.timer);
            entry.reply.reject(error);
        }
        this.#pending.clear();
    }

    private openSocket() {
        this.#id = 0;
        const connection = new GatewaySocket(
            this.socketUrl,
            this.factory,
            (data) => this.receive(data),
            (error) => this.onSocketDisconnected(connection, error),
        );
        this.#connection = connection;
        return connection;
    }

    private onSocketDisconnected(connection: GatewaySocket, error: HostError) {
        if (this.#connection !== connection) return;
        this.#connection = undefined;
        const wasOnline = this.#online;
        this.#online = false;
        this.rejectPending(new HostError("network", "网关连接已断开"));
        if (!this.user || !wasOnline) return;
        this.event({ kind: "offline", message: error.message });
        if (!this.#paused) this.scheduleReconnect(500);
    }

    private scheduleReconnect(delayOverride?: number) {
        if (!this.user || this.#paused || this.#reconnectTimer) return;
        const accountGeneration = this.generation;
        const delay =
            delayOverride ??
            Math.min(1_000 * 2 ** Math.min(this.#reconnectAttempt, 4), 15_000);
        this.#reconnectAttempt++;
        this.#reconnectTimer = setTimeout(() => {
            this.#reconnectTimer = undefined;
            void this.attemptReconnect(accountGeneration);
        }, delay);
    }

    private async attemptReconnect(accountGeneration: number) {
        if (
            this.generation !== accountGeneration ||
            !this.user ||
            this.#connection ||
            this.#paused
        )
            return;
        const connection = this.openSocket();
        try {
            await connection.opened;
            if (
                this.generation !== accountGeneration ||
                this.#connection !== connection
            ) {
                connection.close();
                return;
            }
            this.#online = true;
            this.#reconnectAttempt = 0;
            this.event({ kind: "online" });
        } catch {
            if (this.generation !== accountGeneration || this.#paused) return;
            // 浏览器 WS 握手失败只暴露 1006，补调一次 /auth/resume 区分明确失效与服务暂不可达。
            let probe: AuthResult;
            try {
                probe = await this.auth.resume();
            } catch {
                probe = { ok: false, state: "unavailable" };
            }
            if (this.generation !== accountGeneration || this.#paused) return;
            if (
                !probe.ok &&
                (probe.state === "rejected" || probe.state === "none")
            ) {
                const reason = probe.message ?? "登录会话已过期，请重新登录";
                this.close();
                this.event({ kind: "rejected", message: reason });
                return;
            }
            if (probe.ok) {
                if (probe.gatewayVersion) this.version = probe.gatewayVersion;
                this.scheduleReconnect();
                return;
            }
            this.scheduleReconnect();
        }
    }

    async connect(
        username: string,
        userId: string,
        gatewayVersion: string,
    ): Promise<HostUser> {
        if (this.#connection || this.user)
            throw new HostError("login", "登录连接已存在");
        if (!username || !userId)
            throw new HostError("protocol", "服务器返回的身份无效");
        const generation = this.generation;
        const connection = this.openSocket();
        try {
            await connection.opened;
            if (
                this.generation !== generation ||
                this.#connection !== connection
            )
                throw new HostError("network", "连接已失效");
            this.version = gatewayVersion;
            this.user = { username, userId, url: this.url };
            this.#online = true;
            this.#reconnectAttempt = 0;
            return this.user;
        } catch (error) {
            this.#connection =
                this.#connection === connection ? undefined : this.#connection;
            connection.close();
            throw error;
        }
    }

    setPaused(paused: boolean) {
        this.#paused = paused;
        if (paused) {
            if (this.#reconnectTimer) {
                clearTimeout(this.#reconnectTimer);
                this.#reconnectTimer = undefined;
            }
            return;
        }
        if (this.user && !this.#online && !this.#connection) {
            this.#reconnectAttempt = 0;
            this.scheduleReconnect(0);
        }
    }

    async request(name: string, input: Record<string, unknown>) {
        const connection = this.#connection;
        const app = ownerOf(name);
        if (
            !connection ||
            !this.#online ||
            !app ||
            this.#pending.size >= 64 ||
            this.#id >= 0xffff_ffff
        )
            throw new HostError("network", "网关不可用或有太多在途请求");
        const id = ++this.#id;
        const payload = encodePacket(
            name,
            id,
            input,
            app,
            gatewayMaxMessageBytes,
        );
        const reply = deferred<Record<string, unknown>>();
        const managed = [
            "AppCenterSetReq",
            "AppCenterRemoveReq",
            "AppCenterRemoveTestReq",
            "AppCenterSettingsSetReq",
            "AppCenterTestSettingsSetReq",
        ].includes(name);
        const timer = managed
            ? undefined
            : setTimeout(
                  () => {
                      this.#pending.delete(id);
                      reply.reject(
                          new HostError("timeout", "等待网关响应超时"),
                      );
                  },
                  name === "AppCenterReviewReq"
                      ? 120_000
                      : name === "AppCenterInfraTestReq" ||
                          name === "AppCenterInfraSaveGiteaReq"
                        ? 60_000
                        : 15_000,
              );
        this.#pending.set(id, {
            mode: "platform",
            app,
            name: name.replace(/Req$/, "Res"),
            reply,
            timer,
        });
        void connection.send(payload).catch((error: unknown) => {
            if (this.#connection !== connection) return;
            clearTimeout(timer);
            this.#pending.delete(id);
            reply.reject(error);
        });
        return reply.promise;
    }

    async sendAppRequest(appId: string, bodyBase64: string) {
        const connection = this.#connection;
        if (!connection || !this.#online || this.#pending.size >= 64)
            throw new HostError("network", "网关不可用或有太多在途请求");
        if (this.#id >= 0xffff_ffff) {
            connection.close(new HostError("network", "请求编号已耗尽"));
            throw new HostError("network", "连接请求编号已耗尽，正在重连");
        }
        const id = ++this.#id;
        const payload = packFrame(
            1,
            id,
            appId,
            bodyBase64,
            gatewayMaxMessageBytes,
        );
        const reply = deferred<{ kind: number; data: string }>();
        const timer = setTimeout(() => {
            this.#pending.delete(id);
            reply.reject(new HostError("timeout", "等待网关响应超时"));
        }, 15_000);
        this.#pending.set(id, { mode: "app", app: appId, reply, timer });
        void connection.send(payload).catch((error: unknown) => {
            if (this.#connection !== connection) return;
            clearTimeout(timer);
            this.#pending.delete(id);
            reply.reject(error);
        });
        return reply.promise;
    }

    appHttpDownloadPath(appId: string, rawPath: string): string {
        if (!this.isOnline) {
            throw new HostError("network", "网关连接不可用");
        }
        return validateAppHttpPath(appId, rawPath);
    }

    private async readResponseBytesWithIdleTimeout(
        response: Response,
        controller: AbortController,
        maxBytes: number,
        tooLargeMessage: string,
    ): Promise<Uint8Array<ArrayBuffer>> {
        if (controller.signal.aborted) {
            void response.body?.cancel().catch(() => {});
            const reason = controller.signal.reason;
            if (reason instanceof HostError) throw reason;
            throw new HostError("network", "应用响应读取已中断");
        }
        const body = response.body;
        if (!body || typeof body.getReader !== "function") {
            const buf = new Uint8Array(await response.arrayBuffer());
            if (buf.byteLength > maxBytes) {
                throw new HostError("size", tooLargeMessage);
            }
            return buf;
        }
        const reader = body.getReader();
        const chunks: Uint8Array[] = [];
        let total = 0;
        let timer: ReturnType<typeof setTimeout> | undefined;
        const onAbort = () => {
            void reader.cancel().catch(() => {});
        };
        controller.signal.addEventListener("abort", onAbort, { once: true });
        const resetTimer = () => {
            if (timer) clearTimeout(timer);
            timer = setTimeout(() => {
                controller.abort(
                    new HostError("timeout", "应用响应持续无进展，已超时中断"),
                );
            }, this.httpBodyIdleTimeoutMs);
        };
        try {
            resetTimer();
            for (;;) {
                let step: ReadableStreamReadResult<Uint8Array>;
                try {
                    step = await reader.read();
                } catch (error) {
                    if (controller.signal.aborted) {
                        const reason = controller.signal.reason;
                        if (reason instanceof HostError) throw reason;
                        throw new HostError(
                            "network",
                            error instanceof Error
                                ? error.message
                                : "应用响应读取已中断",
                        );
                    }
                    throw new HostError(
                        "network",
                        error instanceof Error
                            ? error.message
                            : "应用响应读取失败",
                    );
                }
                if (controller.signal.aborted) {
                    const reason = controller.signal.reason;
                    if (reason instanceof HostError) throw reason;
                    throw new HostError("network", "应用响应读取已中断");
                }
                if (step.done) break;
                const value = step.value;
                if (value && value.byteLength > 0) {
                    resetTimer();
                    total += value.byteLength;
                    if (total > maxBytes) {
                        controller.abort(
                            new HostError("size", tooLargeMessage),
                        );
                        throw new HostError("size", tooLargeMessage);
                    }
                    chunks.push(value);
                }
            }
        } finally {
            if (timer) clearTimeout(timer);
            controller.signal.removeEventListener("abort", onAbort);
            reader.releaseLock();
        }
        const out = new Uint8Array(new ArrayBuffer(total));
        let offset = 0;
        for (const chunk of chunks) {
            out.set(chunk, offset);
            offset += chunk.byteLength;
        }
        return out;
    }

    async appHttpRequest(
        appId: string,
        options: {
            method: string;
            path: string;
            body?: string | Blob;
            headers?: Record<string, unknown>;
        },
    ): Promise<{ status: number; contentType: string; body: string }> {
        if (!this.isOnline) {
            throw new HostError("network", "网关连接不可用");
        }
        const method = options.method.toUpperCase();
        if (!ALLOWED_APP_HTTP_METHODS.has(method)) {
            throw new HostError("http", "不支持的 HTTP 方法");
        }
        const scopedPath = validateAppHttpPath(appId, options.path);
        const body = options.body;
        const isBlobUpload = body instanceof Blob;
        if (isBlobUpload && body.size > MAX_APP_HTTP_UPLOAD_BYTES) {
            throw new HostError("size", "上传文件超过 64 MiB 上限");
        }
        const mutating =
            method === "POST" || method === "PUT" || method === "DELETE";
        const headers = sanitizeAppHttpHeaders(options.headers, mutating);
        if (
            isBlobUpload &&
            !Object.keys(headers).some(
                (key) => key.toLowerCase() === "content-type",
            )
        ) {
            headers["Content-Type"] = body.type || "application/octet-stream";
        }
        const controller = new AbortController();
        this.#httpControllers.add(controller);
        let headerTimer: ReturnType<typeof setTimeout> | undefined;
        try {
            if (!isBlobUpload) {
                headerTimer = setTimeout(() => {
                    controller.abort(
                        new HostError("timeout", "应用请求等待响应超时"),
                    );
                }, this.httpHeaderTimeoutMs);
            }
            let response: Response;
            try {
                const fetcher = this.fetcher;
                response = await fetcher(`${this.origin}${scopedPath}`, {
                    method,
                    credentials: "same-origin",
                    redirect: "error",
                    headers,
                    ...(body !== undefined ? { body } : {}),
                    signal: controller.signal,
                });
            } catch (error) {
                if (
                    controller.signal.aborted &&
                    controller.signal.reason instanceof HostError
                ) {
                    throw controller.signal.reason;
                }
                throw new HostError(
                    "network",
                    error instanceof Error
                        ? error.message
                        : "应用 HTTP 请求失败",
                );
            } finally {
                if (headerTimer) {
                    clearTimeout(headerTimer);
                    headerTimer = undefined;
                }
            }
            const contentLengthHeader = response.headers.get("content-length");
            if (contentLengthHeader) {
                const declared = Number(contentLengthHeader);
                if (
                    Number.isFinite(declared) &&
                    declared > MAX_APP_HTTP_TEXT_RESPONSE_BYTES
                ) {
                    const sizeErr = new HostError(
                        "size",
                        "应用响应体超过文本读取上限",
                    );
                    controller.abort(sizeErr);
                    void response.body?.cancel().catch(() => {});
                    throw sizeErr;
                }
            }
            const bytes = await this.readResponseBytesWithIdleTimeout(
                response,
                controller,
                MAX_APP_HTTP_TEXT_RESPONSE_BYTES,
                "应用响应体超过文本读取上限",
            );
            const text = new TextDecoder().decode(bytes);
            return {
                status: response.status,
                contentType: response.headers.get("content-type") ?? "",
                body: text,
            };
        } finally {
            if (headerTimer) clearTimeout(headerTimer);
            this.#httpControllers.delete(controller);
        }
    }

    async appHttpAsset(
        appId: string,
        rawPath: string,
    ): Promise<
        { blob: Blob; contentType: string } | { status: number; error: string }
    > {
        if (!this.isOnline) {
            throw new HostError("network", "网关连接不可用");
        }
        const scopedPath = validateAppHttpPath(appId, rawPath);
        const controller = new AbortController();
        this.#httpControllers.add(controller);
        let headerTimer: ReturnType<typeof setTimeout> | undefined;
        try {
            headerTimer = setTimeout(() => {
                controller.abort(
                    new HostError("timeout", "资源加载等待响应超时"),
                );
            }, this.httpHeaderTimeoutMs);
            let response: Response;
            try {
                const fetcher = this.fetcher;
                response = await fetcher(`${this.origin}${scopedPath}`, {
                    method: "GET",
                    credentials: "same-origin",
                    redirect: "error",
                    signal: controller.signal,
                });
            } catch (error) {
                if (
                    controller.signal.aborted &&
                    controller.signal.reason instanceof HostError
                ) {
                    throw controller.signal.reason;
                }
                throw new HostError(
                    "network",
                    error instanceof Error ? error.message : "资源加载失败",
                );
            } finally {
                if (headerTimer) {
                    clearTimeout(headerTimer);
                    headerTimer = undefined;
                }
            }
            if (!response.ok) {
                let msg = `资源加载失败（HTTP ${response.status}）`;
                try {
                    const errBytes =
                        await this.readResponseBytesWithIdleTimeout(
                            response,
                            controller,
                            64 * 1024,
                            "错误响应体过大",
                        );
                    const payload = JSON.parse(
                        new TextDecoder().decode(errBytes),
                    ) as Record<string, unknown>;
                    if (typeof payload?.error === "string" && payload.error) {
                        msg = payload.error;
                    }
                } catch {
                    // ignore non-json error body
                }
                return { status: response.status, error: msg };
            }
            const contentLengthHeader = response.headers.get("content-length");
            if (contentLengthHeader) {
                const declared = Number(contentLengthHeader);
                if (
                    Number.isFinite(declared) &&
                    declared > MAX_APP_HTTP_ASSET_BYTES
                ) {
                    const sizeErr = new HostError(
                        "size",
                        "预览资源超过 5 MiB 上限",
                    );
                    controller.abort(sizeErr);
                    void response.body?.cancel().catch(() => {});
                    throw sizeErr;
                }
            }
            const rawBytes = await this.readResponseBytesWithIdleTimeout(
                response,
                controller,
                MAX_APP_HTTP_ASSET_BYTES,
                "预览资源超过 5 MiB 上限",
            );
            const rawMime = (response.headers.get("content-type") ?? "")
                .split(";")[0]
                .trim()
                .toLowerCase();
            const safeMime = SAFE_ASSET_IMAGE_MIMES.has(rawMime)
                ? rawMime
                : "application/octet-stream";
            const blob = new Blob([rawBytes], { type: safeMime });
            return { blob, contentType: safeMime };
        } finally {
            if (headerTimer) clearTimeout(headerTimer);
            this.#httpControllers.delete(controller);
        }
    }

    close() {
        if (this.#reconnectTimer) {
            clearTimeout(this.#reconnectTimer);
            this.#reconnectTimer = undefined;
        }
        // 仅在会话关闭（登出、失效、切换账号）时取消在途 HTTP 传输，不在 WebSocket 瞬时重连时中断。
        for (const controller of this.#httpControllers) {
            controller.abort(new HostError("network", "网关连接已关闭"));
        }
        this.#httpControllers.clear();
        const connection = this.#connection;
        this.#connection = undefined;
        this.#online = false;
        this.#paused = false;
        this.#reconnectAttempt = 0;
        const hadSession = connection !== undefined || this.user !== undefined;
        this.user = undefined;
        this.version = undefined;
        if (hadSession) this.generation++;
        connection?.close();
        this.rejectPending(new HostError("network", "网关连接已关闭"));
    }
}
