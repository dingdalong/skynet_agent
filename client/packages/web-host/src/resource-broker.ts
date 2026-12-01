import { GatewaySocket, type SocketFactory } from "./gateway-transport";
import { deferred, HostError } from "./support";

type Connection = { id: string; socket: GatewaySocket };
type Timer = { cancel: () => void };

export class ResourceBroker {
    #sockets = new Map<string, Connection>();
    #timers = new Map<string, Timer>();

    constructor(
        private readonly gatewayURL: string,
        private readonly factory: SocketFactory,
        private readonly receive: (event: Record<string, unknown>) => void,
    ) {}

    async request(kind: string, input: Record<string, unknown>) {
        const key = input.key;
        if (typeof key !== "string" || !key || key.length > 64)
            throw new HostError("resource", "无效资源标识");
        switch (kind) {
            case "timer.wait":
                return this.timer(key, input.milliseconds);
            case "socket.open":
                if (input.url !== this.gatewayURL)
                    throw new HostError(
                        "network",
                        "Agent 必须使用当前登录的网关",
                    );
                return this.open(key);
            case "socket.send": {
                const connection = this.#sockets.get(key);
                if (
                    !connection ||
                    (input.connectionId !== undefined &&
                        input.connectionId !== connection.id) ||
                    typeof input.data !== "string" ||
                    input.text !== undefined
                )
                    throw new HostError(
                        "resource",
                        "连接已失效或不是二进制网关消息",
                    );
                await connection.socket.send(input.data);
                if (this.#sockets.get(key) !== connection)
                    throw new HostError("resource", "发送连接已失效");
                return { connectionId: connection.id };
            }
            case "socket.close": {
                const connection = this.#sockets.get(key);
                if (
                    connection &&
                    (input.connectionId === undefined ||
                        input.connectionId === connection.id)
                ) {
                    this.#sockets.delete(key);
                    connection.socket.close();
                }
                return {};
            }
            default:
                throw new HostError("capability", "不支持此资源操作");
        }
    }

    private timer(key: string, ms: unknown) {
        if (
            typeof ms !== "number" ||
            !Number.isInteger(ms) ||
            ms < 100 ||
            ms > 60_000 ||
            (this.#timers.size >= 8 && !this.#timers.has(key))
        )
            throw new HostError("timer", "无效的计时器或已超过数量上限");
        this.#timers.get(key)?.cancel();
        const reply = deferred<Record<string, unknown>>();
        const ref = setTimeout(() => {
            this.#timers.delete(key);
            reply.resolve({});
        }, ms);
        this.#timers.set(key, {
            cancel: () => {
                clearTimeout(ref);
                reply.reject(new HostError("timer", "计时器已取消或替换"));
            },
        });
        return reply.promise;
    }

    private async open(key: string) {
        let connection = this.#sockets.get(key);
        if (!connection) {
            if (this.#sockets.size >= 8)
                throw new HostError("network", "连接数量已达上限");
            const id = crypto.randomUUID();
            let opened = false;
            const socket = new GatewaySocket(
                this.gatewayURL,
                this.factory,
                (data) => this.receive({ key, connectionId: id, data }),
                (error) => {
                    if (this.#sockets.get(key)?.id !== id) return;
                    this.#sockets.delete(key);
                    if (opened)
                        this.receive({
                            key,
                            connectionId: id,
                            error: error.message,
                        });
                },
            );
            connection = { id, socket };
            this.#sockets.set(key, connection);
            void socket.opened.then(
                () => {
                    opened = true;
                },
                () => {},
            );
        }
        await connection.socket.opened;
        if (this.#sockets.get(key) !== connection)
            throw new HostError("network", "连接已失效");
        return { connectionId: connection.id };
    }

    close() {
        for (const [key, { socket }] of this.#sockets) {
            this.#sockets.delete(key);
            socket.close();
        }
        for (const { cancel } of this.#timers.values()) cancel();
        this.#timers.clear();
    }
}
