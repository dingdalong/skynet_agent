import { mkdir } from "node:fs/promises";
import { chromium } from "playwright-core";

export function parseTimeoutScale(raw) {
    if (raw === undefined) return 1;
    const trimmed = String(raw).trim();
    if (trimmed === "") return 1;
    const parsed = Number(trimmed);
    if (!Number.isFinite(parsed) || parsed < 1 || parsed > 5) {
        throw Error(
            `无效的 SKYNET_TEST_TIMEOUT_SCALE=${JSON.stringify(raw)}（需为 1 到 5 之间的数字）`,
        );
    }
    return parsed;
}

export const TEST_TIMEOUT_SCALE = parseTimeoutScale(
    process.env.SKYNET_TEST_TIMEOUT_SCALE,
);
export const TEST_TIMEOUTS = Object.freeze({
    ui: Math.round(15_000 * TEST_TIMEOUT_SCALE),
    sync: Math.round(30_000 * TEST_TIMEOUT_SCALE),
    rollout: Math.round(90_000 * TEST_TIMEOUT_SCALE),
    liveModel: Math.round(180_000 * TEST_TIMEOUT_SCALE),
});

let loggedTimeoutScale = false;
export function logTimeoutScaleOnce() {
    if (loggedTimeoutScale) return;
    loggedTimeoutScale = true;
    console.log(`[test-timeout] scale=${TEST_TIMEOUT_SCALE}`);
}

export const RECOVERABLE_SURFACE_TIMEOUT_TITLE = "应用界面未能就绪，请重载";

