import { describe, expect, it } from "vitest";
import {
    RECOVERABLE_SURFACE_TIMEOUT_TITLE,
    createBrowserContext,
    parseTimeoutScale,
    waitAppSnapshot,
    waitOrSurfaceError,
} from "./web-test-support.mjs";

type InitScript = () => void;

async function captureInitScript(): Promise<InitScript> {
    let captured: InitScript | undefined;
    await createBrowserContext({
        newContext: async () => ({
            setDefaultTimeout: () => {},
            addInitScript: async (script: InitScript) => {
                captured = script;
            },
        }),
    });
    if (!captured) throw Error("createBrowserContext 未注册 initScript");
    return captured;
}

type FakeIframeEnv = {
    window: Record<string, unknown>;
    dispatchSnapshot: (snapshot: unknown) => void;
    cancelCount: number;
};

function createFakeIframeEnv(
    initScript: InitScript,
    presentationId: string | null,
    initialSnapshot?: unknown,
): FakeIframeEnv {
    const listeners = new Map<string, Array<(event: unknown) => void>>();
    const fakeWindow: Record<string, unknown> = {
        __skynetPresentationId: presentationId ?? undefined,
        addEventListener: (type: string, fn: (event: unknown) => void) => {
            const list = listeners.get(type) ?? [];
            list.push(fn);
            listeners.set(type, list);
        },
    };
    const fakeParent = {};

    const prevWindow = (globalThis as Record<string, unknown>).window;
    const prevParent = (globalThis as Record<string, unknown>).parent;
    (globalThis as Record<string, unknown>).window = fakeWindow;
    (globalThis as Record<string, unknown>).parent = fakeParent;
    try {
        initScript();
    } finally {
        if (prevWindow === undefined)
            delete (globalThis as Record<string, unknown>).window;
        else (globalThis as Record<string, unknown>).window = prevWindow;
        if (prevParent === undefined)
            delete (globalThis as Record<string, unknown>).parent;
        else (globalThis as Record<string, unknown>).parent = prevParent;
    }

    const withWindow = <T>(fn: () => T): T => {
        const prev = (globalThis as Record<string, unknown>).window;
        (globalThis as Record<string, unknown>).window = fakeWindow;
        try {
            return fn();
        } finally {
            if (prev === undefined)
                delete (globalThis as Record<string, unknown>).window;
            else (globalThis as Record<string, unknown>).window = prev;
        }
    };

    const env: FakeIframeEnv = {
        window: fakeWindow,
        cancelCount: 0,
        dispatchSnapshot: (snapshot: unknown) => {
            withWindow(() => {
                for (const fn of listeners.get("skynet:message") ?? []) {
                    fn({ detail: { kind: "snapshot", value: snapshot } });
                }
            });
        },
    };
    const rawCancel = fakeWindow.__webTestCancelWaiters as () => void;
    fakeWindow.__webTestCancelWaiters = () => {
        env.cancelCount += 1;
        withWindow(rawCancel);
    };
    if (initialSnapshot !== undefined) env.dispatchSnapshot(initialSnapshot);
    return env;
}

function makeFakePage(options: {
    getEnv: () => FakeIframeEnv;
    onEvaluate?: (kind: "read" | "wait" | "cancel") => void;
    surfaceError?: () => string | null;
    isClosed?: () => boolean;
    readError?: () => Error | null;
}) {
    const runInEnv = (
        env: FakeIframeEnv,
        fn: (...args: unknown[]) => unknown,
        arg?: unknown,
    ) => {
        const prevWindow = (globalThis as Record<string, unknown>).window;
        (globalThis as Record<string, unknown>).window = env.window;
        try {
            return arg === undefined ? fn() : fn(arg);
        } finally {
            if (prevWindow === undefined)
                delete (globalThis as Record<string, unknown>).window;
            else (globalThis as Record<string, unknown>).window = prevWindow;
        }
    };

    const contentFrame = {
        evaluate: async (
            fn: (...args: unknown[]) => unknown,
            arg?: unknown,
        ) => {
            const source = fn.toString();
            if (source.includes("__webTestCancelWaiters")) {
                options.onEvaluate?.("cancel");
                return runInEnv(options.getEnv(), fn, arg);
            }
            if (source.includes("__webTestNextSnapshot")) {
                options.onEvaluate?.("wait");
                return await runInEnv(options.getEnv(), fn, arg);
            }
            options.onEvaluate?.("read");
            const injected = options.readError?.();
            if (injected) throw injected;
            return runInEnv(options.getEnv(), fn, arg);
        },
    };

    return {
        isClosed: () => options.isClosed?.() ?? false,
        evaluate: async () => options.surfaceError?.() ?? null,
        locator: () => ({
            elementHandle: async () => ({
                contentFrame: async () => contentFrame,
            }),
        }),
    };
}

