import { chmodSync, existsSync, mkdirSync, unlinkSync } from "node:fs";
import { createServer } from "node:net";
import { chromium } from "playwright-core";
import { parseAllowedPorts, startBrowserProxy, validateNavigationUrl } from "./proxy.mjs";
import { captureSnapshot, resolveFrame } from "./snapshot.mjs";

const SOCKET_PATH = process.env.SKYNET_BROWSER_SOCKET || "/tmp/skynet-browser-daemon.sock";
const MAX_SESSIONS = 8;
const IDLE_SESSION_MS = 5 * 60 * 1000;
const DEFAULT_TIMEOUT_MS = 15_000;
const MAX_TIMEOUT_MS = 60_000;
const DEADLINE_BUFFER_MS = 15_000;
const MAX_DEADLINE_MS = 75_000;
const MAX_BATCH_CLICK_REFS = 20;
const PER_BATCH_CLICK_TIMEOUT_MS = 3_000;
const BATCH_SNAPSHOT_RESERVE_MS = 3_000;
const MIN_BATCH_CLICK_TIMEOUT_MS = 250;
const MAX_CONSOLE_ENTRIES = 50;
const MAX_ERROR_ENTRIES = 30;
const MAX_SCREENSHOT_BYTES = 512 * 1024;
const MAX_EVAL_OUTPUT = 16_000;
const REQUEST_LIMIT = 2 * 1024 * 1024;

function ensureRuntimeDirs() {
    for (const dir of ["/tmp/home", "/tmp/config", "/tmp/cache"]) {
        mkdirSync(dir, { recursive: true });
    }
    process.env.HOME = "/tmp/home";
    process.env.XDG_CONFIG_HOME = "/tmp/config";
    process.env.XDG_CACHE_HOME = "/tmp/cache";
}

function pushBounded(list, item, limit) {
    list.push(item);
    if (list.length > limit) list.splice(0, list.length - limit);
}

function clampTimeout(value, fallback = DEFAULT_TIMEOUT_MS) {
    const parsed = Number(value);
    if (!Number.isFinite(parsed) || parsed <= 0) return fallback;
    return Math.max(500, Math.min(MAX_TIMEOUT_MS, Math.trunc(parsed)));
}

function normalizeRef(raw) {
    const text = String(raw ?? "").trim();
    return text.startsWith("@") ? text.slice(1) : text;
}

function readImageDimensions(buffer, mimeType) {
    if (!Buffer.isBuffer(buffer)) return null;
    if (mimeType === "image/png") {
        if (buffer.length >= 24 && buffer.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) {
            return { width: buffer.readUInt32BE(16), height: buffer.readUInt32BE(20) };
        }
        return null;
    }
    if (mimeType === "image/jpeg" && buffer.length >= 4 && buffer[0] === 0xff && buffer[1] === 0xd8) {
        let offset = 2;
        while (offset + 4 <= buffer.length) {
            if (buffer[offset] !== 0xff) break;
            while (offset < buffer.length && buffer[offset] === 0xff) offset += 1;
            if (offset >= buffer.length) break;
            const marker = buffer[offset];
            offset += 1;
            if (marker === 0xd8 || marker === 0xd9 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
                continue;
            }
            if (offset + 2 > buffer.length) break;
            const segmentLength = buffer.readUInt16BE(offset);
            if (segmentLength < 2 || offset + segmentLength > buffer.length) break;
            const isSof =
                (marker >= 0xc0 && marker <= 0xc3) ||
                (marker >= 0xc5 && marker <= 0xc7) ||
                (marker >= 0xc9 && marker <= 0xcb) ||
                (marker >= 0xcd && marker <= 0xcf);
            if (isSof && segmentLength >= 7) {
                return {
                    height: buffer.readUInt16BE(offset + 3),
                    width: buffer.readUInt16BE(offset + 5),
                };
            }
            offset += segmentLength;
        }
    }
    return null;
}

class BrowserDaemon {
    constructor(proxy) {
        this.proxy = proxy;
        this.browser = null;
        this.browserPromise = null;
        this.sessions = new Map();
        this.creating = new Map();
        this.generation = 0;
    }