export async function createBrowserContext(browser) {
    const context = await browser.newContext({
        viewport: { width: 1360, height: 950 },
    });
    context.setDefaultTimeout(TEST_TIMEOUTS.sync);
    await context.addInitScript(() => {
        if (window === parent) return;
        const docId = `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
        window.__webTestDocId = docId;
        window.__webTestSnapshotSeq = 0;
        const waiters = [];
        window.__webTestCancelWaiters = () => {
            for (const waiter of waiters.splice(0)) {
                waiter.resolve(null);
            }
        };
        window.__webTestNextSnapshot = (
            expectedDocId,
            expectedPresentationId,
            afterSeq,
            timeoutMs,
        ) =>
            new Promise((resolve) => {
                const currentDocId = window.__webTestDocId ?? null;
                const currentPresentationId =
                    window.__skynetPresentationId ?? null;
                if (
                    currentDocId !== expectedDocId ||
                    currentPresentationId !== expectedPresentationId ||
                    window.__webTestSnapshotSeq > afterSeq
                ) {
                    resolve(window.__webTestSnapshotSeq);
                    return;
                }
                const entry = {
                    resolve: (seq) => {
                        clearTimeout(timer);
                        resolve(seq);
                    },
                };
                const timer = setTimeout(() => {
                    const index = waiters.indexOf(entry);
                    if (index >= 0) waiters.splice(index, 1);
                    resolve(null);
                }, timeoutMs);
                waiters.push(entry);
            });
        window.addEventListener("skynet:message", (event) => {
            if (event.detail?.kind === "snapshot") {
                window.__webTestSnapshot = event.detail.value;
                window.__webTestSnapshotSeq += 1;
                for (const waiter of waiters.splice(0)) {
                    waiter.resolve(window.__webTestSnapshotSeq);
                }
            }
        });
    });
    return context;
}

export async function browserTest(run) {
    logTimeoutScaleOnce();
    const url = process.env.SKYNET_WEB_ADDRESS;
    if (!url || new URL(url).hostname !== "127.0.0.1")
        throw Error("请提供被测 Web 回环地址");
    const artifacts = process.env.SKYNET_WEB_ARTIFACTS ?? "/artifacts";
    await mkdir(artifacts, { recursive: true });
    const browser = await chromium.launch({
        executablePath: process.env.SKYNET_WEB_CHROMIUM,
    });
    try {
        const context = await createBrowserContext(browser);
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUTS.ui);
        await run({ url, artifacts, browser, context, page });
    } finally {
        await browser.close();
    }
}

export async function readSurfaceErrorTitle(page, appId) {
    return await page
        .evaluate((id) => {
            const slot = document.querySelector(
                `[data-app-slot="${CSS.escape(id)}"]`,
            );
            if (!slot) return null;
            const heading = slot.querySelector(
                'h1, h2, h3, h4, h5, h6, [role="heading"]',
            );
            const title = heading?.textContent?.trim() ?? "";
            return title || null;
        }, appId)
        .catch(() => null);
}

function isFrameDetachedError(error) {
    const text = error instanceof Error ? error.message : String(error);
    return /execution context was destroyed|cannot find context|frame was detached|not attached to the dom|most likely because of a navigation/i.test(
        text,
    );
}

function isElementHandleRetryableError(error) {
    if (error && typeof error === "object" && error.name === "TimeoutError") {
        return true;
    }
    const text = error instanceof Error ? error.message : String(error);
    return (
        isFrameDetachedError(error) ||
        /timeout\s+\d+ms\s+exceeded|timed out/i.test(text)
    );
}

function sleepAbortable(ms, signal) {
    if (signal?.aborted) {
        return Promise.reject(signal.reason ?? Error("等待已取消"));
    }
    return new Promise((resolve, reject) => {
        const onAbort = () => {
            clearTimeout(timer);
            reject(signal.reason ?? Error("等待已取消"));
        };
        const timer = setTimeout(() => {
            signal?.removeEventListener("abort", onAbort);
            resolve();
        }, ms);
        signal?.addEventListener("abort", onAbort, { once: true });
    });
}

function raceWithAbort(promise, signal, onAbort) {
    if (!signal) return promise;
    if (signal.aborted) {
        onAbort?.();
        Promise.resolve(promise).catch(() => {});
        return Promise.reject(signal.reason ?? Error("等待已取消"));
    }
    return new Promise((resolve, reject) => {
        const handleAbort = () => {
            onAbort?.();
            reject(signal.reason ?? Error("等待已取消"));
        };
        signal.addEventListener("abort", handleAbort, { once: true });
        Promise.resolve(promise).then(
            (value) => {
                signal.removeEventListener("abort", handleAbort);
                resolve(value);
            },
            (error) => {
                signal.removeEventListener("abort", handleAbort);
                reject(error);
            },
        );
    });
}

/**
 * 并发等待目标条件并监测指定应用槽位的宿主错误：
 * - 仅检查 [data-app-slot="${appId}"]，避免分屏另一侧异常误伤当前槽位；
 * - 遇到可恢复首屏超时「应用界面未能就绪，请重载」时仅记录诊断并继续等待恢复；
 * - 遇到其余不可恢复宿主错误时立即 Fail-Fast，并通过 AbortSignal 取消内部等待器。
 */
export async function waitOrSurfaceError(
    page,
    appId,
    target,
    label,
    { timeout, pollMs = 150 } = {},
) {
    let settled = false;
    let sawRecoverableTimeout = false;
    let timer;
    let deadlineTimer;
    const controller = new AbortController();

    const cleanup = (reason) => {
        settled = true;
        if (timer) clearTimeout(timer);
        if (deadlineTimer) clearTimeout(deadlineTimer);
        if (!controller.signal.aborted) controller.abort(reason);
    };

    return await new Promise((resolve, reject) => {
        const finish = (fn, value) => {
            if (settled) return;
            cleanup(value);
            fn(value);
        };

        Promise.resolve()
            .then(() =>
                typeof target === "function"
                    ? target(controller.signal)
                    : target,
            )
            .then(
                (value) => finish(resolve, value),
                (error) => {
                    const suffix = sawRecoverableTimeout
                        ? `（期间在槽位 ${appId} 观测到可恢复首屏超时「${RECOVERABLE_SURFACE_TIMEOUT_TITLE}」，但未在时限内恢复）`
                        : "";
                    if (suffix && error instanceof Error) {
                        error.message = `${error.message}${suffix}`;
                    }
                    finish(reject, error);
                },
            );

        if (timeout !== undefined) {
            deadlineTimer = setTimeout(() => {
                const suffix = sawRecoverableTimeout
                    ? `（期间在槽位 ${appId} 观测到可恢复首屏超时「${RECOVERABLE_SURFACE_TIMEOUT_TITLE}」，未能在 ${timeout}ms 内恢复）`
                    : "";
                finish(
                    reject,
                    Error(
                        `等待 ${label}（槽位 ${appId}）超时（${timeout}ms）${suffix}`,
                    ),
                );
            }, timeout);
        }

        const poll = async () => {
            if (settled) return;
            const title = await readSurfaceErrorTitle(page, appId);
            if (settled) return;
            if (title) {
                if (title === RECOVERABLE_SURFACE_TIMEOUT_TITLE) {
                    sawRecoverableTimeout = true;
                } else {
                    finish(
                        reject,
                        Error(
                            `应用槽位 ${appId} 出现不可恢复宿主错误「${title}」（等待目标：${label}）`,
                        ),
                    );
                    return;
                }
            }
            // 短间隔轮询指定应用槽位错误标题，实现不可恢复错误的快速失败。
            timer = setTimeout(poll, pollMs);
        };
        void poll();
    });
}

async function waitAppSnapshotCore(
    page,
    title,
    predicate,
    label,
    { timeout = TEST_TIMEOUTS.ui, signal } = {},
) {
    const deadline = Date.now() + timeout;
    let lastDiag = "尚未收到快照";
    const selector = `iframe[title=${JSON.stringify(title)}]`;
    const timeoutError = () =>
        Error(
            `等待应用「${title}」快照条件「${label}」超时（${timeout}ms；${lastDiag}）`,
        );
    const timeoutController = new AbortController();
    const deadlineTimer = setTimeout(() => {
        timeoutController.abort(timeoutError());
    }, timeout);
    const effectiveSignal = signal
        ? AbortSignal.any([signal, timeoutController.signal])
        : timeoutController.signal;

    try {
        while (true) {
            if (effectiveSignal.aborted) {
                throw effectiveSignal.reason ?? timeoutError();
            }
            const remaining = deadline - Date.now();
            if (remaining <= 0) {
                throw timeoutError();
            }
            const handle = await raceWithAbort(
                page
                    .locator(selector)
                    .elementHandle({ timeout: Math.min(remaining, 1_000) })
                    .catch((error) => {
                        if (
                            effectiveSignal.aborted ||
                            page.isClosed?.() ||
                            !isElementHandleRetryableError(error)
                        ) {
                            throw error;
                        }
                        return null;
                    }),
                effectiveSignal,
            );
            let contentFrame = null;
            if (handle) {
                try {
                    contentFrame = await raceWithAbort(
                        handle.contentFrame(),
                        effectiveSignal,
                    );
                } catch (error) {
                    if (
                        effectiveSignal.aborted ||
                        page.isClosed?.() ||
                        !isFrameDetachedError(error)
                    ) {
                        throw error;
                    }
                    lastDiag = `上下文切换重试：${error instanceof Error ? error.message : String(error)}`;
                    const rest = deadline - Date.now();
                    if (rest <= 0) continue;
                    await sleepAbortable(Math.min(100, rest), effectiveSignal);
                    continue;
                }
            }
            if (!contentFrame) {
                lastDiag = `未找到可用的 ${selector}`;
                const rest = deadline - Date.now();
                if (rest <= 0) continue;
                // 等待 iframe 挂载或重载恢复，受外层 deadline 与 signal 约束。
                await sleepAbortable(
                    Math.min(100, Math.max(10, rest)),
                    effectiveSignal,
                );
                continue;
            }
            let state;
            try {
                state = await raceWithAbort(
                    contentFrame.evaluate(() => ({
                        docId: window.__webTestDocId ?? null,
                        presentationId: window.__skynetPresentationId ?? null,
                        seq: window.__webTestSnapshotSeq ?? 0,
                        snapshot: window.__webTestSnapshot,
                    })),
                    effectiveSignal,
                );
            } catch (error) {
                if (
                    effectiveSignal.aborted ||
                    page.isClosed?.() ||
                    !isFrameDetachedError(error)
                ) {
                    throw error;
                }
                lastDiag = `上下文切换重试：${error instanceof Error ? error.message : String(error)}`;
                const rest = deadline - Date.now();
                if (rest <= 0) continue;
                await sleepAbortable(Math.min(100, rest), effectiveSignal);
                continue;
            }
            if (effectiveSignal.aborted) {
                throw effectiveSignal.reason ?? timeoutError();
            }
            if (state.snapshot !== undefined) {
                lastDiag = `doc=${state.docId ?? "?"} presentation=${state.presentationId ?? "?"} seq=${state.seq} revision=${state.snapshot?.revision ?? "?"} error=${state.snapshot?.error ?? "none"}`;
                const matched = await raceWithAbort(
                    Promise.resolve().then(() => predicate(state.snapshot)),
                    effectiveSignal,
                );
                if (matched) return matched;
            } else {
                lastDiag = `doc=${state.docId ?? "?"} presentation=${state.presentationId ?? "?"} seq=${state.seq} 尚未收到首个 snapshot`;
            }
            if (effectiveSignal.aborted) {
                throw effectiveSignal.reason ?? timeoutError();
            }
            const waitMs = deadline - Date.now();
            if (waitMs <= 0) continue;
            try {
                await raceWithAbort(
                    contentFrame.evaluate(
                        ([
                            expectedDocId,
                            expectedPresentationId,
                            afterSeq,
                            maxWait,
                        ]) => {
                            if (
                                typeof window.__webTestNextSnapshot ===
                                "function"
                            ) {
                                return window.__webTestNextSnapshot(
                                    expectedDocId,
                                    expectedPresentationId,
                                    afterSeq,
                                    maxWait,
                                );
                            }
                            // 极端早导航窗口下 initScript 尚未就绪时短暂让出重试。
                            return new Promise((resolve) =>
                                setTimeout(resolve, Math.min(100, maxWait)),
                            );
                        },
                        [state.docId, state.presentationId, state.seq, waitMs],
                    ),
                    effectiveSignal,
                    () => {
                        void contentFrame
                            .evaluate(() => window.__webTestCancelWaiters?.())
                            .catch(() => {});
                    },
                );
            } catch (error) {
                if (
                    effectiveSignal.aborted ||
                    page.isClosed?.() ||
                    !isFrameDetachedError(error)
                ) {
                    throw error;
                }
                lastDiag = `上下文切换重试：${error instanceof Error ? error.message : String(error)}`;
                const rest = deadline - Date.now();
                if (rest <= 0) continue;
                // iframe 导航切换期间短间隔重试，受外层 deadline 与 signal 约束。
                await sleepAbortable(Math.min(100, rest), effectiveSignal);
            }
        }
    } finally {
        clearTimeout(deadlineTimer);
    }
}

export async function waitAppSnapshot(
    page,
    title,
    predicate,
    label,
    { timeout = TEST_TIMEOUTS.ui, signal, appId } = {},
) {
    if (appId) {
        return await waitOrSurfaceError(
            page,
            appId,
            (surfaceSignal) =>
                waitAppSnapshotCore(page, title, predicate, label, {
                    timeout,
                    signal: signal
                        ? AbortSignal.any([signal, surfaceSignal])
                        : surfaceSignal,
                }),
            label,
            { timeout },
        );
    }
    return await waitAppSnapshotCore(page, title, predicate, label, {
        timeout,
        signal,
    });
}

export function frame(page) {
    return page.frameLocator("iframe[title=Agent]");
}
export function launcher(page) {
    return page.getByRole("button", { name: "Agent", exact: true }).first();
}
export function editor(page) {
    return frame(page).locator('#agent-message [contenteditable="true"]');
}

export async function login(page, url, username, password) {
    await page.goto(url);
    await page
        .getByRole("textbox", { name: "用户名", exact: true })
        .fill(username);
    await page.locator('input[type="password"]').fill(password);
    await page.getByRole("button", { name: "登录", exact: true }).click();
    try {
        await launcher(page).waitFor();
    } catch (error) {
        const failure = await page
            .getByText("账号操作未完成", { exact: true })
            .count();
        if (failure)
            throw Error(
                "浏览器账号操作未完成，请核对 Web 控制台和 Gateway 错误",
                { cause: error },
            );
        throw error;
    }
}

export async function openAgent(page) {
    await launcher(page).click();
    await waitOrSurfaceError(
        page,
        "agent",
        editor(page).waitFor(),
        "Agent 输入框就绪",
    );
    return frame(page);
}

export async function logout(page, username) {
    const back = page
        .getByRole("button", { name: "返回桌面", exact: true })
        .first();
    const account = page
        .getByText(username, { exact: true })
        .filter({ visible: true })
        .first();
    if (!(await account.isVisible()) && (await back.isVisible())) {
        // 返回按钮在页面已切回桌面时可能立刻消失，短探针超时后复核账号入口是否可见。
        await back
            .click({ timeout: Math.round(2_000 * TEST_TIMEOUT_SCALE) })
            .catch(async (error) => {
                if (!(await account.isVisible())) throw error;
            });
    }
    await account.click();
    await page.getByRole("menuitem", { name: "退出登录", exact: true }).click();
    await page
        .getByRole("alertdialog")
        .or(page.getByRole("dialog"))
        .getByRole("button", { name: "退出登录", exact: true })
        .click();
    await page.getByRole("button", { name: "登录", exact: true }).waitFor();
}

export async function agentDocument(page) {
    const node = await page.locator("iframe[title=Agent]").elementHandle();
    const document = await node?.contentFrame();
    if (!document) throw Error("Agent iframe 不可用");
    return document;
}

export async function sendAgent(page, text) {
    const box = editor(page);
    await box.fill(text);
    await box.press("Enter");
}
