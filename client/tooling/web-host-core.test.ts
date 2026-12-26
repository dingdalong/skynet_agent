import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { afterEach, describe, expect, it, vi } from "vitest";
import { encodePacket } from "@skynet/app-sdk/platform";
import { fromBase64, readFrame, toBase64 } from "@skynet/app-sdk/protocol";
import type { AppEntry } from "../packages/web-host/src/app-catalog";
import {
    createCookieAuthClient,
    GatewaySession,
    type AuthClient,
} from "../packages/web-host/src/gateway-session";
import { GatewaySocket } from "../packages/web-host/src/gateway-transport";
import { HostCore } from "../packages/web-host/src/host-core";
import type { DocumentStore } from "../packages/web-host/src/indexed-db-store";
import { deferred } from "../packages/web-host/src/support";
import {
    WorkerRuntime,
    type Transition,
} from "../packages/web-host/src/worker-runtime";
import { WorkspaceEngine } from "../packages/web-host/src/workspace";

const url = "http://127.0.0.1:18788";
const socketUrl = "ws://127.0.0.1:18788/agent";
type Input = {
    type: string;
    name?: string;
    payload?: Record<string, unknown>;
    state: unknown;
};
type FakeSocket = {
    readyState: number;
    bufferedAmount: number;
    binaryType: string;
    onopen: (() => void) | null;
    onmessage: ((event: { data: ArrayBuffer }) => void) | null;
    onclose: ((event: { code: number }) => void) | null;
    onerror: (() => void) | null;
    send(bytes: Uint8Array): void;
    close(): void;
};

afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
});

const deliver = (socket: FakeSocket, frame: string | Uint8Array) =>
    socket.onmessage?.({
        data: (typeof frame === "string" ? fromBase64(frame) : frame)
            .buffer as ArrayBuffer,
    });

function gateway(catalog?: (id: number) => string | Uint8Array) {
    const sockets: FakeSocket[] = [];
    const factory = () => {
        const socket: FakeSocket = {
            readyState: WebSocket.OPEN,
            bufferedAmount: 0,
            binaryType: "arraybuffer",
            onopen: null,
            onmessage: null,
            onclose: null,
            onerror: null,
            send(bytes) {
                const { app, id } = readFrame(toBase64(bytes));
                if (app === "app-center" && catalog)
                    queueMicrotask(() => deliver(socket, catalog(id)));
                else if (app === "user-management")
                    queueMicrotask(() =>
                        deliver(
                            socket,
                            encodePacket("UserManagementSelfRes", id, {
                                ret: 1,
                                system_role: "user",
                            }),
                        ),
                    );
            },
            close() {
                socket.readyState = WebSocket.CLOSED;
            },
        };
        sockets.push(socket);
        queueMicrotask(() => socket.onopen?.());
        return socket as unknown as WebSocket;
    };
    return { factory, sockets };
}

function defaultAuth(): AuthClient {
    return {
        status: async () => ({ status: "open" }),
        login: async (username) => ({
            ok: true,
            username,
            userId: "fixture-id",
            gatewayVersion: "1.4.0",
        }),
        register: async (username) => ({
            ok: true,
            username,
            userId: "fixture-id",
            gatewayVersion: "1.4.0",
        }),
        resume: async () => ({ ok: false, state: "none" }),
        logout: async () => {},
    };
}

async function harness(
    reduce: (input: Input) => Transition | Promise<Transition>,
    {
        entry = {},
        records = new Map<string, unknown>(),
        catalog,
        auth = defaultAuth(),
        factoryOverride,
        fetcher,
        serverUrl = url,
    }: {
        entry?: Partial<AppEntry>;
        records?: Map<string, unknown>;
        catalog?: (id: number) => string | Uint8Array;
        auth?: AuthClient;
        factoryOverride?: () => WebSocket;
        fetcher?: typeof fetch;
        serverUrl?: string;
    } = {},
) {
    const path = process.env.SKYNET_WORKSPACE_WASM;
    if (!path) throw Error("SKYNET_WORKSPACE_WASM is required");
    const engine = new WorkspaceEngine(
        await WebAssembly.compile(await readFile(path)),
    );
    const app: AppEntry = {
        id: "agent",
        name: "Agent",
        version: "1",
        build: "fixture",
        size: 0,
        networkOrigins: [],
        permissions: ["network", "gateway"],
        defaults: {},
        actions: {},
        html: "<head></head>",
        runtime: "",
        ...entry,
    };
    const store: DocumentStore = {
        async read<T>(key: string) {
            return structuredClone(records.get(key)) as T | undefined;
        },
        async write(key, value) {
            records.set(key, structuredClone(value));
        },
        close() {},
    };
    const seen: Input[] = [];
    const events: string[] = [];
    const logs: Array<{ event: string; detail: Record<string, string> }> = [];
    const network = gateway(catalog);
    const host = new HostCore(
        serverUrl,
        new Map([[app.id, app]]),
        store,
        engine,
        () => ({
            async request(input) {
                seen.push(input as Input);
                return reduce(input as Input);
            },
            stop() {},
        }),
        factoryOverride ?? network.factory,
        (kind) => events.push(kind),
        { version: "test", build: "fixture" },
        auth,
        {
            fetcher,
            logInfo: (event, detail) => logs.push({ event, detail }),
        },
    );
    const open = async () => {
        await host.command("login", {
            url: serverUrl,
            username: "fixture",
            password: "fixture-password",
        });
        await host.command("open", { appId: app.id });
        await vi.waitFor(() =>
            expect(host.snapshot().apps[0].status).toBe("running"),
        );
    };
    const named = (name: string) => seen.filter((input) => input.name === name);
    const state = () =>
        records.get(
            [...records.keys()].find((key) =>
                key.endsWith("/state/" + app.id),
            )!,
        ) as { state: unknown; pendingTasks: string[] };
    return {
        host,
        seen,
        named,
        events,
        logs,
        open,
        records,
        state,
        ...network,
    };
}

// Timers, completions and cancellation follow the same reducer shape.
function tasks(blocker?: Promise<void>) {
    return async (input: Input): Promise<Transition> => {
        const state = input.state ?? { results: [] };
        if (input.name === "launch")
            return {
                state,
                effects: [
                    {
                        id: String(input.payload!.id),
                        kind: "timer.wait",
                        input: {
                            key: String(input.payload!.id),
                            milliseconds: input.payload!.milliseconds,
                        },
                    },
                ],
            };
        if (input.name === "block") await blocker;
        if (input.name === "$effect" && input.payload?.id === "broken")
            throw Error("reducer rejected completion");
        if (input.name === "$effect") {
            const { results } = state as { results: unknown[] };
            return { state: { results: [...results, input.payload] } };
        }
        return { state };
    };
}