    async ensureBrowser() {
        if (this.browser?.isConnected()) return this.browser;
        if (this.browserPromise) return this.browserPromise;
        this.browserPromise = chromium
            .launch({
                headless: true,
                executablePath: process.env.SKYNET_BROWSER_CHROMIUM || undefined,
                args: [
                    "--no-sandbox",
                    "--disable-setuid-sandbox",
                    "--disable-dev-shm-usage",
                    "--disable-gpu",
                    "--disable-background-networking",
                    "--disable-default-apps",
                    "--disable-extensions",
                    "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
                    "--proxy-bypass-list=<-loopback>",
                ],
                // Playwright 1.64.1 的 _onAuthRequired 会将代理凭据提交给任意认证质询；
                // 代理账号密码仅用于避免同网命名空间误连，不是安全边界，真正边界由 proxy.mjs 的目标校验保证。
                proxy: {
                    server: this.proxy.serverUrl,
                    username: this.proxy.username,
                    password: this.proxy.password,
                },
            })
            .then((browser) => {
                this.browser = browser;
                browser.on("disconnected", () => {
                    if (this.browser === browser) this.browser = null;
                    this.sessions.clear();
                });
                return browser;
            })
            .finally(() => {
                this.browserPromise = null;
            });
        return this.browserPromise;
    }

    async closeSession(sessionId, expectedSession = null) {
        if (!expectedSession && this.creating.has(sessionId)) {
            await this.creating.get(sessionId).catch(() => {});
        }
        const session = this.sessions.get(sessionId);
        if (!session) return false;
        if (expectedSession && session !== expectedSession) return false;
        this.sessions.delete(sessionId);
        try {
            await session.context.close();
        } catch {
            // Context may already be closed.
        }
        return true;
    }

    async evictOldestIfFull() {
        while (this.sessions.size + this.creating.size > MAX_SESSIONS) {
            let oldestKey = null;
            let oldestTime = Infinity;
            for (const [id, session] of this.sessions.entries()) {
                if (session.busy || this.creating.has(id)) continue;
                if (session.lastUsed < oldestTime) {
                    oldestTime = session.lastUsed;
                    oldestKey = id;
                }
            }
            if (!oldestKey) {
                throw new Error("浏览器并发会话已达上限，请稍后重试");
            }
            await this.closeSession(oldestKey);
        }
    }

    async reapIdle() {
        const now = Date.now();
        for (const [id, session] of [...this.sessions.entries()]) {
            if (!session.busy && !this.creating.has(id) && now - session.lastUsed > IDLE_SESSION_MS) {
                await this.closeSession(id);
            }
        }
    }

