import { afterEach, describe, expect, it, vi } from "vitest";

interface PostedMessage {
    requestId: string;
    kind: string;
    input: Record<string, unknown>;
}

describe("app-sdk page bridge timeout rules", () => {
    afterEach(() => {
        vi.useRealTimers();
        vi.unstubAllGlobals();
        vi.resetModules();
    });

    async function loadBridge() {
        const listeners: ((event: { detail: unknown }) => void)[] = [];
        const sent: PostedMessage[] = [];
        vi.stubGlobal("window", {
            __skynetTransport: {
                postMessage(message: PostedMessage) {
                    sent.push(message);
                },
            },
            addEventListener(
                name: string,
                handler: (event: { detail: unknown }) => void,
            ) {
                if (name === "skynet:message") listeners.push(handler);
            },
        });
        const mod = await import("../packages/app-sdk/src/bridge.ts");
        const reply = (
            requestId: string,
            payload: { value?: unknown; error?: string },
        ) => {
            for (const listener of listeners) {
                listener({ detail: { requestId, ...payload } });
            }
        };
        return { request: mod.request, app: mod.app, sent, reply };
    }

    it("keeps app-center.set, app-center.remove, app-center.removeTest, app-center.settingsSet, and app-center.testSettingsSet waiting beyond 15s until host replies", async () => {
        vi.useFakeTimers();
        const { request, sent, reply } = await loadBridge();

        const setPromise = request("app-center.set", {
            app_id: "echo",
            enabled: true,
        });
        const removePromise = request("app-center.remove", { app_id: "echo" });
        const removeTestPromise = request("app-center.removeTest", {
            app_id: "echo",
        });
        const settingsPromise = request("app-center.settingsSet", {
            app_id: "echo",
            settings: [{ key: "MODE", value: "fast" }],
        });
        const testSettingsPromise = request("app-center.testSettingsSet", {
            app_id: "echo",
            settings: [{ key: "TEST_SECRET", value: "sec" }],
        });
        expect(sent).toHaveLength(5);

        await vi.advanceTimersByTimeAsync(60_000);
        reply(sent[0].requestId, { value: { ret: 1 } });
        reply(sent[1].requestId, { value: { ret: 1 } });
        reply(sent[2].requestId, { value: { ret: 1 } });
        reply(sent[3].requestId, { value: { ret: 1 } });
        reply(sent[4].requestId, { value: { ret: 1 } });

        await expect(setPromise).resolves.toEqual({ ret: 1 });
        await expect(removePromise).resolves.toEqual({ ret: 1 });
        await expect(removeTestPromise).resolves.toEqual({ ret: 1 });
        await expect(settingsPromise).resolves.toEqual({ ret: 1 });
        await expect(testSettingsPromise).resolves.toEqual({ ret: 1 });
    });

    it("forwards app.openTest with appId and asAdmin through apps.openTest bridge kind", async () => {
        const { app, sent, reply } = await loadBridge();
        const adminOpen = app.openTest("notes", true);
        const userOpen = app.openTest("notes", false);
        expect(sent).toHaveLength(2);
        expect(sent[0].kind).toBe("apps.openTest");
        expect(sent[0].input).toEqual({ appId: "notes", asAdmin: true });
        expect(sent[1].kind).toBe("apps.openTest");
        expect(sent[1].input).toEqual({ appId: "notes", asAdmin: false });
        reply(sent[0].requestId, { value: {} });
        reply(sent[1].requestId, { value: {} });
        await expect(adminOpen).resolves.toEqual({});
        await expect(userOpen).resolves.toEqual({});
    });

    it("allows 135s for app-center.review, 60s for catalog queries, and 15s for regular requests", async () => {
        vi.useFakeTimers();
        const { request, sent, reply } = await loadBridge();

        const review = request("app-center.review", {
            app_id: "echo",
            request_id: "req-1",
            approved: true,
        });
        const versions = request("settings.onlineVersions");
        const normal = request("command", { name: "ping", payload: null });

        const normalErr = normal.catch((error: Error) => error.message);
        await vi.advanceTimersByTimeAsync(15_000);
        expect(await normalErr).toBe("请求超时：command");

        // At 45s both catalog query and review are still alive.
        await vi.advanceTimersByTimeAsync(30_000);
        reply(sent[1].requestId, { value: { online: [] } });
        await expect(versions).resolves.toEqual({ online: [] });

        // At 120s review is still alive (host timeout is 120s); settles cleanly at 121s.
        await vi.advanceTimersByTimeAsync(76_000);
        reply(sent[0].requestId, { value: { ret: 1 } });
        await expect(review).resolves.toEqual({ ret: 1 });
    });
});
