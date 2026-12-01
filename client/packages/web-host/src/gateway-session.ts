import type { HostUser } from "@skynet/contracts";
import { decodePacket, encodePacket, ownerOf } from "@skynet/app-sdk/platform";
import { GatewaySocket, type SocketFactory } from "./gateway-transport";
import { deferred, HostError, object } from "./support";

export type ResumeCredential = { username: string; token: string };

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

    get maximum() {
        return this.#connection?.frames.maximum ?? 65_536;
    }

    constructor(
        readonly url: string,
        private readonly factory: SocketFactory,
        private readonly event: (name: string) => void,
    ) {}

    private receive(data: string) {
        const packet = decodePacket(data, this.#connection?.frames.maximum);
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

    async registrationStatus() {
        const session = new GatewaySession(this.url, this.factory, () => {});
        try {
            await session.open();
            return await session.request("LoginRegistrationStatusReq", {});
        } finally {
            session.close();
        }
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

    async login(
        username: string,
        credential: Record<string, unknown>,
    ): Promise<ResumeCredential> {
        await this.open();
        try {
            const generation = this.generation;
            const body = await this.request("LoginReq", {
                username,
                ...credential,
            });
            if (this.generation !== generation)
                throw new HostError("network", "登录连接已失效");
            const identity = object(body.identity);
            if (
                identity.username !== username ||
                typeof identity.user_id !== "string" ||
                !identity.user_id
            )
                throw new HostError("protocol", "服务器返回的身份无效");
            const token = body.resume_token || credential.resume_token;
            if (typeof token !== "string" || !token)
                throw new HostError("protocol", "服务器未返回有效会话");
            this.version =
                typeof body.gateway_version === "string"
                    ? body.gateway_version
                    : "";
            this.user = { username, userId: identity.user_id, url: this.url };
            return { username, token };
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
            connection.frames.maximum,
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
                  name === "LoginLogoutReq"
                      ? 2_000
                      : name === "AppCenterReviewReq"
                        ? 120_000
                        : 15_000,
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