    async getSession(sessionId) {
        const existing = this.sessions.get(sessionId);
        if (existing && !existing.page.isClosed()) {
            existing.lastUsed = Date.now();
            return existing;
        }
        const pending = this.creating.get(sessionId);
        if (pending) return pending;

        const creation = Promise.resolve().then(async () => {
            if (existing) await this.closeSession(sessionId, existing);
            await this.evictOldestIfFull();
            const browser = await this.ensureBrowser();
            const context = await browser.newContext({
                viewport: { width: 1280, height: 800 },
                locale: "zh-CN",
                ignoreHTTPSErrors: false,
            });
            const page = await context.newPage();
            page.setDefaultTimeout(DEFAULT_TIMEOUT_MS);
            const session = {
                id: sessionId,
                context,
                page,
                refs: new Map(),
                nextRefId: 1,
                allowedOrigins: new Set(),
                navigating: false,
                blockedNavigation: null,
                console: [],
                pageErrors: [],
                failedRequests: [],
                lastUsed: Date.now(),
                busy: false,
                queue: Promise.resolve(),
            };
            // 非 navigate 动作（click/fill/press 等）只允许同源跳转，跨源必须显式经 browser.navigate 审批。
            await page.route("**/*", async (route) => {
                const req = route.request();
                if (req.isNavigationRequest() && req.frame() === page.mainFrame() && !session.navigating) {
                    const targetUrl = req.url();
                    if (targetUrl !== "about:blank") {
                        let allowed = false;
                        try {
                            const parsed = new URL(targetUrl);
                            allowed =
                                (parsed.protocol === "http:" || parsed.protocol === "https:") &&
                                session.allowedOrigins.has(parsed.origin);
                        } catch {
                            allowed = false;
                        }
                        if (!allowed) {
                            session.blockedNavigation = targetUrl;
                            await route.abort("blockedbyclient");
                            return;
                        }
                    }
                }
                await route.continue();
            });
            context.on("page", (popup) => {
                if (popup !== page) popup.close().catch(() => {});
            });
            page.on("console", (msg) => {
                pushBounded(
                    session.console,
                    {
                        type: msg.type(),
                        text: msg.text().slice(0, 500),
                        ts: Date.now(),
                    },
                    MAX_CONSOLE_ENTRIES,
                );
            });
            page.on("pageerror", (error) => {
                pushBounded(
                    session.pageErrors,
                    {
                        message: String(error?.message || error).slice(0, 500),
                        ts: Date.now(),
                    },
                    MAX_ERROR_ENTRIES,
                );
            });
            page.on("requestfailed", (request) => {
                pushBounded(
                    session.failedRequests,
                    {
                        method: request.method(),
                        url: request.url().slice(0, 300),
                        failure: request.failure()?.errorText || "request_failed",
                        ts: Date.now(),
                    },
                    MAX_ERROR_ENTRIES,
                );
            });
            page.on("response", (response) => {
                if (response.status() >= 400) {
                    pushBounded(
                        session.failedRequests,
                        {
                            method: response.request().method(),
                            url: response.url().slice(0, 300),
                            status: response.status(),
                            ts: Date.now(),
                        },
                        MAX_ERROR_ENTRIES,
                    );
                }
            });
            // Reject unexpected popup downloads or dialogs cleanly instead of hanging.
            page.on("dialog", async (dialog) => {
                try {
                    await dialog.dismiss();
                } catch {
                    // Ignore if page closed.
                }
            });
            this.sessions.set(sessionId, session);
            return session;
        });

        this.creating.set(sessionId, creation);
        try {
            return await creation;
        } finally {
            if (this.creating.get(sessionId) === creation) {
                this.creating.delete(sessionId);
            }
        }
    }

    async locateTarget(session, task) {
        const refKey = task.ref ? normalizeRef(task.ref) : "";
        if (refKey) {
            const target = session.refs.get(refKey);
            if (!target) {
                throw new Error(`找不到元素引用 @${refKey}，请先执行 snapshot 获取最新引用`);
            }
            if (target.frame.isDetached()) {
                throw new Error(`元素 @${refKey} 所在的 frame 已卸载，请重新执行 snapshot`);
            }
            const locator = target.frame.locator(`[data-skynet-ref="${target.localId}"]`).first();
            if ((await locator.count()) === 0) {
                throw new Error(`元素 @${refKey} 已从页面移除，请重新执行 snapshot`);
            }
            return { locator, frame: target.frame };
        }
        if (typeof task.selector === "string" && task.selector.trim()) {
            const frame = await resolveFrame(session.page, task.frame);
            return { locator: frame.locator(task.selector.trim()).first(), frame };
        }
        throw new Error("需要提供元素引用 ref 或选择器 selector");
    }

    async diagnostics(session) {
        const consoleErrors = session.console
            .filter((item) => item.type === "error" || item.type === "warning")
            .slice(-10);
        return {
            url: session.page.url(),
            title: await session.page.title().catch(() => ""),
            console_errors: consoleErrors,
            page_errors: session.pageErrors.slice(-10),
            failed_requests: session.failedRequests.slice(-10),
        };
    }

    async runSnapshot(session, task) {
        this.generation += 1;
        const captured = await captureSnapshot(session.page, {
            generation: this.generation,
            frame: task.frame,
            maxElements: task.max_elements,
            startRefId: session.nextRefId,
        });
        session.refs = captured.refs;
        session.nextRefId = captured.nextRefId;
        return captured;
    }

