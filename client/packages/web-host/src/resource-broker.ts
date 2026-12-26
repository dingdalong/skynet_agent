import {
    fromBase64,
    gatewayMaxFrameBytes,
    toBase64,
} from "@skynet/app-sdk/protocol";
import type { SocketFactory } from "./gateway-transport";
import { deferred, HostError } from "./support";

const textEncoder = new TextEncoder();
const maxQueuedSends = 64;
const backpressureBytes = 512_000;

class ExternalSocket {
    readonly socket: WebSocket;
    #opened = deferred<void>();
    #writeTail = Promise.resolve();
    #waiting = 0;
    #closed = false;
    #timer: ReturnType<typeof setTimeout>;
    readonly opened = this.#opened.promise;

    constructor(
        url: string,
        factory: SocketFactory,
        receive: (payload: { text: string } | { data: string }) => void,
        private readonly disconnected: (error: HostError) => void,
    ) {
        this.socket = factory(url);
        this.socket.binaryType = "arraybuffer";
        this.#timer = setTimeout(
            () => this.fail(new HostError("timeout", "连接超时")),
            15_000,
        );
        this.socket.onopen = () => {
            clearTimeout(this.#timer);
            this.#opened.resolve();
        };
        this.socket.onerror = () =>
            this.fail(new HostError("network", "连接失败"));
        this.socket.onclose = ({ code }: CloseEvent) =>
            this.fail(new HostError("network", "连接已断开 " + code));
        this.socket.onmessage = ({ data }: MessageEvent<unknown>) => {
            try {
                if (typeof data === "string") {
                    if (
                        textEncoder.encode(data).length > gatewayMaxFrameBytes
                    ) {
                        throw new HostError(
                            "size",
                            `消息超过单帧上限 ${gatewayMaxFrameBytes} 字节`,
                        );
                    }
                    receive({ text: data });
                    return;
                }
                if (data instanceof ArrayBuffer || ArrayBuffer.isView(data)) {
                    const bytes =
                        data instanceof ArrayBuffer
                            ? new Uint8Array(data)
                            : new Uint8Array(
                                  data.buffer,
                                  data.byteOffset,
                                  data.byteLength,
                              );
                    if (bytes.length > gatewayMaxFrameBytes) {
                        throw new HostError(
                            "size",
                            `消息超过单帧上限 ${gatewayMaxFrameBytes} 字节`,
                        );
                    }
                    receive({ data: toBase64(bytes) });
                    return;
                }
                throw new HostError("protocol", "不支持的 WebSocket 消息类型");
            } catch (error) {
                this.fail(
                    error instanceof HostError
                        ? error
                        : new HostError(
                              "protocol",
                              "无法读取 WebSocket 消息：" + String(error),
                          ),
                );
            }
        };
    }

    send(payload: string | Uint8Array): Promise<void> {
        if (this.#closed || this.socket.readyState !== WebSocket.OPEN) {
            return Promise.reject(new HostError("network", "连接不可用"));
        }
        if (this.#waiting >= maxQueuedSends) {
            return Promise.reject(
                new HostError("backpressure", "发送队列已满"),
            );
        }
        this.#waiting += 1;
        const job = this.#writeTail.then(async () => {
            try {
                while (
                    !this.#closed &&
                    this.socket.readyState === WebSocket.OPEN &&
                    this.socket.bufferedAmount >= backpressureBytes
                ) {
                    await new Promise<void>((resolve) =>
                        setTimeout(resolve, 10),
                    );
                }
                if (this.#closed || this.socket.readyState !== WebSocket.OPEN) {
                    throw new HostError("network", "连接已关闭");
                }
                this.socket.send(
                    typeof payload === "string"
                        ? payload
                        : (payload as Uint8Array<ArrayBuffer>),
                );
            } finally {
                this.#waiting -= 1;
            }
        });
        this.#writeTail = job.then(
            () => {},
            () => {},
        );
        return job;
    }

    close() {
        this.#closeWith(new HostError("network", "连接已关闭"), false);
    }

    private fail(error: HostError) {
        this.#closeWith(error, true);
    }

    #closeWith(error: HostError, notify: boolean) {
        if (this.#closed) return;
        this.#closed = true;
        clearTimeout(this.#timer);
        this.socket.onopen = null;
        this.socket.onmessage = null;
        this.socket.onerror = null;
        this.socket.onclose = null;
        try {
            this.socket.close();
        } catch {
            // Ignore close errors on already-closed sockets.
        }
        this.#opened.reject(error);
        if (notify) this.disconnected(error);
    }
}

type Connection = { id: string; socket: ExternalSocket };
type Timer = { cancel: () => void };

export class ResourceBroker {
    #sockets = new Map<string, Connection>();
    #timers = new Map<string, Timer>();

