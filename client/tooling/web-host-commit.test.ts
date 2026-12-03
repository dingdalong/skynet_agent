import { readFile } from "node:fs/promises";
import { runInNewContext } from "node:vm";
import { expect, it, vi } from "vitest";
import { encodePacket } from "@skynet/app-sdk/platform";
import { fromBase64, readFrame, toBase64 } from "@skynet/app-sdk/protocol";
import type { AppEntry } from "../packages/web-host/src/app-catalog";
import { HostCore } from "../packages/web-host/src/host-core";
import type { DocumentStore } from "../packages/web-host/src/indexed-db-store";
import { deferred } from "../packages/web-host/src/support";
import { WorkspaceEngine } from "../packages/web-host/src/workspace";
import { invokeRuntime } from "../packages/web-host/src/runtime-worker";
import vector from "./host-behavior/commit.json";

function socket() {
    const value = {
        readyState: WebSocket.OPEN,
        bufferedAmount: 0,
        binaryType: "arraybuffer",
        onopen: null as (() => void) | null,
        onmessage: null as ((event: { data: ArrayBuffer }) => void) | null,
        close() {},
        send(bytes: Uint8Array) {
            const { app, id } = readFrame(toBase64(bytes));
            const frame =
                app === "login"
                    ? encodePacket("LoginRes", id, {
                          ret: 1,
                          identity: { user_id: "fixture", username: "fixture" },
                          resume_token: "fixture-token",
                          max_message_bytes: 65_536,
                      })
                    : encodePacket("UserManagementSelfRes", id, {
                          ret: 1,
                          system_role: "user",
                      });
            queueMicrotask(() =>
                value.onmessage?.({
                    data: fromBase64(frame).buffer as ArrayBuffer,
                }),
            );
        },
    };
    queueMicrotask(() => value.onopen?.());
    return value as unknown as WebSocket;
}

it("waits for an in-flight commit on close and does not execute the old effects", async () => {
    const path = process.env.SKYNET_WORKSPACE_WASM;
    if (!path) throw Error("SKYNET_WORKSPACE_WASM is required");
    const engine = new WorkspaceEngine(
        await WebAssembly.compile(await readFile(path)),
    );
    const entered = deferred<void>(),
        commit = deferred<void>();
    const records = new Map<string, unknown>();
    const source = await readFile(
        new URL("./host-behavior/runtime.js", import.meta.url),
        "utf8",
    );
    const runtime = runInNewContext(
        source + "\nglobalThis.SkynetApp",
    ) as Parameters<typeof invokeRuntime>[0];
    const entry: AppEntry = {
        id: "agent",
        name: "Agent",
        version: "1",
        build: "fixture",
        size: 0,
        networkOrigins: [],
        permissions: [],
        defaults: {},
        actions: {},
        html: "<head></head>",
        runtime: "",
    };
    let pause = true;
    let fail = false;
    const order: string[] = [];
    const store: DocumentStore = {
        async read<T>(key: string) {
            return records.get(key) as T | undefined;
        },
        async write(key, next) {
            const state = next as { state?: { count?: number } };
            if (fail && state.state?.count === vector.committed.count)
                throw Error("simulated commit failure");
            if (pause && state.state?.count === vector.committed.count) {
                pause = false;
                entered.resolve();
                await commit.promise;
            }
            records.set(key, structuredClone(next));
            if (state.state?.count === vector.committed.count + 1)
                order.push("stored");
        },
        close() {},
    };
    const seen: string[] = [];
    const stopped = vi.fn();
    const url = "ws://127.0.0.1:18788/agent";
    const host = new HostCore(
        url,
        new Map([[entry.id, entry]]),
        store,
        engine,
        () => ({
            async request(input) {
                if (typeof input.name === "string") seen.push(input.name);
                if (input.name === "$interrupted")
                    expect(input.payload).toEqual({
                        tasks: vector.pendingAfterCommit,
                    });
                return JSON.parse(
                    invokeRuntime(
                        runtime,
                        input as Parameters<typeof invokeRuntime>[1],
                    ),
                );
            },
            stop: stopped,
        }),
        socket,
        (name, value) => {
            const snapshot = value as { state?: { count?: number } };
            if (
                name === "app" &&
                snapshot.state?.count === vector.committed.count + 1
            )
                order.push("snapshot");
        },
        { version: "test", build: "fixture" },
        {
            login: async (username) => ({
                ok: true,
                username,
                userId: "fixture",
                ticket: "fixture-ticket",
            }),
            register: async (username) => ({
                ok: true,
                username,
                userId: "fixture",
                ticket: "fixture-ticket",
            }),
            resume: async () => ({ ok: false, state: "none" }),
            logout: async () => {},
        },
    );
    await host.command("login", {
        url,
        username: "fixture",
        password: "fixture-password",
    });
    await host.command("open", { appId: "agent" });
    await vi.waitFor(() =>
        expect(host.snapshot().apps[0].status).toBe("running"),
    );
    const input = { name: vector.command, payload: vector.input };
    fail = true;
    await expect(host.appRequest("agent", "command", input)).rejects.toThrow(
        "simulated commit failure",
    );
    expect(host.presentation("agent").snapshot.state).toEqual(vector.initial);
    fail = false;
    const operation = host.appRequest("agent", "command", input);
    await entered.promise;
    const closing = host.command("close", { appId: "agent" });
    await vi.waitFor(() => expect(stopped).toHaveBeenCalledOnce());
    expect(host.snapshot().workspace.panes).toEqual(["agent"]);
    commit.resolve();
    await operation;
    await closing;
    await host.command("open", { appId: "agent" });
    await vi.waitFor(() =>
        expect(host.snapshot().apps[0].status).toBe("running"),
    );
    expect(host.presentation("agent").snapshot.state).toEqual(vector.restored);
    expect(seen.filter((event) => event === "$interrupted")).toHaveLength(1);
    expect(seen).not.toContain("$effect");

    const timers = vi.spyOn(globalThis, "setTimeout");
    const milliseconds = 12_345;
    const effectStarted = () =>
        timers.mock.calls.some(([, delay]) => delay === milliseconds);
    try {
        await host.appRequest(
            "agent",
            "command",
            { ...input, payload: { id: "next", milliseconds } },
            () => order.push(effectStarted() ? "late reply" : "reply"),
        );
        expect(order).toEqual(["stored", "reply", "snapshot"]);
        expect(effectStarted()).toBe(true);
        await host.command("close", { appId: "agent" });
        expect(seen).not.toContain("$effect");
    } finally {
        timers.mockRestore();
    }
    host.gateway.close();
});