    async executeInSession(session, task, deadlineAt = null) {
        const action = String(task.action || "").trim();
        const timeout = clampTimeout(task.timeout_ms);
        const page = session.page;

        if (action === "navigate") {
            const url = validateNavigationUrl(task.url, {
                allowedPorts: this.proxy.allowedPorts,
                platformWebTarget: this.proxy.platformWebTarget,
            });
            const waitUntil = ["load", "domcontentloaded", "networkidle"].includes(task.wait_until)
                ? task.wait_until
                : "load";
            session.allowedOrigins.add(new URL(url).origin);
            session.blockedNavigation = null;
            session.navigating = true;
            let response;
            try {
                response = await page.goto(url, { waitUntil, timeout });
            } finally {
                session.navigating = false;
            }
            const proxyError = response?.headers()?.["x-skynet-proxy-error"];
            if (proxyError) {
                const body = await response.body().catch(() => null);
                const reason =
                    (body ? body.subarray(0, 2048).toString("utf8").trim() : "") ||
                    `代理拒绝访问 (${proxyError})`;
                throw new Error(reason);
            }
            try {
                const finalParsed = new URL(page.url());
                if (finalParsed.protocol === "http:" || finalParsed.protocol === "https:") {
                    session.allowedOrigins.add(finalParsed.origin);
                }
            } catch {
                // Ignore non-HTTP URLs such as about:blank.
            }
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                status: response ? response.status() : null,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "reload") {
            const currentUrl = page.url();
            let parsedCurrent = null;
            try {
                parsedCurrent = new URL(currentUrl);
            } catch {
                parsedCurrent = null;
            }
            if (
                !parsedCurrent ||
                (parsedCurrent.protocol !== "http:" && parsedCurrent.protocol !== "https:")
            ) {
                throw new Error("当前页面尚未导航到有效网页，无法执行 reload，请先使用 browser.navigate");
            }
            const waitUntil = ["load", "domcontentloaded", "networkidle"].includes(task.wait_until)
                ? task.wait_until
                : "load";
            session.blockedNavigation = null;
            let response;
            try {
                response = await page.reload({ waitUntil, timeout });
            } catch (error) {
                if (session.blockedNavigation) {
                    const blocked = session.blockedNavigation;
                    session.blockedNavigation = null;
                    throw new Error(`刷新触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`);
                }
                throw error;
            }
            if (session.blockedNavigation) {
                const blocked = session.blockedNavigation;
                session.blockedNavigation = null;
                throw new Error(`刷新触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`);
            }
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                status: response ? response.status() : null,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "snapshot") {
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "click") {
            const button = task.button === "right" || task.button === "middle" ? task.button : "left";
            if (task.refs !== undefined) {
                if (
                    (typeof task.ref === "string" && task.ref.trim()) ||
                    (typeof task.selector === "string" && task.selector.trim())
                ) {
                    throw new Error("click 批量模式 refs 不能与 ref 或 selector 同时使用");
                }
                if (
                    !Array.isArray(task.refs) ||
                    task.refs.length < 1 ||
                    task.refs.length > MAX_BATCH_CLICK_REFS
                ) {
                    throw new Error(`refs 必须包含 1 到 ${MAX_BATCH_CLICK_REFS} 个元素引用`);
                }
                const normalizedRefs = task.refs.map((raw, index) => {
                    if (typeof raw !== "string" || !normalizeRef(raw)) {
                        throw new Error(`refs[${index + 1}] 必须为非空元素引用`);
                    }
                    return normalizeRef(raw);
                });
                const now = Date.now();
                const softDeadlineAt = now + timeout;
                const hardSafeDeadlineAt =
                    typeof deadlineAt === "number" ? deadlineAt - BATCH_SNAPSHOT_RESERVE_MS : softDeadlineAt;
                const batchDeadlineAt = Math.min(softDeadlineAt, hardSafeDeadlineAt);

                for (let index = 0; index < normalizedRefs.length; index += 1) {
                    const stepNo = index + 1;
                    const refKey = normalizedRefs[index];
                    const remainingBudgetMs = batchDeadlineAt - Date.now();
                    if (remainingBudgetMs < MIN_BATCH_CLICK_TIMEOUT_MS) {
                        const snap = await this.runSnapshot(session, task).catch(() => null);
                        return {
                            ok: false,
                            action,
                            error: `批量点击第 ${stepNo} 步失败（共 ${normalizedRefs.length} 步，目标 @${refKey}）：剩余超时预算不足`,
                            failed_step: stepNo,
                            completed_steps: index,
                            total_steps: normalizedRefs.length,
                            ...(await this.diagnostics(session)),
                            ...(snap ? { frames: snap.frames, snapshot: snap.snapshot } : {}),
                        };
                    }
                    const clickTimeout = Math.min(PER_BATCH_CLICK_TIMEOUT_MS, remainingBudgetMs);
                    session.blockedNavigation = null;
                    try {
                        const { locator } = await this.locateTarget(session, { ref: refKey });
                        if (task.double_click) {
                            await locator.dblclick({ button, timeout: clickTimeout });
                        } else {
                            await locator.click({ button, timeout: clickTimeout });
                        }
                        const settleMs = index + 1 < normalizedRefs.length ? 30 : 120;
                        await page.waitForTimeout(settleMs);
                        if (session.blockedNavigation) {
                            const blocked = session.blockedNavigation;
                            session.blockedNavigation = null;
                            throw new Error(
                                `操作触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`,
                            );
                        }
                    } catch (error) {
                        let detail = error?.message || String(error);
                        if (session.blockedNavigation) {
                            const blocked = session.blockedNavigation;
                            session.blockedNavigation = null;
                            detail = `操作触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`;
                        }
                        const snap = await this.runSnapshot(session, task).catch(() => null);
                        return {
                            ok: false,
                            action,
                            error: `批量点击第 ${stepNo} 步失败（共 ${normalizedRefs.length} 步，目标 @${refKey}）：${detail}`,
                            failed_step: stepNo,
                            completed_steps: index,
                            total_steps: normalizedRefs.length,
                            ...(await this.diagnostics(session)),
                            ...(snap ? { frames: snap.frames, snapshot: snap.snapshot } : {}),
                        };
                    }
                }
                const snap = await this.runSnapshot(session, task);
                return {
                    ok: true,
                    action,
                    clicked: normalizedRefs.length,
                    ...(await this.diagnostics(session)),
                    frames: snap.frames,
                    snapshot: snap.snapshot,
                };
            }

            const { locator } = await this.locateTarget(session, task);
            session.blockedNavigation = null;
            if (task.double_click) {
                await locator.dblclick({ button, timeout });
            } else {
                await locator.click({ button, timeout });
            }
            await page.waitForTimeout(150);
            if (session.blockedNavigation) {
                const blocked = session.blockedNavigation;
                session.blockedNavigation = null;
                throw new Error(`操作触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`);
            }
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "fill") {
            if (typeof task.value !== "string") throw new Error("fill 操作缺少字符串参数 value");
            const { locator } = await this.locateTarget(session, task);
            session.blockedNavigation = null;
            await locator.fill(task.value, { timeout });
            if (task.submit) {
                await locator.press("Enter", { timeout });
            }
            await page.waitForTimeout(120);
            if (session.blockedNavigation) {
                const blocked = session.blockedNavigation;
                session.blockedNavigation = null;
                throw new Error(`操作触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`);
            }
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "press") {
            if (typeof task.key !== "string" || !task.key.trim()) {
                throw new Error("press 操作缺少按键参数 key");
            }
            session.blockedNavigation = null;
            if (task.ref || task.selector) {
                const { locator } = await this.locateTarget(session, task);
                await locator.press(task.key.trim(), { timeout });
            } else {
                await page.keyboard.press(task.key.trim());
            }
            await page.waitForTimeout(120);
            if (session.blockedNavigation) {
                const blocked = session.blockedNavigation;
                session.blockedNavigation = null;
                throw new Error(`操作触发了跨源跳转到未授权地址 (${blocked})，请使用 browser.navigate 显式导航`);
            }
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "select") {
            if (typeof task.value !== "string") throw new Error("select 操作缺少参数 value");
            const { locator } = await this.locateTarget(session, task);
            let selected;
            try {
                selected = await locator.selectOption({ value: task.value }, { timeout });
            } catch {
                selected = await locator.selectOption({ label: task.value }, { timeout });
            }
            if (!selected || selected.length === 0) {
                selected = await locator.selectOption({ label: task.value }, { timeout });
            }
            await page.waitForTimeout(100);
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                selected,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "hover") {
            const { locator } = await this.locateTarget(session, task);
            await locator.hover({ timeout });
            await page.waitForTimeout(100);
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
            };
        }

