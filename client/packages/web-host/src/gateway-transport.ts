import { decodePacket } from "@skynet/app-sdk/platform";
import { fromBase64, readFrame, toBase64 } from "@skynet/app-sdk/protocol";
import { deferred, HostError } from "./support";

export const gatewayChunkBytes = 65_536;
const fragmentBytes = 9;

export class GatewayFrames {
    maximum = gatewayChunkBytes;
    #partial?: Uint8Array;
    #offset = 0;

    *split(packet: Uint8Array) {
        if (packet.length > this.maximum)
            throw new HostError("size", "消息超过网关上限");
        if (packet.length <= gatewayChunkBytes) {
            yield packet;
            return;
        }
        for (
            let offset = 0;
            offset < packet.length;
            offset += gatewayChunkBytes
        ) {
            const data = packet.subarray(offset, offset + gatewayChunkBytes);
            const frame = new Uint8Array(fragmentBytes + data.length);
            const view = new DataView(frame.buffer);
            view.setUint8(0, 5);
            view.setUint32(1, packet.length);
            view.setUint32(5, offset);
            frame.set(data, fragmentBytes);
            yield frame;
        }
    }

    accept(bytes: Uint8Array) {
        if (bytes[0] !== 5) {
            if (
                !bytes.length ||
                this.#partial ||
                bytes.length > gatewayChunkBytes
            )
                throw new HostError("protocol", "无效的网关消息");
            return bytes;
        }
        if (bytes.length < fragmentBytes)
            throw new HostError("protocol", "无效的分片头");
        const view = new DataView(
            bytes.buffer,
            bytes.byteOffset,
            bytes.byteLength,
        );
        const total = view.getUint32(1);
        const offset = view.getUint32(5);
        const length = bytes.length - fragmentBytes;
        // Same rule as the Gateway and native hosts: a part may be shorter than a full chunk.
        if (
            total <= gatewayChunkBytes ||
            total > this.maximum ||
            offset !== this.#offset ||
            (this.#partial && total !== this.#partial.length) ||
            length === 0 ||
            length > Math.min(gatewayChunkBytes, total - offset)
        )
            throw new HostError("protocol", "无效的网关分片");
        this.#partial ??= new Uint8Array(total);
        this.#partial.set(bytes.subarray(fragmentBytes), offset);
        this.#offset += length;
        if (this.#offset !== total) return;
        const packet = this.#partial;
        this.#partial = undefined;
        this.#offset = 0;
        return packet;
    }
}

export type SocketFactory = (url: string) => WebSocket;

export class GatewaySocket {
    readonly frames = new GatewayFrames();
    readonly socket: WebSocket;
    #opened = deferred<void>();
    #writeTail = Promise.resolve();
    #waiting = 0;
    #closed = false;
    #authenticated = false;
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
                const packet = this.frames.accept(new Uint8Array(data));
                if (!packet) return;
                const text = toBase64(packet);
                const header = readFrame(text, this.frames.maximum);
                if (header.app === "login" && !this.#authenticated) {
                    const { name, body } = decodePacket(
                        text,
                        this.frames.maximum,
                    );
                    if (name === "LoginRes" && body.ret === 1) {
                        const limit = Number(body.max_message_bytes);
                        if (
                            !Number.isInteger(limit) ||
                            limit < gatewayChunkBytes ||
                            limit > 0xffff_ffff
                        )
                            throw new HostError("protocol", "网关消息上限无效");
                        this.frames.maximum = limit;
                        this.#authenticated = true;
                    }
                }
                receive(text);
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
        const bytes = fromBase64(text, this.frames.maximum);
        ++this.#waiting;
        const write = this.#writeTail.then(async () => {
            for (const frame of this.frames.split(bytes)) {
                const until = performance.now() + 15_000;
                while (
                    !this.#closed &&
                    this.socket.bufferedAmount > 2 * gatewayChunkBytes
                ) {
                    if (performance.now() >= until) {
                        this.fail(
                            new HostError("timeout", "发送队列长时间未排空"),
                        );
                        break;
                    }
                    await new Promise<void>((resolve) =>
                        setTimeout(resolve, 10),
                    );
                }
                if (this.#closed || this.socket.readyState !== WebSocket.OPEN)
                    throw new HostError("network", "网关连接已关闭");
                this.socket.send(frame as Uint8Array<ArrayBuffer>);
            }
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
