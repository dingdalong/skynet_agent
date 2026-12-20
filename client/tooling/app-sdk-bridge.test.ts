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

    async function loadBridge(platform: "web" | "macos" | "ios" = "web") {
        const listeners: ((event: { detail: unknown }) => void)[] = [];
        const sent: PostedMessage[] = [];
        vi.stubGlobal("window", {
            __skynetInitialSnapshot: {
                appId: "agent",
                generation: 1,
                revision: 1,
                capabilities: { platform },
                preferences: {
                    appearance: "system",
                    wallpaper: "coast",
                    reduceMotion: false,
                },
                apps: [],
                state: null,
            },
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
        return {
            request: mod.request,
            app: mod.app,
            http: mod.http,
            AppHttpError: mod.AppHttpError,
            sent,
            reply,
        };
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

    it("exempts http.* bridge operations from 15s short timeout and sends Blob directly on Web", async () => {
        vi.useFakeTimers();
        const { http, sent, reply } = await loadBridge("web");
        const blob = new Blob(["hello-web"], { type: "text/plain" });
        const uploadPromise = http.upload<{ ok: boolean }>({
            path: "/files/upload?project_id=p1",
            file: blob,
        });
        expect(sent).toHaveLength(1);
        expect(sent[0].kind).toBe("http.upload");
        expect(sent[0].input.file).toBe(blob);

        await vi.advanceTimersByTimeAsync(45_000);
        reply(sent[0].requestId, {
            value: {
                status: 201,
                contentType: "application/json",
                body: JSON.stringify({ ok: true }),
            },
        });
        await expect(uploadPromise).resolves.toEqual({ ok: true });
    });

    it("uses 4-step backpressured chunked upload on Apple and sends uploadAbort on mid-chunk failure", async () => {
        const { http, sent, reply } = await loadBridge("macos");
        const payload = new Uint8Array(600 * 1024);
        payload.fill(65);
        const file = new Blob([payload], { type: "application/octet-stream" });

        // 1. Complete 3 chunks sequentially with backpressure (next chunk only sent after previous reply).
        const okUpload = http.upload<{ size: number }>({
            path: "/files/upload?key=mac",
            file,
        });
        expect(sent).toHaveLength(1);
        expect(sent[0].kind).toBe("http.uploadBegin");
        expect(sent[0].input.totalBytes).toBe(payload.length);
        reply(sent[0].requestId, {
            value: { uploadId: "u-1", chunkBytes: 256 * 1024 },
        });

        for (let seq = 0; seq < 3; seq++) {
            await vi.waitFor(() => expect(sent).toHaveLength(2 + seq));
            expect(sent[1 + seq].kind).toBe("http.uploadChunk");
            expect(sent[1 + seq].input.uploadId).toBe("u-1");
            expect(sent[1 + seq].input.seq).toBe(seq);
            reply(sent[1 + seq].requestId, { value: {} });
        }
        await vi.waitFor(() => expect(sent).toHaveLength(5));
        expect(sent[4].kind).toBe("http.uploadCommit");
        expect(sent[4].input.uploadId).toBe("u-1");
        reply(sent[4].requestId, {
            value: {
                status: 201,
                contentType: "application/json",
                body: JSON.stringify({ size: payload.length }),
            },
        });
        await expect(okUpload).resolves.toEqual({ size: payload.length });

        // 2. Mid-chunk failure immediately fires http.uploadAbort.
        sent.length = 0;
        const failedUpload = http.upload({ path: "/files/upload", file });
        reply(sent[0].requestId, {
            value: { uploadId: "u-abort", chunkBytes: 256 * 1024 },
        });
        await vi.waitFor(() => expect(sent).toHaveLength(2));
        expect(sent[1].kind).toBe("http.uploadChunk");
        reply(sent[1].requestId, { error: "disk full" });
        await expect(failedUpload).rejects.toThrow("disk full");
        await vi.waitFor(() =>
            expect(sent.some((m) => m.kind === "http.uploadAbort")).toBe(true),
        );
        const abortMsg = sent.find((m) => m.kind === "http.uploadAbort");
        expect(abortMsg?.input.uploadId).toBe("u-abort");
    });

    it("throws AppHttpError with status on non-2xx and supports text responseType and assetUrl", async () => {
        const { http, AppHttpError, sent, reply } = await loadBridge("macos");
        const errReq = http.request({
            method: "POST",
            path: "/files/mkdir",
            body: { name: "dup" },
        });
        expect(sent[0].kind).toBe("http.request");
        reply(sent[0].requestId, {
            value: {
                status: 409,
                contentType: "application/json",
                body: JSON.stringify({ error: "目录已存在" }),
            },
        });
        await expect(errReq).rejects.toMatchObject({
            name: "AppHttpError",
            status: 409,
            message: "目录已存在",
        });
        expect(await errReq.catch((e: unknown) => e)).toBeInstanceOf(
            AppHttpError,
        );

        const textReq = http.request<string>({
            method: "GET",
            path: "/files/content?path=package.json&mode=preview",
            responseType: "text",
        });
        reply(sent[1].requestId, {
            value: {
                status: 200,
                contentType: "text/plain; charset=utf-8",
                body: '{"name":"demo"}',
            },
        });
        await expect(textReq).resolves.toBe('{"name":"demo"}');

        const assetPromise = http.assetUrl({
            path: "/files/content?path=a.png",
        });
        reply(sent[2].requestId, {
            value: { url: "skynet-app://agent/_http/files/content?path=a.png" },
        });
        const handle = await assetPromise;
        expect(handle.url).toBe(
            "skynet-app://agent/_http/files/content?path=a.png",
        );
        handle.revoke();

        // Web host returns { status, error } on non-2xx asset responses -> AppHttpError with exact status.
        const asset404 = http.assetUrl({
            path: "/files/content?path=gone.png&mode=preview",
        });
        reply(sent[3].requestId, {
            value: { status: 404, error: "目标文件不存在" },
        });
        await expect(asset404).rejects.toMatchObject({
            name: "AppHttpError",
            status: 404,
            message: "目标文件不存在",
        });
        expect(await asset404.catch((e: unknown) => e)).toBeInstanceOf(
            AppHttpError,
        );

        const asset429 = http.assetUrl({
            path: "/files/content?path=busy.png&mode=preview",
        });
        reply(sent[4].requestId, {
            value: { status: 429, error: "并发传输已达上限" },
        });
        await expect(asset429).rejects.toMatchObject({
            name: "AppHttpError",
            status: 429,
            message: "并发传输已达上限",
        });
    });
});