describe("browser host actors", () => {
    it("drops a host event that overflows the mailbox without failing the app", async () => {
        const blocker = deferred<void>();
        const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
        const fixture = await harness(
            async (input) => {
                const state = (input.state ?? { frames: 0 }) as {
                    frames: number;
                };
                if (input.name === "connect")
                    return {
                        state,
                        effects: [
                            {
                                id: "open",
                                kind: "socket.open",
                                input: {
                                    key: "partner",
                                    url: "wss://partner.example.test/ws",
                                },
                            },
                        ],
                    };
                if (input.name === "block") await blocker.promise;
                if (input.name === "$resource")
                    return { state: { frames: state.frames + 1 } };
                return { state };
            },
            {
                entry: { networkOrigins: ["wss://partner.example.test"] },
            },
        );
        await fixture.open();
        await fixture.host.appRequest("agent", "command", { name: "connect" });
        await vi.waitFor(() =>
            expect(fixture.named("$effect")).toHaveLength(1),
        );
        const blocked = fixture.host.appRequest("agent", "command", {
            name: "block",
        });
        await vi.waitFor(() => expect(fixture.named("block")).toHaveLength(1));
        const frame = encodePacket("UserManagementSelfRes", 7, { ret: 1 });
        for (let index = 0; index < 70; index++)
            deliver(fixture.sockets[1], frame);
        expect(fixture.host.snapshot().apps[0].status).toBe("running");
        expect(warn).toHaveBeenCalledWith(
            "[web-host]",
            "$resource",
            "agent",
            "应用邮箱已满",
        );
        blocker.resolve();
        await blocked;
        await vi.waitFor(() =>
            expect(fixture.state().state).toEqual({ frames: 64 }),
        );
        expect(fixture.host.snapshot().apps[0].status).toBe("running");
        expect(fixture.sockets[1].readyState).toBe(WebSocket.OPEN);
    });

    it("clears a delivered task even when the reducer rejects its completion", async () => {
        vi.spyOn(console, "warn").mockImplementation(() => {});
        const fixture = await harness(tasks());
        await fixture.open();
        await fixture.host.appRequest("agent", "command", {
            name: "launch",
            payload: { id: "broken", milliseconds: 100 },
        });
        expect(fixture.state().pendingTasks).toEqual(["broken"]);
        await vi.waitFor(() =>
            expect(fixture.named("$effect")).toHaveLength(1),
        );
        await fixture.host.appRequest("agent", "command", { name: "noop" });
        expect(fixture.state().pendingTasks).toEqual([]);
        await fixture.host.command("close", { appId: "agent" });
        await fixture.host.command("open", { appId: "agent" });
        await vi.waitFor(() =>
            expect(fixture.host.snapshot().apps[0].status).toBe("running"),
        );
        expect(fixture.named("$interrupted")).toEqual([]);
    });

    it("rejects a cancellation after the completion already arrived", async () => {
        const blocker = deferred<void>();
        const fixture = await harness(tasks(blocker.promise));
        await fixture.open();
        await fixture.host.appRequest("agent", "command", {
            name: "launch",
            payload: { id: "quick", milliseconds: 100 },
        });
        const blocked = fixture.host.appRequest("agent", "command", {
            name: "block",
        });
        await vi.waitFor(() => expect(fixture.named("block")).toHaveLength(1));
        await new Promise((resolve) => setTimeout(resolve, 150));
        await expect(
            fixture.host.appRequest("agent", "task.cancel", {
                taskId: "quick",
            }),
        ).rejects.toThrow("任务已结束");
        blocker.resolve();
        await blocked;
        await vi.waitFor(() =>
            expect(fixture.named("$effect")).toHaveLength(1),
        );
        expect(fixture.named("$effect")[0].payload).toEqual({
            id: "quick",
            value: {},
        });
        expect(fixture.state().pendingTasks).toEqual([]);
    });

    it("drops a late completion after the task was cancelled", async () => {
        vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
        const fixture = await harness(tasks());
        await fixture.open();
        await fixture.host.appRequest("agent", "command", {
            name: "launch",
            payload: { id: "slow", milliseconds: 1_000 },
        });
        await expect(
            fixture.host.appRequest("agent", "task.cancel", { taskId: "slow" }),
        ).resolves.toEqual({});
        expect(fixture.state().pendingTasks).toEqual([]);
        await vi.advanceTimersByTimeAsync(1_000);
        await fixture.host.appRequest("agent", "command", { name: "noop" });
        expect(fixture.named("$effect").map(({ payload }) => payload)).toEqual([
            { id: "slow", error: "cancelled" },
        ]);
    });
});

