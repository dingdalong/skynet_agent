import { encodePacket } from "@skynet/app-sdk/platform";
import { fromBase64, readFrame, toBase64 } from "@skynet/app-sdk/protocol";
import { afterEach, expect, it, vi } from "vitest";
import { GatewaySession } from "../packages/web-host/src/gateway-session";
import { ResourceBroker } from "../packages/web-host/src/resource-broker";

const serverUrl = "http://127.0.0.1:18788";
const url = "ws://127.0.0.1:18788/agent";
const partnerOrigin = "wss://partner.example.test";
const partnerUrl = "wss://partner.example.test/ws";

function fixtureSockets(autoOpen = true) {
    type Socket = {
        readyState: number;
        bufferedAmount: number;
        binaryType: string;
        onopen: (() => void) | null;
        onmessage: ((event: { data: string | ArrayBuffer }) => void) | null;
        onclose: ((event: { code: number }) => void) | null;
        onerror: (() => void) | null;
        send: (data: string | Uint8Array) => void;
        close: () => void;
    };
    const sockets: Socket[] = [];
    const urls: string[] = [];
    const frames: ReturnType<typeof readFrame>[] = [];
    const sentRaw: Array<string | Uint8Array> = [];
    const factory = (target: string) => {
        urls.push(target);
        const socket: Socket = {
            readyState: WebSocket.OPEN,
            bufferedAmount: 0,
            binaryType: "arraybuffer",
            onopen: null,
            onmessage: null,
            onclose: null,
            onerror: null,
            send: (data) => {
                sentRaw.push(data);
                if (data instanceof Uint8Array) {
                    try {
                        frames.push(readFrame(toBase64(data)));
                    } catch {
                        // Raw external binary payloads are not gateway protobuf frames.
                    }
                }
            },
            close() {
                socket.readyState = WebSocket.CLOSED;
            },
        };
        sockets.push(socket);
        if (autoOpen) queueMicrotask(() => socket.onopen?.());
        return socket as unknown as WebSocket;
    };
    const receive = (
        socket: Socket,
        name: string,
        id: number,
        data: Record<string, unknown>,
    ) =>
        socket.onmessage?.({
            data: fromBase64(encodePacket(name, id, data))
                .buffer as ArrayBuffer,
        });
    return { factory, sockets, urls, frames, sentRaw, receive };
}

afterEach(() => vi.useRealTimers());

it("bounds timers and cancels replacements and outstanding waits on close", async () => {
    vi.useFakeTimers();
    const broker = new ResourceBroker(url, fixtureSockets().factory, () => {});
    const wait = (key: string, milliseconds: number) =>
        broker.request("timer.wait", { key, milliseconds });
    await expect(wait("short", 99)).rejects.toThrow("计时器");
    await expect(wait("long", 60_001)).rejects.toThrow("计时器");
    const pending = Array.from({ length: 8 }, (_, index) =>
        wait(String(index), 60_000).catch((error: Error) => error.message),
    );
    await expect(wait("overflow", 100)).rejects.toThrow("上限");
    const replacement = wait("0", 100);
    await expect(pending[0]).resolves.toContain("替换");
    await vi.advanceTimersByTimeAsync(100);
    await expect(replacement).resolves.toEqual({});
    broker.close();
    expect(await Promise.all(pending.slice(1))).toEqual(
        Array(7).fill("计时器已取消或替换"),
    );
});

