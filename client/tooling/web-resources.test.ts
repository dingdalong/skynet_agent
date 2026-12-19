import { encodePacket } from "@skynet/app-sdk/platform";
import { fromBase64, readFrame, toBase64 } from "@skynet/app-sdk/protocol";
import { afterEach, expect, it, vi } from "vitest";
import { GatewaySession } from "../packages/web-host/src/gateway-session";
import { ResourceBroker } from "../packages/web-host/src/resource-broker";

const serverUrl = "http://127.0.0.1:18788";
const url = "ws://127.0.0.1:18788/agent";

function fixtureSockets(autoOpen = true) {
    type Socket = {
        readyState: number;
        bufferedAmount: number;
        binaryType: string;
        onopen: (() => void) | null;
        onmessage: ((event: { data: ArrayBuffer }) => void) | null;
        send: (data: Uint8Array) => void;
        close: () => void;
    };
    const sockets: Socket[] = [];
    const urls: string[] = [];
    const frames: ReturnType<typeof readFrame>[] = [];
    const factory = (target: string) => {
        urls.push(target);
        const socket: Socket = {
            readyState: WebSocket.OPEN,
            bufferedAmount: 0,
            binaryType: "arraybuffer",
            onopen: null,
            onmessage: null,
            send: (data) => frames.push(readFrame(toBase64(data))),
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
    return { factory, sockets, urls, frames, receive };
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
    const broker = new ResourceBroker(url, factory.factory, events);
    const open = (key: string, target = url) =>
        broker.request("socket.open", { key, url: target });
    await expect(open("agent", "ws://localhost/agent")).rejects.toThrow(
        "当前登录的网关",
    );
    const failed = expect(open("timeout")).rejects.toThrow("超时");
    await vi.advanceTimersByTimeAsync(15_000);
    await failed;
    const opening = open("agent");
    factory.sockets[1].onopen?.();
    const first = await opening;
    await broker.request("socket.close", { key: "agent", ...first });
    const reopening = open("agent");
    factory.sockets[2].onopen?.();
    const second = await reopening;
    expect(second).not.toEqual(first);
    const data = encodePacket("UserManagementSelfReq", 1, {});
    const send = (connection: { connectionId?: unknown }) =>
        broker.request("socket.send", { key: "agent", data, ...connection });
    await expect(send(first)).rejects.toThrow("连接已失效");
    await broker.request("socket.close", { key: "agent", ...first });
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
    expect(await Promise.all(other)).toEqual(Array(7).fill("网关连接已关闭"));
    expect(events).not.toHaveBeenCalled();
});

it("blocks third-party apps from opening sockets to the gateway or host origin even if declared in networkOrigins", async () => {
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
        false,
        "https://host.example.test",
    );
    for (const blocked of [
        "ws://skynet-18788.localhost:18788/agent",
        "wss://skynet-18788.localhost:18788/agent",
        "ws://skynet-18788.localhost:19999/other",
        "wss://host.example.test/agent",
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
