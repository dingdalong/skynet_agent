import {
    fromBase64,
    gatewayMaxMessageBytes,
    toBase64,
} from "@skynet/app-sdk/protocol";
import { deferred, HostError } from "./support";

export type SocketFactory = (url: string) => WebSocket;

export class GatewaySocket {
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
        receive: (data: string) => void,
        private readonly disconnected: (error: HostError) => void,
    ) {
        this.socket = factory(url);
        this.socket.binaryType = "arraybuffer";
        this.#timer = setTimeout(
            () => this.fail(new HostError("timeout", "连接网关超时")),
            15_000,
        );
        this.socket.onopen = () => {
            clearTimeout(this.#timer);
            this.#opened.resolve();
        };
        this.socket.onerror = () =>
            this.fail(new HostError("network", "网关连接失败"));
        this.socket.onclose = ({ code }: CloseEvent) =>
            this.fail(new HostError("network", "网关连接已断开 " + code));
        this.socket.onmessage = ({ data }: MessageEvent<unknown>) => {
            try {
                if (!(data instanceof ArrayBuffer))
                    throw new HostError("protocol", "网关必须发送二进制消息");
                const bytes = new Uint8Array(data);
                if (!bytes.length || bytes.length > gatewayMaxMessageBytes)
                    throw new HostError(
                        "size",
                        `业务消息超过单帧上限 ${gatewayMaxMessageBytes} 字节`,
                    );
                receive(toBase64(bytes));
            } catch (error) {
                this.fail(
                    error instanceof HostError
                        ? error
                        : new HostError(
                              "protocol",
                              "无法解码网关消息：" + String(error),
                          ),
                );
            }
        };
    }

    async send(text: string) {
        if (this.#closed || this.#waiting >= 64)
            throw new HostError("network", "网关不可用或发送队列已满");
        const bytes = fromBase64(text, gatewayMaxMessageBytes);
        if (!bytes.length || bytes.length > gatewayMaxMessageBytes)
            throw new HostError(
                "size",
                `业务消息超过单帧上限 ${gatewayMaxMessageBytes} 字节`,
            );
        ++this.#waiting;
        const write = this.#writeTail.then(async () => {
            const until = performance.now() + 15_000;
            while (
                !this.#closed &&
                this.socket.bufferedAmount > 2 * gatewayMaxMessageBytes
            ) {
                if (performance.now() >= until) {
                    this.fail(new HostError("timeout", "发送队列长时间未排空"));
                    break;
                }
                await new Promise<void>((resolve) => setTimeout(resolve, 10));
            }
            if (this.#closed || this.socket.readyState !== WebSocket.OPEN)
                throw new HostError("network", "网关连接已关闭");
            this.socket.send(bytes as Uint8Array<ArrayBuffer>);
        });
        this.#writeTail = write.catch(() => {});
        try {
            await write;
        } finally {
            --this.#waiting;
        }
    }

    private fail(error: HostError) {
        if (this.#closed) return;
        console.warn("[web-host] gateway socket", error.kind, error.message);
        this.close(error);
    }

    close(error = new HostError("network", "网关连接已关闭")) {
        if (this.#closed) return;
        this.#closed = true;
        clearTimeout(this.#timer);
        this.socket.onopen =
            this.socket.onmessage =
            this.socket.onerror =
            this.socket.onclose =
                null;
        this.socket.close();
        this.#opened.reject(error);
        this.disconnected(error);
    }
}