it("closes socket handshakes and blocks stale keys, overflow and backpressure", async () => {
    vi.useFakeTimers();
    const factory = fixtureSockets(false);
    const events = vi.fn();
    const broker = new ResourceBroker(
        url,
        factory.factory,
        events,
        [partnerOrigin],
        serverUrl,
    );
    const open = (key: string, target = partnerUrl) =>
        broker.request("socket.open", { key, url: target });
    await expect(open("denied", "ws://localhost/agent")).rejects.toThrow(
        "无权访问",
    );
    await expect(open("gateway", url)).rejects.toThrow("无权访问");
    const failed = expect(open("timeout")).rejects.toThrow("超时");
    await vi.advanceTimersByTimeAsync(15_000);
    await failed;
    const opening = open("partner");
    factory.sockets[1].onopen?.();
    const first = await opening;
    await broker.request("socket.close", { key: "partner", ...first });
    const reopening = open("partner");
    factory.sockets[2].onopen?.();
    const second = await reopening;
    expect(second).not.toEqual(first);
    const data = toBase64(new Uint8Array([1, 2, 3, 4]));
    const send = (connection: { connectionId?: unknown }) =>
        broker.request("socket.send", { key: "partner", data, ...connection });
    await expect(send(first)).rejects.toThrow("连接已失效");
    await expect(
        broker.request("socket.close", { key: "partner", connectionId: 123 }),
    ).rejects.toThrow("无效连接标识");
    await broker.request("socket.close", { key: "partner", ...first });
    await expect(send(second)).resolves.toEqual(second);
    const other = Array.from({ length: 7 }, (_, index) =>
        open(String(index)).catch((error: Error) => error.message),
    );
    await expect(open("overflow")).rejects.toThrow("数量已达上限");
    factory.sockets[2].bufferedAmount = 600_000;
    const backedUp = Promise.allSettled(
        Array.from({ length: 64 }, () => send(second)),
    );
    await expect(send(second)).rejects.toThrow("发送队列已满");
    broker.close();
    await vi.advanceTimersByTimeAsync(10);
    expect((await backedUp).every(({ status }) => status === "rejected")).toBe(
        true,
    );
    expect(await Promise.all(other)).toEqual(Array(7).fill("连接已关闭"));
    expect(events).not.toHaveBeenCalled();
});

it("supports standard external WebSocket text and raw binary including leading 0x05 and enforces 256 KiB frame cap", async () => {
    const factory = fixtureSockets(true);
    const events: Record<string, unknown>[] = [];
    const broker = new ResourceBroker(
        url,
        factory.factory,
        (event) => events.push(event),
        [partnerOrigin],
        serverUrl,
    );
    const opened = await broker.request("socket.open", {
        key: "ext",
        url: partnerUrl,
    });
    const socket = factory.sockets[0];

    // Send & receive UTF-8 text frames.
    await broker.request("socket.send", {
        key: "ext",
        connectionId: opened.connectionId,
        text: "hello-世界",
    });
    expect(factory.sentRaw[0]).toBe("hello-世界");
    socket.onmessage?.({ data: "reply-文本" });
    expect(events.at(-1)).toEqual({
        key: "ext",
        connectionId: opened.connectionId,
        text: "reply-文本",
    });

    // Send & receive raw binary frames starting with 0x05 without gateway 9-byte fragmentation framing.
    const markerLeading = new Uint8Array([0x05, 0x01, 0x02, 0x03, 0xff]);
    const markerB64 = toBase64(markerLeading);
    await broker.request("socket.send", {
        key: "ext",
        connectionId: opened.connectionId,
        data: markerB64,
    });
    expect(factory.sentRaw[1]).toBeInstanceOf(Uint8Array);
    expect([...(factory.sentRaw[1] as Uint8Array)]).toEqual([
        0x05, 0x01, 0x02, 0x03, 0xff,
    ]);
    socket.onmessage?.({
        data: markerLeading.buffer.slice(0),
    });
    expect(events.at(-1)).toEqual({
        key: "ext",
        connectionId: opened.connectionId,
        data: markerB64,
    });

    // Reject both text and data, neither, or oversized (> 256 KiB) payloads.
    await expect(
        broker.request("socket.send", {
            key: "ext",
            text: "a",
            data: markerB64,
        }),
    ).rejects.toThrow("text 或 base64 data");
    await expect(broker.request("socket.send", { key: "ext" })).rejects.toThrow(
        "text 或 base64 data",
    );
    await expect(
        broker.request("socket.send", {
            key: "ext",
            text: "a".repeat(256 * 1024 + 1),
        }),
    ).rejects.toThrow("上限");
    await expect(
        broker.request("socket.send", {
            key: "ext",
            data: toBase64(new Uint8Array(256 * 1024 + 1)),
        }),
    ).rejects.toThrow("二进制消息");

    // Oversized inbound frame disconnects with size error.
    socket.onmessage?.({
        data: new Uint8Array(256 * 1024 + 1).buffer,
    });
    expect(events.at(-1)).toMatchObject({
        key: "ext",
        connectionId: opened.connectionId,
        error: expect.stringContaining("上限"),
    });
    broker.close();
});