        if (action === "scroll") {
            const deltaX = Number.isFinite(Number(task.delta_x)) ? Number(task.delta_x) : 0;
            const deltaY = Number.isFinite(Number(task.delta_y)) ? Number(task.delta_y) : 500;
            if (task.ref || task.selector) {
                const { locator } = await this.locateTarget(session, task);
                await locator.scrollIntoViewIfNeeded({ timeout });
            } else {
                const frame = await resolveFrame(page, task.frame);
                await frame.evaluate(
                    ({ dx, dy }) => {
                        window.scrollBy(dx, dy);
                    },
                    { dx: deltaX, dy: deltaY },
                );
            }
            await page.waitForTimeout(100);
            const scroll = await page
                .evaluate(() => ({
                    x: Math.round(window.scrollX),
                    y: Math.round(window.scrollY),
                    width: document.documentElement.scrollWidth,
                    height: document.documentElement.scrollHeight,
                }))
                .catch(() => null);
            return {
                ok: true,
                action,
                scroll,
                ...(await this.diagnostics(session)),
            };
        }

        if (action === "wait") {
            if (typeof task.selector === "string" && task.selector.trim()) {
                const frame = await resolveFrame(page, task.frame);
                await frame.locator(task.selector.trim()).first().waitFor({ state: "visible", timeout });
            } else if (typeof task.text === "string" && task.text.trim()) {
                const frame = await resolveFrame(page, task.frame);
                await frame.getByText(task.text, { exact: false }).first().waitFor({ state: "visible", timeout });
            } else if (typeof task.url === "string" && task.url.trim()) {
                await page.waitForURL((current) => current.toString().includes(task.url.trim()), { timeout });
            } else {
                const delayMs = Math.max(50, Math.min(15_000, Number(task.wait_ms) || 1000));
                await page.waitForTimeout(delayMs);
            }
            const snap = await this.runSnapshot(session, task);
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                frames: snap.frames,
                snapshot: snap.snapshot,
            };
        }

        if (action === "screenshot") {
            const explicitPngPath = typeof task.path === "string" && task.path.toLowerCase().endsWith(".png");
            const wantPng = task.format === "png" || explicitPngPath;
            const type = wantPng ? "png" : "jpeg";
            const target = task.ref || task.selector ? (await this.locateTarget(session, task)).locator : page;
            const takeShot = async (shotType, quality) =>
                target.screenshot({
                    type: shotType,
                    ...(shotType === "jpeg" ? { quality } : {}),
                    ...(target === page ? { fullPage: Boolean(task.full_page) } : {}),
                    timeout,
                });
            let buffer = await takeShot(type, 75);
            let mimeType = type === "png" ? "image/png" : "image/jpeg";
            if (buffer.length > MAX_SCREENSHOT_BYTES) {
                if (explicitPngPath) {
                    throw new Error("PNG 截图超过 512 KiB 上限，请改用 .jpg 路径或关闭 full_page 后重试");
                }
                for (const quality of [60, 45, 30]) {
                    buffer = await takeShot("jpeg", quality);
                    mimeType = "image/jpeg";
                    if (buffer.length <= MAX_SCREENSHOT_BYTES) break;
                }
            }
            if (buffer.length > MAX_SCREENSHOT_BYTES) {
                throw new Error("页面截图过大，请缩小区域或关闭 full_page 后重试");
            }
            const dimensions =
                readImageDimensions(buffer, mimeType) || page.viewportSize() || { width: 1280, height: 800 };
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                mime_type: mimeType,
                width: dimensions.width,
                height: dimensions.height,
                bytes: buffer.length,
                image_base64: buffer.toString("base64"),
            };
        }

        if (action === "console") {
            const result = {
                ok: true,
                action,
                url: page.url(),
                title: await page.title().catch(() => ""),
                console: [...session.console],
                page_errors: [...session.pageErrors],
                failed_requests: [...session.failedRequests],
            };
            if (task.clear) {
                session.console.length = 0;
                session.pageErrors.length = 0;
                session.failedRequests.length = 0;
            }
            return result;
        }

        if (action === "evaluate") {
            if (typeof task.script !== "string" || !task.script.trim()) {
                throw new Error("evaluate 操作缺少脚本参数 script");
            }
            if (task.script.length > 16_384) {
                throw new Error("evaluate 脚本过长");
            }
            const frame = await resolveFrame(page, task.frame);
            const evaluated = await frame.evaluate(async (source) => {
                const raw = String(source);
                const exprSource = raw.trim().replace(/;+\s*$/, "");
                let fn;
                if (exprSource.length > 0) {
                    try {
                        fn = new Function(`return (async () => (\n${exprSource}\n))();`);
                    } catch (error) {
                        if (!(error instanceof SyntaxError)) throw error;
                        fn = new Function(`return (async () => {\n${raw}\n})();`);
                    }
                } else {
                    fn = new Function(`return (async () => {\n${raw}\n})();`);
                }
                const value = await fn();
                if (value === undefined) return { kind: "undefined" };
                if (typeof value === "string") return { kind: "string", value };
                return { kind: "json", value: JSON.stringify(value) };
            }, task.script);
            let formatted =
                evaluated.kind === "undefined"
                    ? "undefined"
                    : evaluated.kind === "string"
                      ? evaluated.value
                      : (evaluated.value ?? "null");
            if (formatted.length > MAX_EVAL_OUTPUT) {
                formatted = `${formatted.slice(0, MAX_EVAL_OUTPUT)}\n… 结果已截断`;
            }
            return {
                ok: true,
                action,
                value: formatted,
                ...(await this.diagnostics(session)),
            };
        }

        if (action === "viewport") {
            const width = Math.trunc(Number(task.width));
            const height = Math.trunc(Number(task.height));
            if (
                !Number.isInteger(width) ||
                !Number.isInteger(height) ||
                width < 320 ||
                width > 2560 ||
                height < 320 ||
                height > 2560
            ) {
                throw new Error("viewport 宽高必须为 320 到 2560 的整数");
            }
            await page.setViewportSize({ width, height });
            return {
                ok: true,
                action,
                viewport: { width, height },
                ...(await this.diagnostics(session)),
            };
        }

        throw new Error(`不支持的浏览器操作: ${action}`);
    }

    async handle(task, request = { aborted: false, responded: false, onAbort: null }) {
        if (request.aborted) {
            return { ok: false, error: "浏览器操作已取消" };
        }
        const sessionId = typeof task.session_id === "string" && task.session_id.trim()
            ? task.session_id.trim().slice(0, 128)
            : "default";
        if (task.action === "close") {
            const closed = await this.closeSession(sessionId);
            return { ok: true, action: "close", closed };
        }
        const session = await this.getSession(sessionId);
        if (request.aborted) {
            return { ok: false, error: "浏览器操作已取消" };
        }
        // Serialize actions within the same browser session to avoid race conditions.
        const run = async () => {
            if (request.aborted) {
                return { ok: false, error: "浏览器操作已取消" };
            }
            if (session.page.isClosed() || this.sessions.get(sessionId) !== session) {
                throw new Error("浏览器会话已重置，请重新 navigate");
            }
            const stepTimeout = clampTimeout(task.timeout_ms);
            const deadlineMs = Math.min(MAX_DEADLINE_MS, stepTimeout + DEADLINE_BUFFER_MS);
            const deadlineAt = Date.now() + deadlineMs;
            session.busy = true;
            session.lastUsed = Date.now();
            let timer = null;
            let resetError = null;
            let resetPromise = null;
            try {
                const guardPromise = new Promise((_, reject) => {
                    const triggerReset = (message) => {
                        if (resetError) return;
                        resetError = new Error(message);
                        clearTimeout(timer);
                        request.onAbort = null;
                        // 关闭上下文会终止卡死的页面渲染进程，使挂起的 evaluate 或 snapshot 随之失败。
                        resetPromise = this.closeSession(sessionId, session);
                        void resetPromise.finally(() => {
                            reject(resetError);
                        });
                    };
                    timer = setTimeout(() => {
                        triggerReset("浏览器操作超时，会话已重置，请重新 navigate");
                    }, deadlineMs);
                    request.onAbort = () => {
                        triggerReset("浏览器操作已取消，会话已重置");
                    };
                    if (request.aborted) {
                        triggerReset("浏览器操作已取消，会话已重置");
                    }
                });
                const execPromise = this.executeInSession(session, task, deadlineAt);
                execPromise.catch(() => {});
                const result = await Promise.race([execPromise, guardPromise]);
                if (resetError) {
                    if (resetPromise) await resetPromise;
                    throw resetError;
                }
                return result;
            } catch (error) {
                if (resetError) {
                    if (resetPromise) await resetPromise;
                    throw resetError;
                }
                throw error;
            } finally {
                clearTimeout(timer);
                request.onAbort = null;
                session.busy = false;
                session.lastUsed = Date.now();
            }
        };
        const next = session.queue.then(run, run);
        session.queue = next.then(
            () => undefined,
            () => undefined,
        );
        return next;
    }

    async close() {
        for (const id of [...this.sessions.keys()]) {
            await this.closeSession(id);
        }
        if (this.browser) {
            await this.browser.close().catch(() => {});
            this.browser = null;
        }
    }
}