    constructor(
        private readonly gatewayURL: string,
        private readonly factory: SocketFactory,
        private readonly receive: (event: Record<string, unknown>) => void,
        private readonly allowedOrigins: readonly string[] = [],
        private readonly hostOrigin?: string,
    ) {}

    private isBlockedHostOrigin(target: URL): boolean {
        const candidates = [this.gatewayURL, this.hostOrigin];
        if (typeof self !== "undefined" && self.location?.href) {
            candidates.push(self.location.href);
        }
        const targetHost = target.host.toLowerCase();
        const targetHostname = target.hostname.toLowerCase();
        for (const candidate of candidates) {
            if (!candidate) continue;
            try {
                const parsed = new URL(candidate);
                if (parsed.origin === "null") continue;
                if (
                    parsed.host.toLowerCase() === targetHost ||
                    parsed.hostname.toLowerCase() === targetHostname
                ) {
                    return true;
                }
            } catch {
                // Ignore unparseable candidate.
            }
        }
        return false;
    }

    private allowedUrl(raw: unknown): string | null {
        if (typeof raw !== "string" || !raw) return null;
        let target: URL;
        try {
            target = new URL(raw);
        } catch {
            return null;
        }
        if (
            target.origin === "null" ||
            (target.protocol !== "wss:" && target.protocol !== "ws:") ||
            target.username ||
            target.password ||
            target.hash
        ) {
            return null;
        }
        if (this.isBlockedHostOrigin(target)) return null;
        for (const allowed of this.allowedOrigins) {
            try {
                const parsed = new URL(allowed);
                if (
                    parsed.origin !== "null" &&
                    parsed.protocol === target.protocol &&
                    parsed.origin === target.origin
                ) {
                    return raw;
                }
            } catch {
                // Ignore invalid configured origin.
            }
        }
        return null;
    }

    async request(kind: string, input: Record<string, unknown>) {
        const key = input.key;
        if (typeof key !== "string" || !key || key.length > 64) {
            throw new HostError("resource", "无效资源标识");
        }
        switch (kind) {
            case "timer.wait":
                return this.timer(key, input.milliseconds);
            case "socket.open": {
                const targetUrl = this.allowedUrl(input.url);
                if (!targetUrl) {
                    throw new HostError("network", "应用无权访问该网络来源");
                }
                return this.open(key, targetUrl);
            }
            case "socket.send": {
                const connection = this.#sockets.get(key);
                if (
                    !connection ||
                    (input.connectionId !== undefined &&
                        input.connectionId !== connection.id)
                ) {
                    throw new HostError("resource", "连接已失效或不存在");
                }
                const hasText = input.text !== undefined;
                const hasData = input.data !== undefined;
                if (hasText === hasData) {
                    throw new HostError(
                        "resource",
                        "仅允许提供单条 text 或 base64 data 消息",
                    );
                }
                let payload: string | Uint8Array;
                if (hasText) {
                    if (typeof input.text !== "string") {
                        throw new HostError("resource", "文本消息格式无效");
                    }
                    if (
                        textEncoder.encode(input.text).length >
                        gatewayMaxFrameBytes
                    ) {
                        throw new HostError(
                            "size",
                            `消息超过单帧上限 ${gatewayMaxFrameBytes} 字节`,
                        );
                    }
                    payload = input.text;
                } else {
                    if (typeof input.data !== "string") {
                        throw new HostError("resource", "二进制消息格式无效");
                    }
                    try {
                        payload = fromBase64(input.data, gatewayMaxFrameBytes);
                    } catch (error) {
                        throw new HostError(
                            "resource",
                            error instanceof Error
                                ? error.message
                                : "无效或过大的二进制消息",
                        );
                    }
                }
                await connection.socket.send(payload);
                if (this.#sockets.get(key) !== connection) {
                    throw new HostError("resource", "发送连接已失效");
                }
                return { connectionId: connection.id };
            }
            case "socket.close": {
                if (
                    input.connectionId !== undefined &&
                    typeof input.connectionId !== "string"
                ) {
                    throw new HostError("resource", "无效连接标识");
                }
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
        ) {
            throw new HostError("timer", "无效的计时器或已超过数量上限");
        }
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

    private async open(key: string, targetUrl: string) {
        let connection = this.#sockets.get(key);
        if (!connection) {
            if (this.#sockets.size >= 8) {
                throw new HostError("network", "连接数量已达上限");
            }
            const id = crypto.randomUUID();
            let opened = false;
            const socket = new ExternalSocket(
                targetUrl,
                this.factory,
                (payload) =>
                    this.receive({ key, connectionId: id, ...payload }),
                (error) => {
                    if (this.#sockets.get(key)?.id !== id) return;
                    this.#sockets.delete(key);
                    if (opened) {
                        this.receive({
                            key,
                            connectionId: id,
                            error: error.message,
                        });
                    }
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
        if (this.#sockets.get(key) !== connection) {
            throw new HostError("network", "连接已失效");
        }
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