it("blocks apps from opening sockets to the gateway or host origin even if declared in networkOrigins", async () => {
    const factory = fixtureSockets(true);
    const broker = new ResourceBroker(
        "ws://skynet-18788.localhost:18788/agent",
        factory.factory,
        () => {},
        [
            "ws://skynet-18788.localhost:18788",
            "wss://skynet-18788.localhost:18788",
            "ws://skynet-18788.localhost:19999",
            "wss://host.example.test",
            "wss://partner.example.test",
        ],
        "https://host.example.test",
    );
    for (const blocked of [
        "ws://skynet-18788.localhost:18788/agent",
        "wss://skynet-18788.localhost:18788/agent",
        "ws://skynet-18788.localhost:19999/other",
        "wss://host.example.test/agent",
        "wss://partner.example.test/ws#frag",
        "wss://user:pass@partner.example.test/ws",
    ]) {
        await expect(
            broker.request("socket.open", { key: "bad", url: blocked }),
        ).rejects.toThrow("无权访问");
    }
    const ok = await broker.request("socket.open", {
        key: "partner",
        url: "wss://partner.example.test/ws",
    });
    expect(ok.connectionId).toBeTruthy();
    expect(factory.urls).toEqual(["wss://partner.example.test/ws"]);
    broker.close();
});

it("connects directly on upgrade, multiplexes app requests, and reconnects or rejects on 1006", async () => {
    vi.useFakeTimers();
    const fixture = fixtureSockets();
    const notify = vi.fn();
    let resumeResult: Awaited<
        ReturnType<
            import("../packages/web-host/src/gateway-session").AuthClient["resume"]
        >
    > = {
        ok: false,
        state: "rejected",
        message: "登录会话已过期，请重新登录",
    };
    const session = new GatewaySession(
        serverUrl,
        fixture.factory,
        { resume: async () => resumeResult },
        notify,
    );
    await expect(session.connect("", "fixture-id", "1.4.0")).rejects.toThrow(
        "身份无效",
    );
    const connected = session.connect("fixture", "fixture-id", "1.4.0");
    await vi.advanceTimersByTimeAsync(0);
    await expect(connected).resolves.toEqual({
        username: "fixture",
        userId: "fixture-id",
        url: serverUrl,
    });
    expect(fixture.urls).toEqual([url]);
    expect(session.version).toBe("1.4.0");
    fixture.receive(fixture.sockets[0], "UserManagementChangedNtf", 0, {});
    expect(notify).toHaveBeenCalledWith(
        expect.objectContaining({
            kind: "platform",
            name: "UserManagementChangedNtf",
            app: "user-management",
        }),
    );

    const response = session.request("UserManagementSelfReq", {});
    await vi.advanceTimersByTimeAsync(0);
    fixture.receive(fixture.sockets[0], "AppCenterListRes", 1, { ret: 1 });
    fixture.receive(fixture.sockets[0], "UserManagementSelfRes", 1, { ret: 1 });
    await expect(response).resolves.toMatchObject({ ret: 1 });
    const timeout = expect(
        session.request("UserManagementSelfReq", {}),
    ).rejects.toThrow("超时");
    await vi.advanceTimersByTimeAsync(15_000);
    await timeout;
    expect(fixture.frames.map(({ id }) => id)).toEqual([1, 2]);

    const queue = Promise.allSettled(
        Array.from({ length: 64 }, () =>
            session.request("UserManagementSelfReq", {}),
        ),
    );
    await expect(session.request("UserManagementSelfReq", {})).rejects.toThrow(
        "太多在途请求",
    );
    session.close();
    expect((await queue).every(({ status }) => status === "rejected")).toBe(
        true,
    );
    expect(session.user).toBeUndefined();
});