describe("web-test-support", () => {
    it("parses valid timeout scales independently of env and rejects invalid values", () => {
        const previous = process.env.SKYNET_TEST_TIMEOUT_SCALE;
        process.env.SKYNET_TEST_TIMEOUT_SCALE = "2";
        try {
            expect(parseTimeoutScale(undefined)).toBe(1);
            expect(parseTimeoutScale("")).toBe(1);
            expect(parseTimeoutScale("2")).toBe(2);
            expect(parseTimeoutScale("5")).toBe(5);
            for (const bad of ["0", "0.5", "5.1", "NaN", "undefined", "abc"]) {
                expect(() => parseTimeoutScale(bad)).toThrow();
            }
        } finally {
            if (previous === undefined)
                delete process.env.SKYNET_TEST_TIMEOUT_SCALE;
            else process.env.SKYNET_TEST_TIMEOUT_SCALE = previous;
        }
    });

    it("detects iframe document reload between read and subscribe even when seq resets to 1", async () => {
        const initScript = await captureInitScript();
        const docA = createFakeIframeEnv(initScript, "p-1", {
            revision: 1,
            state: { ready: false },
        });
        const docB = createFakeIframeEnv(initScript, "p-2", {
            revision: 1,
            state: { ready: true },
        });
        let current = docA;
        let predicateCalls = 0;

        const page = makeFakePage({
            getEnv: () => current,
            onEvaluate: (kind) => {
                // 模拟在读取快照后、订阅下一次快照前发生整帧重载，新文档序号同样从 1 起步。
                if (kind === "wait" && current === docA) {
                    current = docB;
                }
            },
        });

        const matched = await waitAppSnapshot(
            page,
            "Agent",
            (snapshot) => {
                predicateCalls += 1;
                return (snapshot as { state?: { ready?: boolean } })?.state
                    ?.ready
                    ? "ok"
                    : false;
            },
            "重载后命中新文档快照",
            { timeout: 1_000 },
        );

        expect(matched).toBe("ok");
        expect(predicateCalls).toBe(2);
    });

    it("propagates predicate errors immediately without retrying as navigation errors", async () => {
        const initScript = await captureInitScript();
        const doc = createFakeIframeEnv(initScript, "p-1", {
            revision: 1,
            state: {},
        });
        let predicateCalls = 0;
        const page = makeFakePage({ getEnv: () => doc });

        const started = Date.now();
        await expect(
            waitAppSnapshot(
                page,
                "Agent",
                () => {
                    predicateCalls += 1;
                    throw new TypeError("predicate assertion bug");
                },
                "断言抛错不吞错",
                { timeout: 5_000 },
            ),
        ).rejects.toThrow("predicate assertion bug");

        expect(predicateCalls).toBe(1);
        expect(Date.now() - started).toBeLessThan(500);
    });

    it("retries genuine frame-detached errors and rethrows non-navigation errors immediately", async () => {
        const initScript = await captureInitScript();
        const doc = createFakeIframeEnv(initScript, "p-1", {
            revision: 1,
            state: { done: true },
        });
        let attempts = 0;
        const page = makeFakePage({
            getEnv: () => doc,
            readError: () => {
                attempts += 1;
                if (attempts === 1) {
                    return Error(
                        "Execution context was destroyed, most likely because of a navigation",
                    );
                }
                return null;
            },
        });

        const value = await waitAppSnapshot(
            page,
            "Agent",
            (snapshot) =>
                (snapshot as { state?: { done?: boolean } })?.state?.done
                    ? "recovered"
                    : false,
            "导航销毁重试后恢复",
            { timeout: 2_000 },
        );
        expect(value).toBe("recovered");
        expect(attempts).toBe(2);

        let fatalAttempts = 0;
        const brokenPage = makeFakePage({
            getEnv: () => doc,
            readError: () => {
                fatalAttempts += 1;
                return Error("Protocol error: unexpected failure");
            },
        });
        await expect(
            waitAppSnapshot(
                brokenPage,
                "Agent",
                () => false,
                "非导航异常不吞错",
                { timeout: 2_000 },
            ),
        ).rejects.toThrow("Protocol error: unexpected failure");
        expect(fatalAttempts).toBe(1);
    });

    it("cancels waitAppSnapshot background loop immediately when waitOrSurfaceError fast-fails", async () => {
        const initScript = await captureInitScript();
        const doc = createFakeIframeEnv(initScript, "p-1", {
            revision: 1,
            state: { done: false },
        });
        let predicateCalls = 0;
        let readCalls = 0;
        let fatalTitle: string | null = null;

        const page = makeFakePage({
            getEnv: () => doc,
            surfaceError: () => fatalTitle,
            onEvaluate: (kind) => {
                if (kind === "read") readCalls += 1;
            },
        });

        const timer = setTimeout(() => {
            fatalTitle = "业务运行超时";
        }, 40);

        const started = Date.now();
        try {
            await expect(
                waitAppSnapshot(
                    page,
                    "Agent",
                    () => {
                        predicateCalls += 1;
                        return false;
                    },
                    "速断取消后台重试",
                    { appId: "agent", timeout: 10_000 },
                ),
            ).rejects.toThrow(
                /应用槽位 agent 出现不可恢复宿主错误「业务运行超时」/,
            );
        } finally {
            clearTimeout(timer);
        }

        expect(Date.now() - started).toBeLessThan(1_000);
        const readsAtFail = readCalls;
        const predicatesAtFail = predicateCalls;
        expect(doc.cancelCount).toBeGreaterThanOrEqual(1);

        // 等待超过一个轮询周期，确认取消后不再继续读取快照或调用 predicate。
        await new Promise((resolve) => setTimeout(resolve, 250));
        expect(readCalls).toBe(readsAtFail);
        expect(predicateCalls).toBe(predicatesAtFail);
    });

    it("does not swallow protocol errors from elementHandle while still retrying TimeoutError", async () => {
        let protocolAttempts = 0;
        const protocolPage = {
            isClosed: () => false,
            evaluate: async () => null,
            locator: () => ({
                elementHandle: async () => {
                    protocolAttempts += 1;
                    throw Error("Protocol error: Target crashed");
                },
            }),
        };
        await expect(
            waitAppSnapshot(
                protocolPage,
                "Agent",
                () => true,
                "elementHandle 协议异常直抛",
                { timeout: 2_000 },
            ),
        ).rejects.toThrow("Protocol error: Target crashed");
        expect(protocolAttempts).toBe(1);

        const initScript = await captureInitScript();
        const doc = createFakeIframeEnv(initScript, "p-1", {
            revision: 1,
            state: { mounted: true },
        });
        let timeoutAttempts = 0;
        const delayedFramePage = makeFakePage({ getEnv: () => doc });
        const origLocator = delayedFramePage.locator;
        delayedFramePage.locator = () => ({
            elementHandle: async () => {
                timeoutAttempts += 1;
                if (timeoutAttempts === 1) {
                    const err = Error("Timeout 1000ms exceeded");
                    err.name = "TimeoutError";
                    throw err;
                }
                return await origLocator().elementHandle();
            },
        });
        const result = await waitAppSnapshot(
            delayedFramePage,
            "Agent",
            (snapshot) =>
                (snapshot as { state?: { mounted?: boolean } })?.state?.mounted
                    ? "mounted"
                    : false,
            "elementHandle 超时重试后挂载成功",
            { timeout: 2_000 },
        );
        expect(result).toBe("mounted");
        expect(timeoutAttempts).toBe(2);
    });

    it("enforces strict total timeout when snapshot read hangs with or without appId", async () => {
        const makeSlowReadPage = () => ({
            isClosed: () => false,
            evaluate: async () => null,
            locator: () => ({
                elementHandle: async () => ({
                    contentFrame: async () => ({
                        evaluate: async () => {
                            await new Promise((resolve) =>
                                setTimeout(resolve, 260),
                            );
                            return {
                                docId: "doc-slow",
                                presentationId: "p-slow",
                                seq: 1,
                                snapshot: { revision: 1, state: { ok: true } },
                            };
                        },
                    }),
                }),
            }),
        });

        const startedWithApp = Date.now();
        await expect(
            waitAppSnapshot(
                makeSlowReadPage(),
                "Agent",
                () => true,
                "带 appId 严格总超时",
                { appId: "agent", timeout: 60 },
            ),
        ).rejects.toThrow(/超时（60ms）/);
        expect(Date.now() - startedWithApp).toBeLessThan(200);

        const startedPlain = Date.now();
        await expect(
            waitAppSnapshot(
                makeSlowReadPage(),
                "Agent",
                () => true,
                "不带 appId 严格总超时",
                { timeout: 60 },
            ),
        ).rejects.toThrow(/超时（60ms/);
        expect(Date.now() - startedPlain).toBeLessThan(200);
    });

    it("does not fast-fail on recoverable first-render timeout title", async () => {
        const page = {
            evaluate: async () => RECOVERABLE_SURFACE_TIMEOUT_TITLE,
        };
        const result = await waitOrSurfaceError(
            page,
            "settings",
            async () => {
                await new Promise((resolve) => setTimeout(resolve, 220));
                return "recovered";
            },
            "可恢复首屏超时不误速断",
            { timeout: 2_000, pollMs: 50 },
        );
        expect(result).toBe("recovered");
    });
});
