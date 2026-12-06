import {
    fromBase64,
    gatewayFragmentChunkBytes,
    gatewayFragmentHeaderBytes,
    gatewayFragmentMarker,
    gatewayMaxFrameBytes,
    gatewayMaxMessageBytes,
    toBase64,
} from "@skynet/app-sdk/protocol";
import { deferred, HostError } from "./support";

export type SocketFactory = (url: string) => WebSocket;

interface FragmentBuffer {
    total: number;
    received: number;
    parts: Uint8Array[];
}

function splitFrames(bytes: Uint8Array): Uint8Array<ArrayBuffer>[] {
    if (bytes.length <= gatewayFragmentChunkBytes) {
        return [bytes as Uint8Array<ArrayBuffer>];
    }
    const frames: Uint8Array<ArrayBuffer>[] = [];
    for (
        let offset = 0;
        offset < bytes.length;
        offset += gatewayFragmentChunkBytes
    ) {
        const end = Math.min(offset + gatewayFragmentChunkBytes, bytes.length);
        const chunk = bytes.subarray(offset, end);
        const frame = new Uint8Array(gatewayFragmentHeaderBytes + chunk.length);
        const view = new DataView(frame.buffer);
        frame[0] = gatewayFragmentMarker;
        view.setUint32(1, bytes.length);
        view.setUint32(5, offset);
        frame.set(chunk, gatewayFragmentHeaderBytes);
        frames.push(frame);
    }
    return frames;
}

export class GatewaySocket {
    readonly socket: WebSocket;
    #opened = deferred<void>();
    #writeTail = Promise.resolve();
    #waiting = 0;
    #closed = false;
    #fragment: FragmentBuffer | undefined;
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
                const packet = this.#reassemble(bytes);
                if (packet) receive(toBase64(packet));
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

    #reassemble(frame: Uint8Array): Uint8Array | undefined {
        if (!frame.length) throw new HostError("protocol", "空消息帧");
        if (frame.length > gatewayMaxFrameBytes)
            throw new HostError(
                "size",
                `业务消息超过单帧上限 ${gatewayMaxFrameBytes} 字节`,
            );
        if (frame[0] !== gatewayFragmentMarker) {
            if (this.#fragment)
                throw new HostError("protocol", "分片传输未完成时收到非分片帧");
            return frame;
        }
        if (frame.length <= gatewayFragmentHeaderBytes)
            throw new HostError("protocol", "分片帧头或载荷不完整");
        const view = new DataView(
            frame.buffer,
            frame.byteOffset,
            frame.byteLength,
        );
        const total = view.getUint32(1);
        const offset = view.getUint32(5);
        const chunk = frame.subarray(gatewayFragmentHeaderBytes);
        if (total > gatewayMaxMessageBytes)
            throw new HostError(
                "size",
                `业务消息超过整包上限 ${gatewayMaxMessageBytes} 字节`,
            );
        if (total <= gatewayFragmentChunkBytes)
            throw new HostError("protocol", "小消息不允许分片");
        if (chunk.length > gatewayFragmentChunkBytes)
            throw new HostError("size", "分片载荷超过上限");
        if (offset + chunk.length > total)
            throw new HostError("protocol", "分片偏移越界");
        if (
            offset + chunk.length < total &&
            chunk.length !== gatewayFragmentChunkBytes
        )
            throw new HostError("protocol", "非末片大小无效");
        if (!this.#fragment) {
            if (offset !== 0)
                throw new HostError("protocol", "首片偏移必须为 0");
            this.#fragment = {
                total,
                received: chunk.length,
                parts: [chunk],
            };
            return undefined;
        }
        if (
            total !== this.#fragment.total ||
            offset !== this.#fragment.received
        )
            throw new HostError("protocol", "分片总长或偏移不连续");
        this.#fragment.parts.push(chunk);
        this.#fragment.received = offset + chunk.length;
        if (this.#fragment.received < this.#fragment.total) return undefined;
        const complete = new Uint8Array(this.#fragment.total);
        let cursor = 0;
        for (const part of this.#fragment.parts) {
            complete.set(part, cursor);
            cursor += part.length;
        }
        this.#fragment = undefined;
        return complete;
    }

    async send(text: string) {
        if (this.#closed || this.#waiting >= 64)
            throw new HostError("network", "网关不可用或发送队列已满");
        const bytes = fromBase64(text, gatewayMaxMessageBytes);
        if (!bytes.length || bytes.length > gatewayMaxMessageBytes)
            throw new HostError(
                "size",
                `业务消息超过整包上限 ${gatewayMaxMessageBytes} 字节`,
            );
        const frames = splitFrames(bytes);
        ++this.#waiting;
        const write = this.#writeTail.then(async () => {
            for (const frame of frames) {
                const until = performance.now() + 15_000;
                while (
                    !this.#closed &&
                    this.socket.bufferedAmount > 2 * gatewayMaxFrameBytes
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
                this.socket.send(frame);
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
        this.#fragment = undefined;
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