describe("browser host restore", () => {
    it("preserves open apps during transient WS disconnect and ends account only on 1006 rejected probe", async () => {
        vi.useFakeTimers();
        vi.spyOn(console, "warn").mockImplementation(() => {});
        let nextFails = false;
        let resumeState: "unavailable" | "rejected" = "unavailable";
        const sockets: FakeSocket[] = [];
        const factoryOverride = () => {
            const socket: FakeSocket = {
                readyState: WebSocket.OPEN,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null,
                onmessage: null,
                onclose: null,
                onerror: null,
                send(bytes) {
                    const { app, id } = readFrame(toBase64(bytes));
                    if (app === "user-management")
                        queueMicrotask(() =>
                            deliver(
                                socket,
                                encodePacket("UserManagementSelfRes", id, {
                                    ret: 1,
                                    system_role: "user",
                                }),
                            ),
                        );
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            sockets.push(socket);
            queueMicrotask(() => {
                if (nextFails) socket.onclose?.({ code: 1006 });
                else socket.onopen?.();
            });
            return socket as unknown as WebSocket;
        };
        const auth: AuthClient = {
            ...defaultAuth(),
            resume: async () =>
                resumeState === "unavailable"
                    ? { ok: false, state: "unavailable", message: "重启中" }
                    : { ok: false, state: "rejected", message: "会话已过期" },
        };
        const fixture = await harness(tasks(), { auth, factoryOverride });
        await fixture.open();
        // 首次断线：保持已登录和已打开的 Agent，向子应用发 $gateway offline 并退避重试。
        nextFails = true;
        sockets[0].onclose?.({ code: 1001 });
        await vi.advanceTimersByTimeAsync(500);
        expect(fixture.host.snapshot().user?.username).toBe("fixture");
        expect(fixture.host.snapshot().apps[0].status).toBe("running");
        expect(
            fixture
                .named("$gateway")
                .some(
                    (item) =>
                        item.payload?.kind === "status" &&
                        item.payload?.status === "offline",
                ),
        ).toBe(true);

        // 重试时 /auth/resume 确认会话被明确吊销，退出账号并回到登录页。
        resumeState = "rejected";
        await vi.advanceTimersByTimeAsync(2_000);
        await vi.waitFor(() => expect(fixture.host.snapshot().user).toBeNull());
        expect(fixture.host.snapshot().auth).toMatchObject({
            status: "idle",
            message: "会话已过期",
        });
    });

    it("handles HttpOnly cookie resume states, retry, and forget cleanly", async () => {
        const logout = vi.fn(async () => {});
        let mode: "unavailable" | "ok" | "rejected" = "unavailable";
        const auth: AuthClient = {
            ...defaultAuth(),
            logout,
            resume: async () => {
                if (mode === "unavailable")
                    return {
                        ok: false,
                        state: "unavailable",
                        message: "网关重启中",
                    };
                if (mode === "rejected")
                    return {
                        ok: false,
                        state: "rejected",
                        message: "登录会话已过期，请重新登录",
                    };
                return {
                    ok: true,
                    username: "fixture",
                    userId: "fixture-id",
                    gatewayVersion: "1.4.0",
                };
            },
        };
        const fixture = await harness(tasks(), { auth });
        await fixture.host.restore();
        expect(fixture.host.snapshot().user).toBeNull();
        expect(fixture.host.snapshot().auth).toMatchObject({
            status: "retry",
            message: "网关重启中",
        });
        expect(logout).not.toHaveBeenCalled();

        mode = "ok";
        await fixture.host.command("auth.retry", {});
        expect(fixture.host.snapshot().user?.username).toBe("fixture");
        expect(fixture.host.snapshot().auth?.status).toBe("idle");

        logout.mockRejectedValueOnce(new Error("退出未确认"));
        await expect(fixture.host.command("logout", {})).rejects.toThrow(
            "退出未确认",
        );
        expect(fixture.host.snapshot().user?.username).toBe("fixture");

        await fixture.host.command("logout", {});
        expect(logout).toHaveBeenCalledTimes(2);
        expect(fixture.host.snapshot().user).toBeNull();

        mode = "unavailable";
        await fixture.host.restore();
        expect(fixture.host.snapshot().auth?.status).toBe("retry");
        await fixture.host.command("auth.forget", {});
        expect(logout).toHaveBeenCalledTimes(3);
        expect(fixture.host.snapshot().auth?.status).toBe("idle");

        mode = "rejected";
        await fixture.host.restore();
        expect(fixture.host.snapshot().auth).toMatchObject({
            status: "idle",
            message: "登录会话已过期，请重新登录",
        });
    });

    it("keeps account active and resumes reconnect when logout fails after WebSocket disconnect", async () => {
        const started = deferred<void>();
        const blocker = deferred<void>();
        const auth: AuthClient = {
            ...defaultAuth(),
            logout: async () => {
                started.resolve();
                await blocker.promise;
                throw new Error("服务端登出失败");
            },
        };
        const fixture = await harness(tasks(), { auth });
        await fixture.open();
        const pendingLogout = fixture.host.command("logout", {});
        await started.promise;
        fixture.sockets[0].onclose?.({ code: 1006 });
        blocker.resolve();
        await expect(pendingLogout).rejects.toThrow("服务端登出失败");
        expect(fixture.host.snapshot().user?.username).toBe("fixture");
        fixture.host.gateway.close();
    });

    it("cookie auth client sends X-Skynet-Auth header and preserves transient errors", async () => {
        const requests: Array<{ url: string; init?: RequestInit }> = [];
        const client = createCookieAuthClient(url, (async (
            input: string | URL | Request,
            init?: RequestInit,
        ) => {
            requests.push({ url: String(input), init });
            if (String(input).endsWith("/auth/status")) {
                return new Response(
                    JSON.stringify({ ok: true, status: "setup_required" }),
                    { status: 200 },
                );
            }
            if (String(input).endsWith("/auth/resume")) {
                return new Response(
                    JSON.stringify({ ok: false, state: "none" }),
                    { status: 200 },
                );
            }
            return new Response(
                JSON.stringify({
                    ok: true,
                    username: "alice",
                    user_id: "u1",
                    gateway_version: "1.4.0",
                }),
                { status: 200 },
            );
        }) as typeof fetch);
        expect(await client.status()).toEqual({ status: "setup_required" });
        expect(await client.resume()).toEqual({ ok: false, state: "none" });
        expect(await client.login("alice", "secret123", true)).toEqual({
            ok: true,
            username: "alice",
            userId: "u1",
            gatewayVersion: "1.4.0",
        });
        expect(requests[0].url).toBe("http://127.0.0.1:18788/auth/status");
        expect(requests[2].url).toBe("http://127.0.0.1:18788/auth/login");
        expect(requests[2].init?.credentials).toBe("same-origin");
        expect(requests[2].init?.redirect).toBe("error");
        expect(requests[2].init?.signal).toBeInstanceOf(AbortSignal);
        expect(
            (requests[2].init?.headers as Record<string, string>)[
                "X-Skynet-Auth"
            ],
        ).toBe("1");
        expect(JSON.parse(String(requests[2].init?.body))).toEqual({
            username: "alice",
            password: "secret123",
            remember_me: true,
        });

        for (const [label, response] of [
            [
                "non-json 200",
                new Response("<html>portal</html>", { status: 200 }),
            ],
            ["302 redirect", new Response(null, { status: 302 })],
            [
                "408 timeout",
                new Response(JSON.stringify({ ok: false }), { status: 408 }),
            ],
            [
                "429 rate limited",
                new Response(JSON.stringify({ ok: false }), { status: 429 }),
            ],
            ["non-json 403", new Response("Forbidden", { status: 403 })],
        ] as const) {
            const transientClient = createCookieAuthClient(
                url,
                (async () => response) as typeof fetch,
            );
            const resumed = await transientClient.resume();
            expect(resumed, label).toMatchObject({
                ok: false,
                state: "unavailable",
            });
        }
    });
});

describe("browser host saved state", () => {
    const key = (records: Map<string, unknown>, state: unknown) => {
        const account = createHash("sha256")
            .update(url + "\0fixture-id")
            .digest("hex");
        records.set("accounts/" + account + "/state/agent", {
            state,
            revision: 1,
            pendingTasks: [],
        });
        return records;
    };
    const load = async (state: unknown, defaults = {}) => {
        const fixture = await harness(tasks(), {
            entry: { defaults },
            records: key(new Map(), state),
        });
        await fixture.open();
        return fixture.seen.find((input) => input.type === "load")!.state;
    };

    it("passes non-object state through and merges defaults only into objects", async () => {
        expect(await load([1, 2], { draft: "" })).toEqual([1, 2]);
        expect(await load(null, { draft: "" })).toBeNull();
        expect(await load({ a: 1 })).toEqual({ a: 1 });
        expect(await load({ a: 1 }, { draft: "" })).toEqual({
            a: 1,
            draft: "",
        });
    });

    it("persists wide and narrow workspace layouts independently across logins", async () => {
        const records = new Map<string, unknown>();
        const first = await harness(tasks(), { records });
        await first.open();
        await first.host.command("undock", { appId: "agent", tier: "narrow" });
        expect(first.host.snapshot().workspace.layouts.wide.dock).toEqual([
            "agent",
        ]);
        expect(first.host.snapshot().workspace.layouts.narrow.dock).toEqual([]);
        expect(first.host.snapshot().workspace.layouts.narrow.desktop).toEqual([
            "agent",
        ]);
        first.host.gateway.close();

        const second = await harness(tasks(), { records });
        await second.open();
        expect(second.host.snapshot().workspace.layouts.wide.dock).toEqual([
            "agent",
        ]);
        expect(second.host.snapshot().workspace.layouts.narrow.dock).toEqual(
            [],
        );
        expect(second.host.snapshot().workspace.layouts.narrow.desktop).toEqual(
            ["agent"],
        );
        second.host.gateway.close();
    });
});

describe("browser App Center catalog", () => {
    // Each catalog page reports the next cursor until the third page; time advances per page.
    function pagedCatalog() {
        const paging = { pages: 0, delay: 0 };
        const respond = (id: number) => {
            paging.pages += 1;
            vi.setSystemTime(Date.now() + paging.delay);
            return encodePacket("AppCenterListRes", id, {
                ret: 1,
                administrator: false,
                catalog: [
                    {
                        app_id: "app-" + paging.pages,
                        name: "应用 " + paging.pages,
                        online: true,
                    },
                ],
                next_app_id: paging.pages < 3 ? "app-" + paging.pages : "",
            });
        };
        return { paging, respond };
    }

    it("merges every page into one catalog", async () => {
        const { paging, respond } = pagedCatalog();
        const fixture = await harness(
            async (input) => ({ state: input.state ?? {} }),
            { entry: { id: "app-center", name: "应用中心" }, catalog: respond },
        );
        await fixture.open();
        vi.useFakeTimers({ toFake: ["Date"] });
        const listed = (await fixture.host.appRequest(
            "app-center",
            "app-center.list",
            {},
        )) as { catalog: { app_id: string }[] };
        expect(listed.catalog.map((item) => item.app_id)).toEqual([
            "app-1",
            "app-2",
            "app-3",
        ]);
        expect(paging.pages).toBe(3);
    });

    it("stops paging after 45 seconds so the host answers before the app's own wait", async () => {
        const { paging, respond } = pagedCatalog();
        const fixture = await harness(
            async (input) => ({ state: input.state ?? {} }),
            { entry: { id: "app-center", name: "应用中心" }, catalog: respond },
        );
        await fixture.open();
        vi.useFakeTimers({ toFake: ["Date"] });
        paging.delay = 30_000;
        await expect(
            fixture.host.appRequest("app-center", "app-center.list", {}),
        ).rejects.toThrow("应用中心目录读取超时");
        // The second page lands at 60 s; no third request is sent.
        expect(paging.pages).toBe(2);
    });
});

describe("browser runtime deadline", () => {
    class FakeWorker {
        onmessage = null;
        onerror = null;
        onmessageerror = null;
        terminated = false;
        postMessage() {}
        terminate() {
            this.terminated = true;
        }
    }

    it.each([
        ["an ordinary app", 1_048_576, 2_000],
        ["an app allowed large frames", 1_048_577, 15_000],
    ])("terminates %s at the native deadline", async (_name, maximum, ms) => {
        vi.useFakeTimers();
        vi.stubGlobal("Worker", FakeWorker);
        vi.spyOn(console, "warn").mockImplementation(() => {});
        const failed = vi.fn();
        const runtime = new WorkerRuntime("", "", failed);
        const request = runtime.request({ type: "load", state: null }, maximum);
        const settled = request.catch((error: Error) => error.message);
        await vi.advanceTimersByTimeAsync(ms - 1);
        expect(failed).not.toHaveBeenCalled();
        await vi.advanceTimersByTimeAsync(1);
        expect(await settled).toBe("业务运行超时");
        expect(failed).toHaveBeenCalledOnce();
    });
});

describe("browser Gateway transport rules", () => {
    it("passes <= 192 KiB raw, fragments up to 4 MiB, and rejects oversized or malformed frames", async () => {
        const sockets: (FakeSocket & { sent: Uint8Array[] })[] = [];
        const factory = () => {
            const sent: Uint8Array[] = [];
            const socket: FakeSocket & { sent: Uint8Array[] } = {
                readyState: WebSocket.OPEN,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null,
                onmessage: null,
                onclose: null,
                onerror: null,
                sent,
                send(bytes) {
                    sent.push(new Uint8Array(bytes));
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            sockets.push(socket);
            queueMicrotask(() => socket.onopen?.());
            return socket as unknown as WebSocket;
        };
        const received: string[] = [];
        const closed: string[] = [];
        const connection = new GatewaySocket(
            url,
            factory,
            (data) => received.push(data),
            (error) => closed.push(error.message),
        );
        await connection.opened;

        // 1. <= 192 KiB raw passthrough
        const raw = new Uint8Array(192 * 1024);
        raw[0] = 1;
        await connection.send(toBase64(raw));
        expect(sockets[0].sent).toHaveLength(1);
        expect(sockets[0].sent[0].byteLength).toBe(192 * 1024);

        // 2. > 192 KiB fragments into <= 256 KiB WS frames and reassembles cleanly
        const medium = new Uint8Array(512 * 1024);
        medium[0] = 2;
        medium[medium.length - 1] = 0x7f;
        await connection.send(toBase64(medium));
        const sentChunks = sockets[0].sent.slice(1);
        expect(sentChunks).toHaveLength(3);
        for (const chunk of sentChunks) {
            expect(chunk.byteLength).toBeLessThanOrEqual(256 * 1024);
            expect(chunk[0]).toBe(5);
            deliver(sockets[0], chunk);
        }
        expect(received).toHaveLength(1);
        expect(received[0]).toBe(toBase64(medium));

        // 3. > 4 MiB rejected before send
        const oversizedMsg = new Uint8Array(4 * 1024 * 1024 + 1);
        oversizedMsg[0] = 1;
        await expect(connection.send(toBase64(oversizedMsg))).rejects.toThrow(
            "过大",
        );

        // 4. Single incoming WS frame > 256 KiB closes socket
        const oversizedFrame = new Uint8Array(256 * 1024 + 1);
        oversizedFrame[0] = 1;
        deliver(sockets[0], oversizedFrame);
        expect(closed[0]).toContain("单帧上限");
        connection.close();

        // 5. Interleaved raw frame mid-fragment closes socket
        const closed2: string[] = [];
        const connection2 = new GatewaySocket(
            url,
            factory,
            () => {},
            (error) => closed2.push(error.message),
        );
        await connection2.opened;
        deliver(sockets[1], sentChunks[0]);
        deliver(sockets[1], new Uint8Array([2, 0, 0, 0, 1, 1, 97]));
        expect(closed2[0]).toContain("分片传输未完成");
        connection2.close();
    });

    it("backs off exponentially when WS fails repeatedly even if /auth/resume succeeds", async () => {
        vi.useFakeTimers();
        let wsAttempts = 0;
        let firstSocket: FakeSocket | undefined;
        const factory = () => {
            wsAttempts++;
            const attempt = wsAttempts;
            const socket: FakeSocket = {
                readyState: WebSocket.OPEN,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null,
                onmessage: null,
                onclose: null,
                onerror: null,
                send() {},
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            if (attempt === 1) {
                firstSocket = socket;
                queueMicrotask(() => socket.onopen?.());
            } else {
                queueMicrotask(() => socket.onclose?.({ code: 1006 }));
            }
            return socket as unknown as WebSocket;
        };
        const resume = vi.fn(async () => ({
            ok: true as const,
            username: "alice",
            userId: "u1",
            gatewayVersion: "1.5.1",
        }));
        const auth: AuthClient = { ...defaultAuth(), resume };
        const session = new GatewaySession(url, factory, auth, () => {});
        try {
            await session.connect("alice", "u1", "1.5.1");
            expect(wsAttempts).toBe(1);

            // 断开初始连接，触发重连（初始 500ms 延迟）。
            firstSocket!.onclose?.({ code: 1006 });
            await vi.advanceTimersByTimeAsync(500);
            expect(wsAttempts).toBe(2);
            expect(resume).toHaveBeenCalledTimes(1);

            // 随后即使 /auth/resume 成功，也必须按指数退避（第 2 次为 2000ms），不得按 200ms 频繁刷接口。
            await vi.advanceTimersByTimeAsync(1_500);
            expect(wsAttempts).toBe(2);
            await vi.advanceTimersByTimeAsync(500);
            expect(wsAttempts).toBe(3);
            expect(resume).toHaveBeenCalledTimes(2);

            // 下一次退避应拉长到 4000ms。
            await vi.advanceTimersByTimeAsync(3_500);
            expect(wsAttempts).toBe(3);
            await vi.advanceTimersByTimeAsync(500);
            expect(wsAttempts).toBe(4);
        } finally {
            session.close();
            vi.useRealTimers();
        }
    });
});

describe("browser host apps.openTest and test_scope", () => {
    it("enforces host.apps permission and validates returned test subdomain URL", async () => {
        const openTestRequests: Array<{ app_id: string; as_admin: boolean }> =
            [];
        let returnedUrl =
            "http://skynet-test-0123456789ab-18788.localhost:18788/#test-ticket=abc123";
        const factoryOverride = () => {
            const socket: FakeSocket = {
                readyState: WebSocket.OPEN,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null,
                onmessage: null,
                onclose: null,
                onerror: null,
                send(bytes) {
                    const frame = readFrame(toBase64(bytes));
                    if (frame.app === "user-management") {
                        queueMicrotask(() =>
                            deliver(
                                socket,
                                encodePacket(
                                    "UserManagementSelfRes",
                                    frame.id,
                                    {
                                        ret: 1,
                                        system_role: "admin",
                                    },
                                ),
                            ),
                        );
                        return;
                    }
                    if (frame.app === "app-center") {
                        openTestRequests.push({
                            app_id: "notes",
                            as_admin: true,
                        });
                        queueMicrotask(() =>
                            deliver(
                                socket,
                                encodePacket("AppCenterOpenTestRes", frame.id, {
                                    ret: 1,
                                    test_url: returnedUrl,
                                }),
                            ),
                        );
                    }
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            queueMicrotask(() => socket.onopen?.());
            return socket as unknown as WebSocket;
        };

        const granted = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: {
                    id: "app-center",
                    name: "应用中心",
                    permissions: ["host.apps", "gateway"],
                },
                factoryOverride,
            },
        );
        await granted.open();
        const opened = await granted.host.appRequest(
            "app-center",
            "apps.openTest",
            { appId: "notes", asAdmin: false },
        );
        expect(opened).toEqual({ __hostOpenUrl: returnedUrl });
        expect(openTestRequests).toHaveLength(1);

        returnedUrl = "https://evil.example.com/#test-ticket=leak";
        await expect(
            granted.host.appRequest("app-center", "apps.openTest", {
                appId: "notes",
                asAdmin: true,
            }),
        ).rejects.toThrow("测试链接无效");
        granted.host.gateway.close();

        const denied = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: { id: "echo", name: "Echo", permissions: [] },
                factoryOverride,
            },
        );
        await denied.open();
        await expect(
            denied.host.appRequest("echo", "apps.openTest", {
                appId: "notes",
                asAdmin: true,
            }),
        ).rejects.toThrow("没有该宿主权限");
        denied.host.gateway.close();

        // 外网单域名部署下，远程客户端直接拒绝 apps.openTest 且不向服务端发送 AppCenterOpenTestReq。
        const remoteRequestsBefore = openTestRequests.length;
        const remote = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: {
                    id: "app-center",
                    name: "应用中心",
                    permissions: ["host.apps", "gateway"],
                },
                factoryOverride,
                serverUrl: "https://skynet.example.com",
            },
        );
        await remote.open();
        await expect(
            remote.host.appRequest("app-center", "apps.openTest", {
                appId: "notes",
                asAdmin: true,
            }),
        ).rejects.toThrow("外网单域名部署");
        expect(openTestRequests).toHaveLength(remoteRequestsBefore);
        remote.host.gateway.close();
    });

    it("redeems test ticket, skips role fetch, auto-installs target test app, and enters test_expired on rejection", async () => {
        const testUrl = "http://skynet-test-0123456789ab-18788.localhost:18788";
        const files: Record<string, Uint8Array> = {
            "ui/index.html": new TextEncoder().encode(
                "<!doctype html><html><body>Notes Test</body></html>",
            ),
            "runtime.js": new TextEncoder().encode(
                "globalThis.SkynetApp = { initialState: () => ({}), reduce: (s) => ({ state: s }) };",
            ),
        };
        const shaHex = (data: Uint8Array) =>
            createHash("sha256").update(data).digest("hex");
        const manifestBytes = new TextEncoder().encode(
            JSON.stringify({
                schemaVersion: 1,
                minimumHostVersion: 1,
                stateVersion: 1,
                id: "notes",
                name: "Notes",
                version: "0.1.0",
                permissions: ["gateway"],
                networkOrigins: [],
                actions: {},
                files: {
                    "ui/index.html": shaHex(files["ui/index.html"]),
                    "runtime.js": shaHex(files["runtime.js"]),
                },
            }),
        );
        const pkgDigest = shaHex(manifestBytes);
        const allFiles: Record<string, Uint8Array> = {
            "manifest.json": manifestBytes,
            ...files,
        };
        let roleRequests = 0;
        const factoryOverride = () => {
            const socket: FakeSocket = {
                readyState: WebSocket.OPEN,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null,
                onmessage: null,
                onclose: null,
                onerror: null,
                send(bytes) {
                    const frame = readFrame(toBase64(bytes));
                    if (frame.app === "user-management") {
                        roleRequests += 1;
                        return;
                    }
                    if (frame.app === "app-center") {
                        // First call is AppCenterListReq, subsequent calls are AppCenterClientPackageFileReq
                        const raw = frame.payload;
                        const hash = new DataView(
                            raw.buffer,
                            raw.byteOffset,
                            raw.byteLength,
                        ).getUint32(0, false);
                        // Compute FNV-1a hash for AppCenterListReq
                        let listHash = 0x811c9dc5;
                        for (const ch of "skynet.agent.v1.AppCenterListReq") {
                            listHash =
                                Math.imul(
                                    listHash ^ ch.charCodeAt(0),
                                    0x01000193,
                                ) >>> 0;
                        }
                        if (hash === listHash) {
                            queueMicrotask(() =>
                                deliver(
                                    socket,
                                    encodePacket("AppCenterListRes", frame.id, {
                                        ret: 1,
                                        administrator: false,
                                        catalog: [
                                            {
                                                app_id: "notes",
                                                name: "Notes",
                                                online: true,
                                                version: "0.1.0",
                                                is_test: true,
                                                client: {
                                                    version: "0.1.0",
                                                    build: pkgDigest.slice(
                                                        0,
                                                        12,
                                                    ),
                                                    digest: pkgDigest,
                                                    size: manifestBytes.length,
                                                    permissions: ["gateway"],
                                                    network_origins: [],
                                                },
                                            },
                                        ],
                                    }),
                                ),
                            );
                        } else {
                            // Extract path string from protobuf payload (simple substring match against known files)
                            const text = new TextDecoder().decode(
                                raw.subarray(4),
                            );
                            const matched =
                                Object.keys(allFiles).find((name) =>
                                    text.includes(name),
                                ) ?? "manifest.json";
                            const data = allFiles[matched];
                            queueMicrotask(() =>
                                deliver(
                                    socket,
                                    encodePacket(
                                        "AppCenterClientPackageFileRes",
                                        frame.id,
                                        {
                                            ret: 1,
                                            size: data.byteLength,
                                            data: toBase64(data),
                                        },
                                    ),
                                ),
                            );
                        }
                    }
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            queueMicrotask(() => socket.onopen?.());
            return socket as unknown as WebSocket;
        };

        const path = process.env.SKYNET_WORKSPACE_WASM;
        if (!path) throw Error("SKYNET_WORKSPACE_WASM is required");
        const engine = new WorkspaceEngine(
            await WebAssembly.compile(await readFile(path)),
        );
        const records = new Map<string, unknown>();
        const store: DocumentStore = {
            async read<T>(key: string) {
                return structuredClone(records.get(key)) as T | undefined;
            },
            async write(key, value) {
                records.set(key, structuredClone(value));
            },
            close() {},
        };
        const redeemTestTicket = vi.fn(async (ticket: string) =>
            ticket === "valid-ticket"
                ? {
                      ok: true as const,
                      username: "dev",
                      userId: "u-dev",
                      gatewayVersion: "1.7.0",
                      testScope: { appId: "notes", asAdmin: true },
                  }
                : {
                      ok: false as const,
                      state: "rejected" as const,
                      message: "测试链接已失效",
                  },
        );
        const host = new HostCore(
            testUrl,
            new Map(),
            store,
            engine,
            () => ({
                async request(input) {
                    return { state: (input as Input).state ?? {} };
                },
                stop() {},
            }),
            factoryOverride,
            () => {},
            { version: "test", build: "fixture" },
            { ...defaultAuth(), redeemTestTicket },
        );
        await host.restore("valid-ticket");
        expect(redeemTestTicket).toHaveBeenCalledWith("valid-ticket");
        await vi.waitFor(() => {
            const snap = host.snapshot();
            expect(snap.testScope).toEqual({ appId: "notes", asAdmin: true });
            expect(snap.workspace.panes).toEqual(["notes"]);
            expect(snap.apps.find((a) => a.id === "notes")?.status).toBe(
                "running",
            );
        });
        expect(roleRequests).toBe(0);
        host.gateway.close();

        const expiredHost = new HostCore(
            testUrl,
            new Map(),
            store,
            engine,
            () => ({
                async request() {
                    return { state: {} };
                },
                stop() {},
            }),
            factoryOverride,
            () => {},
            { version: "test", build: "fixture" },
            { ...defaultAuth(), redeemTestTicket },
        );
        await expiredHost.restore("expired-ticket");
        expect(expiredHost.snapshot().user).toBeNull();
        expect(expiredHost.snapshot().auth).toMatchObject({
            status: "test_expired",
            message: "测试链接已失效",
        });
    });

    it("enforces gateway permission, path traversal checks, X-Skynet-Auth header, download validation, and per-app 3-concurrency queue on http.*", async () => {
        let active = 0;
        let peak = 0;
        const gates: Array<() => void> = [];
        const seenHeaders: Array<Record<string, string>> = [];
        const mockFetch = async function (
            this: unknown,
            input: RequestInfo | URL,
            init?: RequestInit,
        ) {
            if (this !== undefined && this !== globalThis) {
                throw new TypeError("Illegal invocation");
            }
            const reqUrl = new URL(String(input));
            seenHeaders.push(
                Object.fromEntries(new Headers(init?.headers).entries()),
            );
            if (reqUrl.pathname.endsWith("/queued")) {
                active += 1;
                peak = Math.max(peak, active);
                await new Promise<void>((resolve) => {
                    gates.push(resolve);
                });
                active -= 1;
                return new Response(JSON.stringify({ ok: true }), {
                    status: 200,
                    headers: { "content-type": "application/json" },
                });
            }
            if (reqUrl.pathname.endsWith("/img")) {
                return new Response(new Uint8Array([137, 80, 78, 71]), {
                    status: 200,
                    headers: { "content-type": "image/svg+xml" },
                });
            }
            if (reqUrl.pathname.endsWith("/img-404")) {
                return new Response(JSON.stringify({ error: "原图不存在" }), {
                    status: 404,
                    headers: { "content-type": "application/json" },
                });
            }
            if (reqUrl.pathname.endsWith("/img-429")) {
                return new Response(
                    JSON.stringify({ error: "并发数超限，请稍后重试" }),
                    {
                        status: 429,
                        headers: { "content-type": "application/json" },
                    },
                );
            }
            return new Response(JSON.stringify({ ok: true }), {
                status: 200,
                headers: { "content-type": "application/json" },
            });
        } as typeof fetch;

        // 1. App with gateway permission: 6 concurrent requests strictly cap at 3 in-flight and all succeed.
        const { host } = await harness((input) => ({ state: input.state }), {
            fetcher: mockFetch,
        });
        await host.command("login", {
            url,
            username: "alice",
            password: "secret",
            rememberMe: false,
        });
        await host.command("open", { appId: "agent" });
        host.presentation("agent");
        const batch = Array.from({ length: 6 }, (_, i) =>
            host.appRequest("agent", "http.request", {
                method: "GET",
                path: `/queued?i=${i}`,
            }),
        );
        await vi.waitFor(() => expect(gates).toHaveLength(3));
        expect(peak).toBe(3);
        expect(active).toBe(3);
        while (gates.length > 0) {
            gates.shift()?.();
            await new Promise((r) => setTimeout(r, 0));
        }
        const results = await Promise.all(batch);
        expect(results).toHaveLength(6);
        expect(peak).toBe(3);

        // 2. Mutating POST attaches X-Skynet-Auth: 1 and strips forbidden Cookie/Authorization.
        seenHeaders.length = 0;
        await host.appRequest("agent", "http.request", {
            method: "POST",
            path: "/files/mkdir",
            body: JSON.stringify({ name: "src" }),
            headers: {
                Authorization: "Bearer evil",
                Cookie: "skynet_session_v1=evil",
                "Content-Type": "application/json",
            },
        });
        expect(seenHeaders[0]["x-skynet-auth"]).toBe("1");
        expect(seenHeaders[0].authorization).toBeUndefined();
        expect(seenHeaders[0].cookie).toBeUndefined();

        // 3. Path traversal rejected; download returns validated path + sanitized filename.
        await expect(
            host.appRequest("agent", "http.request", {
                method: "GET",
                path: "/../app-center/secret",
            }),
        ).rejects.toThrow("目录跳转");
        await expect(
            host.appRequest("agent", "http.request", {
                method: "GET",
                path: "/%2e%2e/other",
            }),
        ).rejects.toThrow("目录跳转");
        const dl = (await host.appRequest("agent", "http.download", {
            path: "/files/content?path=a.txt&mode=download",
            filename: "../bad/name?.txt",
        })) as { __hostDownloadPath: string; filename: string };
        expect(dl.__hostDownloadPath).toBe(
            "/apps/agent/files/content?path=a.txt&mode=download",
        );
        expect(dl.filename).not.toContain("/");
        expect(dl.filename).not.toContain("?");

        // 4. Asset preview downgrades non-raster SVG MIME to application/octet-stream,
        // and passes through non-2xx HTTP status (404 / 429) for UI retry vs missing handling.
        const asset = (await host.appRequest("agent", "http.assetUrl", {
            path: "/img",
        })) as { blob: Blob; contentType: string };
        expect(asset.contentType).toBe("application/octet-stream");
        expect(asset.blob.type).toBe("application/octet-stream");
        const asset404 = (await host.appRequest("agent", "http.assetUrl", {
            path: "/img-404",
        })) as { status: number; error: string };
        expect(asset404).toEqual({ status: 404, error: "原图不存在" });
        const asset429 = (await host.appRequest("agent", "http.assetUrl", {
            path: "/img-429",
        })) as { status: number; error: string };
        expect(asset429).toEqual({
            status: 429,
            error: "并发数超限，请稍后重试",
        });
        host.gateway.close();

        // 5. App without gateway permission is rejected.
        const noPerm = await harness((input) => ({ state: input.state }), {
            entry: { permissions: ["storage"] },
            fetcher: mockFetch,
        });
        await noPerm.host.command("login", {
            url,
            username: "bob",
            password: "secret",
            rememberMe: false,
        });
        await noPerm.host.command("open", { appId: "agent" });
        noPerm.host.presentation("agent");
        await expect(
            noPerm.host.appRequest("agent", "http.request", {
                method: "GET",
                path: "/files",
            }),
        ).rejects.toThrow();
        noPerm.host.gateway.close();
    });

    it("streams slow responses past idle timeout when chunks progress, aborts on stall, preserves uploads across WS reconnect, and aborts on close()", async () => {
        const uploadSignals: AbortSignal[] = [];
        const uploadFinishers: Array<() => void> = [];
        const slowFetch = (async (
            input: RequestInfo | URL,
            init?: RequestInit,
        ) => {
            const reqUrl = new URL(String(input));
            if (reqUrl.pathname.endsWith("/slow-stream")) {
                const stream = new ReadableStream<Uint8Array>({
                    async start(controller) {
                        for (let i = 0; i < 4; i += 1) {
                            await new Promise((r) => setTimeout(r, 30));
                            controller.enqueue(
                                new TextEncoder().encode(String(i)),
                            );
                        }
                        controller.close();
                    },
                });
                return new Response(stream, {
                    status: 200,
                    headers: { "content-type": "text/plain" },
                });
            }
            if (reqUrl.pathname.endsWith("/stall-stream")) {
                const stream = new ReadableStream<Uint8Array>({
                    start(controller) {
                        controller.enqueue(new TextEncoder().encode("head"));
                    },
                });
                return new Response(stream, {
                    status: 200,
                    headers: { "content-type": "text/plain" },
                });
            }
            if (reqUrl.pathname.endsWith("/slow-upload")) {
                if (init?.signal) uploadSignals.push(init.signal);
                await new Promise<void>((resolve, reject) => {
                    uploadFinishers.push(resolve);
                    init?.signal?.addEventListener(
                        "abort",
                        () => reject(new Error("aborted")),
                        { once: true },
                    );
                });
                return new Response(JSON.stringify({ ok: true }), {
                    status: 201,
                    headers: { "content-type": "application/json" },
                });
            }
            return new Response(JSON.stringify({ ok: true }), {
                status: 200,
                headers: { "content-type": "application/json" },
            });
        }) as typeof fetch;

        const { host, sockets } = await harness(
            (input) => ({ state: input.state }),
            {
                fetcher: slowFetch,
                auth: {
                    ...defaultAuth(),
                    resume: async () => ({
                        ok: true,
                        username: "alice",
                        userId: "u-alice",
                        gatewayVersion: "1.8.3",
                    }),
                },
            },
        );
        host.gateway.httpHeaderTimeoutMs = 150;
        host.gateway.httpBodyIdleTimeoutMs = 80;
        await host.command("login", {
            url,
            username: "alice",
            password: "secret",
            rememberMe: false,
        });
        await host.command("open", { appId: "agent" });
        host.presentation("agent");

        // 1. Slow chunked response totaling ~120ms (> 80ms bodyIdleMs) succeeds because every gap is 30ms < 80ms.
        const slowRes = (await host.appRequest("agent", "http.request", {
            method: "GET",
            path: "/slow-stream",
        })) as { status: number; body: string };
        expect(slowRes.status).toBe(200);
        expect(slowRes.body).toBe("0123");

        // 2. Stalled response stream with zero progress for 80ms aborts with timeout.
        await expect(
            host.appRequest("agent", "http.request", {
                method: "GET",
                path: "/stall-stream",
            }),
        ).rejects.toThrow("超时");

        // 3. Transient WebSocket disconnect does NOT abort in-flight upload; upload finishes cleanly.
        const inFlight = host.appRequest("agent", "http.upload", {
            path: "/slow-upload",
            file: new Blob(["hello"], { type: "text/plain" }),
        });
        await vi.waitFor(() => expect(uploadSignals.length).toBe(1));
        sockets[0].onclose?.({ code: 1006, reason: "" } as CloseEvent);
        expect(uploadSignals[0].aborted).toBe(false);
        uploadFinishers[0]();
        const uploaded = (await inFlight) as { status: number };
        expect(uploaded.status).toBe(201);

        // 4. Reconnect WS, start another upload, then call gateway.close() (logout/session end) -> immediately aborts.
        await vi.waitFor(() => expect(host.gateway.isOnline).toBe(true));
        const doomed = host.appRequest("agent", "http.upload", {
            path: "/slow-upload",
            file: new Blob(["bye"], { type: "text/plain" }),
        });
        await vi.waitFor(() => expect(uploadSignals.length).toBe(2));
        host.gateway.close();
        expect(uploadSignals[1].aborted).toBe(true);
        await expect(doomed).rejects.toThrow("网关连接已关闭");
    });

    it("aborts controller and cancels response body immediately when declared content-length exceeds limit", async () => {
        const events: string[] = [];
        const oversizedFetch = (async (
            input: RequestInfo | URL,
            init?: RequestInit,
        ) => {
            const reqUrl = new URL(String(input));
            init?.signal?.addEventListener(
                "abort",
                () => events.push(`abort:${reqUrl.pathname}`),
                { once: true },
            );
            const stream = new ReadableStream<Uint8Array>({
                cancel() {
                    events.push(`cancel:${reqUrl.pathname}`);
                },
            });
            return new Response(stream, {
                status: 200,
                headers: {
                    "content-type": reqUrl.pathname.endsWith("/huge-asset")
                        ? "image/png"
                        : "text/plain",
                    "content-length": String(10 * 1024 * 1024),
                },
            });
        }) as typeof fetch;

        const { host } = await harness((input) => ({ state: input.state }), {
            fetcher: oversizedFetch,
        });
        await host.command("login", {
            url,
            username: "alice",
            password: "secret",
            rememberMe: false,
        });
        await host.command("open", { appId: "agent" });
        host.presentation("agent");

        await expect(
            host.appRequest("agent", "http.request", {
                method: "GET",
                path: "/huge-text",
            }),
        ).rejects.toThrow("文本读取上限");
        await expect(
            host.appRequest("agent", "http.assetUrl", {
                path: "/huge-asset",
            }),
        ).rejects.toThrow("5 MiB 上限");

        await vi.waitFor(() => {
            expect(events).toContain("abort:/apps/agent/huge-text");
            expect(events).toContain("cancel:/apps/agent/huge-text");
            expect(events).toContain("abort:/apps/agent/huge-asset");
            expect(events).toContain("cancel:/apps/agent/huge-asset");
        });
        host.gateway.close();
    });
});

describe("browser host user-management permissions boundary", () => {
    it("allows only builtin settings to call user-management.setPermissions and rejects removed legacy actions", async () => {
        const sentFrames: Array<{
            app: string;
            id: number;
            bytes: Uint8Array;
        }> = [];
        const sockets: FakeSocket[] = [];
        const factoryOverride = () => {
            const socket: FakeSocket = {
                readyState: WebSocket.OPEN,
                bufferedAmount: 0,
                binaryType: "arraybuffer",
                onopen: null,
                onmessage: null,
                onclose: null,
                onerror: null,
                send(bytes) {
                    const frame = readFrame(toBase64(bytes));
                    sentFrames.push({
                        app: frame.app,
                        id: frame.id,
                        bytes: new Uint8Array(bytes),
                    });
                    if (frame.app === "user-management") {
                        const isSelf =
                            sentFrames.filter(
                                (entry) => entry.app === "user-management",
                            ).length === 1;
                        queueMicrotask(() =>
                            deliver(
                                socket,
                                isSelf
                                    ? encodePacket(
                                          "UserManagementSelfRes",
                                          frame.id,
                                          {
                                              ret: 1,
                                              system_role: "super_admin",
                                          },
                                      )
                                    : encodePacket(
                                          "UserManagementSetPermissionsRes",
                                          frame.id,
                                          {
                                              ret: 1,
                                              account: {
                                                  user_id: "u-target",
                                                  username: "tester",
                                                  system_role: "admin",
                                                  app_admin_ids: ["agent"],
                                              },
                                          },
                                      ),
                            ),
                        );
                    }
                },
                close() {
                    socket.readyState = WebSocket.CLOSED;
                },
            };
            sockets.push(socket);
            queueMicrotask(() => socket.onopen?.());
            return socket as unknown as WebSocket;
        };

        const settingsFixture = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: { id: "settings", name: "设置" },
                factoryOverride,
            },
        );
        await settingsFixture.open();

        // Builtin settings succeeds on unified user-management.setPermissions.
        const saved = (await settingsFixture.host.appRequest(
            "settings",
            "user-management.setPermissions",
            {
                user_id: "u-target",
                expected_system_role: "user",
                expected_app_admin_ids: ["app-center"],
                system_role: "admin",
                app_admin_changes: [
                    { app_id: "app-center", enabled: false },
                    { app_id: "agent", enabled: true },
                ],
            },
        )) as {
            account: {
                user_id: string;
                system_role: string;
                app_admin_ids: string[];
            };
        };
        expect(saved.account).toMatchObject({
            user_id: "u-target",
            system_role: "admin",
            app_admin_ids: ["agent"],
        });

        // Removed legacy write actions are rejected even for builtin settings.
        await expect(
            settingsFixture.host.appRequest(
                "settings",
                "user-management.setSystemRole",
                { user_id: "u-target", system_role: "admin" },
            ),
        ).rejects.toThrow("Web 不支持此应用请求");
        await expect(
            settingsFixture.host.appRequest(
                "settings",
                "user-management.setAppAdmin",
                { user_id: "u-target", app_id: "agent", enabled: true },
            ),
        ).rejects.toThrow("Web 不支持此应用请求");
        settingsFixture.host.gateway.close();

        // Non-settings apps (e.g. agent) cannot invoke user-management.setPermissions.
        const agentFixture = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: { id: "agent", name: "Agent" },
            },
        );
        await agentFixture.open();
        await expect(
            agentFixture.host.appRequest(
                "agent",
                "user-management.setPermissions",
                {
                    user_id: "u-target",
                    expected_system_role: "user",
                    expected_app_admin_ids: [],
                    app_admin_changes: [{ app_id: "agent", enabled: true }],
                },
            ),
        ).rejects.toThrow("应用没有该宿主权限");
        agentFixture.host.gateway.close();
    });

    it("logs full build versions at lifecycle boundaries without extra catalog calls or sensitive data", async () => {
        let catalogCalls = 0;
        const fixture = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: {
                    id: "settings",
                    name: "设置",
                    version: "1.5.2",
                    build: "112233445566",
                },
                auth: {
                    ...defaultAuth(),
                    login: async (username) => ({
                        ok: true,
                        username,
                        userId: "u-secret-id",
                        gatewayVersion: "1.9.0+aabbccddeeff",
                    }),
                },
                catalog: (id) => {
                    catalogCalls += 1;
                    return encodePacket("AppCenterListRes", id, {
                        ret: 1,
                        administrator: false,
                        catalog: [
                            {
                                app_id: "agent",
                                name: "Agent",
                                version: "1.19.0+012345abcdef",
                                online: true,
                            },
                            {
                                app_id: "offline",
                                name: "Offline",
                                version: "0.1.0",
                                online: false,
                            },
                        ],
                    });
                },
            },
        );
        expect(fixture.logs).toEqual([
            {
                event: "versions.init",
                detail: {
                    host: "test+fixture",
                    apps: "settings=1.5.2+112233445566",
                },
            },
        ]);

        await fixture.open();
        // Login/connect logs full versions without triggering any catalog request.
        expect(catalogCalls).toBe(0);
        expect(fixture.logs.at(-1)).toEqual({
            event: "versions.connected",
            detail: {
                host: "test+fixture",
                gateway: "1.9.0+aabbccddeeff",
                apps: "settings=1.5.2+112233445566",
            },
        });

        await fixture.host.appRequest(
            "settings",
            "settings.onlineVersions",
            {},
        );
        expect(catalogCalls).toBe(1);
        expect(fixture.logs.at(-1)).toEqual({
            event: "versions.online",
            detail: {
                host: "test+fixture",
                gateway: "1.9.0+aabbccddeeff",
                online: "agent=1.19.0+012345abcdef",
            },
        });

        const serialized = JSON.stringify(fixture.logs);
        expect(serialized).not.toContain("fixture-password");
        expect(serialized).not.toContain("u-secret-id");
        fixture.host.gateway.close();
    });

    it("injects systemRole, permissionsRevision and about only for settings and rejects non-boolean rememberMe/asAdmin", async () => {
        const thirdParty = await harness(
            async (input) => ({
                state: input.state ?? {},
            }),
            {
                entry: {
                    id: "notes",
                    name: "Notes",
                    source: "catalog",
                    permissions: ["host.apps"],
                },
            },
        );
        await expect(
            thirdParty.host.command("login", {
                url,
                username: "fixture",
                password: "fixture-password",
                rememberMe: "false",
            }),
        ).rejects.toThrow("rememberMe 必须是布尔值");

        await thirdParty.open();
        const thirdPartySnap = thirdParty.host.presentation("notes").snapshot;
        expect(thirdPartySnap.systemRole).toBeUndefined();
        expect(thirdPartySnap.permissionsRevision).toBeUndefined();
        expect(thirdPartySnap.about).toBeUndefined();

        await expect(
            thirdParty.host.appRequest("notes", "apps.openTest", {
                appId: "demo-app",
                asAdmin: "false",
            }),
        ).rejects.toThrow("asAdmin 必须是布尔值");
        thirdParty.host.gateway.close();

        const settingsFixture = await harness(
            async (input) => ({ state: input.state ?? {} }),
            {
                entry: {
                    id: "settings",
                    name: "设置",
                    permissions: ["user.identity"],
                },
            },
        );
        await settingsFixture.open();
        const settingsSnap =
            settingsFixture.host.presentation("settings").snapshot;
        expect(settingsSnap.systemRole).toBe("user");
        expect(typeof settingsSnap.permissionsRevision).toBe("number");
        expect(settingsSnap.about?.clientVersion).toBe("test");
        settingsFixture.host.gateway.close();
    });
});