function writeFramed(socket, object) {
    const body = Buffer.from(JSON.stringify(object), "utf8");
    const header = Buffer.allocUnsafe(4);
    header.writeUInt32BE(body.length, 0);
    if (!socket.destroyed) socket.end(Buffer.concat([header, body]));
}

ensureRuntimeDirs();
const allowedPorts = parseAllowedPorts(process.env.SKYNET_SANDBOX_TCP_PORTS);
const proxy = await startBrowserProxy({ allowedPorts });
const daemon = new BrowserDaemon(proxy);

if (existsSync(SOCKET_PATH)) unlinkSync(SOCKET_PATH);

const server = createServer((socket) => {
    const chunks = [];
    let total = 0;
    let expected = null;
    let handled = false;
    const request = { aborted: false, responded: false, onAbort: null };

    const reply = (payload) => {
        if (request.responded) return;
        request.responded = true;
        request.onAbort = null;
        if (!request.aborted) {
            writeFramed(socket, payload);
        }
    };

    socket.on("close", () => {
        if (request.responded || request.aborted) return;
        request.aborted = true;
        const onAbort = request.onAbort;
        request.onAbort = null;
        if (onAbort) onAbort();
    });

    socket.on("data", (chunk) => {
        if (handled) return;
        chunks.push(chunk);
        total += chunk.length;
        if (expected === null && total >= 4) {
            const combined = Buffer.concat(chunks, total);
            expected = combined.readUInt32BE(0);
            if (expected <= 0 || expected > REQUEST_LIMIT) {
                handled = true;
                reply({ ok: false, error: "无效的浏览器请求长度" });
                return;
            }
            chunks.length = 0;
            chunks.push(combined.subarray(4));
            total -= 4;
        }
        if (expected !== null && total >= expected) {
            handled = true;
            const raw = Buffer.concat(chunks, total).subarray(0, expected).toString("utf8");
            let task;
            try {
                task = JSON.parse(raw);
            } catch {
                reply({ ok: false, error: "浏览器请求 JSON 无效" });
                return;
            }
            daemon
                .handle(task, request)
                .then((result) => reply(result))
                .catch((error) =>
                    reply({
                        ok: false,
                        error: error?.message || String(error),
                    }),
                );
        }
    });

    socket.on("error", () => {});
});

await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(SOCKET_PATH, () => {
        server.off("error", reject);
        chmodSync(SOCKET_PATH, 0o600);
        resolve();
    });
});

const reaper = setInterval(() => {
    daemon.reapIdle().catch(() => {});
}, 30_000);
reaper.unref();

const shutdown = async () => {
    clearInterval(reaper);
    server.close();
    await daemon.close();
    await proxy.close();
    if (existsSync(SOCKET_PATH)) {
        try {
            unlinkSync(SOCKET_PATH);
        } catch {
            // Ignore cleanup failure on exit.
        }
    }
    process.exit(0);
};

process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
