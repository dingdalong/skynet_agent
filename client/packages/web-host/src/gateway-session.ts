import type { HostUser } from "@skynet/contracts";
import { decodePacket, encodePacket, ownerOf } from "@skynet/app-sdk/platform";
import { gatewayMaxMessageBytes } from "@skynet/app-sdk/protocol";
import { GatewaySocket, type SocketFactory } from "./gateway-transport";
import { deferred, HostError, object } from "./support";

export type AuthResult =
    | { ok: true; username: string; userId: string; ticket: string }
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
    logout(): Promise<void>;
}

export function createCookieAuthClient(
    gatewayUrl: string,
    fetcher: typeof fetch = fetch,
): AuthClient {
    const origin = new URL(gatewayUrl.replace(/^ws/, "http")).origin;
    async function postRaw(
        action: "status" | "login" | "register" | "resume" | "logout",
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
        action: "login" | "register" | "resume" | "logout",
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
                    typeof body.ticket === "string" &&
                    body.username &&
                    body.ticket)
            ) {
                return {
                    ok: true,
                    username:
                        typeof body.username === "string" ? body.username : "",
                    userId:
                        typeof body.user_id === "string" ? body.user_id : "",
                    ticket: typeof body.ticket === "string" ? body.ticket : "",
                };
            }
            return {
                ok: false,
                state: "unavailable",
                message: "服务器返回的登录凭证无效",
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

export class GatewaySession {
    user?: HostUser;
    version?: string;
    generation = 0;
    #connection?: GatewaySocket;
    #id = 0;
    #pending = new Map<
        number,
        {
            name: string;
            reply: ReturnType<typeof deferred<Record<string, unknown>>>;
            timer?: ReturnType<typeof setTimeout>;
        }
    >();

    constructor(
        readonly url: string,
        private readonly factory: SocketFactory,
        private readonly event: (name: string) => void,
    ) {}

    private receive(data: string) {
        const packet = decodePacket(data, gatewayMaxMessageBytes);
        if (!packet.id) {
            this.event(packet.name);
            return;
        }
        const request = this.#pending.get(packet.id);
        if (!request || packet.app !== ownerOf(request.name)) return;
        clearTimeout(request.timer);
        this.#pending.delete(packet.id);
        if (packet.name === request.name && packet.body.ret === 1) {
            request.reply.resolve(packet.body);
            return;
        }
        request.reply.reject(GatewaySession.failure(request.name, packet));
    }

    // Only a definitive business answer is "rejected"; callers may discard
    // credentials for it. Routing errors and retryable failures are transient.
    private static failure(
        expected: string,
        packet: ReturnType<typeof decodePacket>,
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

    private async open() {
        if (this.#connection) throw new HostError("login", "登录连接已存在");
        this.#id = 0;
        const connection = new GatewaySocket(
            this.url,
            this.factory,
            (data) => this.receive(data),
            () => this.close(),
        );
        this.#connection = connection;
        await connection.opened;
        if (this.#connection !== connection)
            throw new HostError("network", "连接已失效");
    }

    async login(ticket: string, expectedUsername?: string): Promise<HostUser> {
        await this.open();
        try {
            const generation = this.generation;
            const body = await this.request("LoginReq", { ticket });
            if (this.generation !== generation)
                throw new HostError("network", "登录连接已失效");
            const identity = object(body.identity);
            const username =
                typeof identity.username === "string" ? identity.username : "";
            if (
                !username ||
                (expectedUsername && username !== expectedUsername) ||
                typeof identity.user_id !== "string" ||
                !identity.user_id
            )
                throw new HostError("protocol", "服务器返回的身份无效");
            this.version =
                typeof body.gateway_version === "string"
                    ? body.gateway_version
                    : "";
            this.user = { username, userId: identity.user_id, url: this.url };
            return this.user;
        } catch (error) {
            this.close();
            throw error;
        }
    }

    async request(name: string, input: Record<string, unknown>) {
        const connection = this.#connection;
        if (!connection || this.#pending.size >= 64 || this.#id >= 0xffff_ffff)
            throw new HostError("network", "网关不可用或有太多在途请求");
        const id = ++this.#id;
        const payload = encodePacket(
            name,
            id,
            input,
            undefined,
            gatewayMaxMessageBytes,
        );
        const reply = deferred<Record<string, unknown>>();
        const managed = ["AppCenterSetReq", "AppCenterRemoveReq"].includes(
            name,
        );
        const timer = managed
            ? undefined
            : setTimeout(
                  () => {
                      this.#pending.delete(id);
                      reply.reject(
                          new HostError("timeout", "等待网关响应超时"),
                      );
                  },
                  name === "AppCenterReviewReq" ? 120_000 : 15_000,
              );
        this.#pending.set(id, {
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

    close() {
        const connection = this.#connection;
        if (!connection) return;
        this.#connection = undefined;
        const wasLoggedIn = this.user !== undefined;
        this.user = undefined;
        this.version = undefined;
        this.generation++;
        connection.close();
        for (const { timer, reply } of this.#pending.values()) {
            clearTimeout(timer);
            reply.reject(new HostError("network", "网关连接已关闭"));
        }
        this.#pending.clear();
        if (wasLoggedIn) this.event("logout");
    }
}
