import { chmodSync, existsSync, mkdirSync, unlinkSync } from "node:fs";
import { createServer } from "node:net";
import { chromium } from "playwright-core";
import { parseAllowedPorts, startBrowserProxy, validateNavigationUrl } from "./proxy.mjs";
import { captureSnapshot, resolveFrame } from "./snapshot.mjs";

const SOCKET_PATH = process.env.SKYNET_BROWSER_SOCKET || "/tmp/browser.sock";
const WEB_HOST_SOCKET = process.env.SKYNET_WEB_HOST_SOCKET || "/run/skynet-web-host/web-host.sock";
const WEB_HOST_PORT = process.env.WEB_CLIENT_PORT ? Number(process.env.WEB_CLIENT_PORT) : null;
const MAX_SESSIONS = 8;
const IDLE_SESSION_MS = 5 * 60 * 1000;
const DEFAULT_TIMEOUT_MS = 15_000;
const MAX_TIMEOUT_MS = 60_000;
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

function hasWebHostBridge() {
    return Boolean(WEB_HOST_PORT && Number.isInteger(WEB_HOST_PORT) && existsSync(WEB_HOST_SOCKET));
}

function proxyOptions(allowedPorts) {
    return {
        webHostPort: WEB_HOST_PORT && Number.isInteger(WEB_HOST_PORT) ? WEB_HOST_PORT : null,
        webHostSocket: hasWebHostBridge() ? WEB_HOST_SOCKET : null,
        allowedPorts,
    };
}

class BrowserDaemon {
    constructor(proxy) {
        this.proxy = proxy;
        this.browser = null;
        this.browserPromise = null;
        this.sessions = new Map();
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
                    "--proxy-bypass-list=<-loopback>",
                ],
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

    async closeSession(sessionId) {
        const session = this.sessions.get(sessionId);
        if (!session) return false;
        this.sessions.delete(sessionId);
        try {
            await session.context.close();
        } catch {
            // Context may already be closed.
        }
        return true;
    }

    async evictOldestIfFull() {
        if (this.sessions.size < MAX_SESSIONS) return;
        let oldestKey = null;
        let oldestTime = Infinity;
        for (const [id, session] of this.sessions.entries()) {
            if (session.lastUsed < oldestTime) {
                oldestTime = session.lastUsed;
                oldestKey = id;
            }
        }
        if (oldestKey) await this.closeSession(oldestKey);
    }

    async reapIdle() {
        const now = Date.now();
        for (const [id, session] of [...this.sessions.entries()]) {
            if (!session.busy && now - session.lastUsed > IDLE_SESSION_MS) {
                await this.closeSession(id);
            }
        }
    }

    async getSession(sessionId) {
        let session = this.sessions.get(sessionId);
        if (session && !session.page.isClosed()) {
            session.lastUsed = Date.now();
            return session;
        }
        if (session) await this.closeSession(sessionId);
        await this.evictOldestIfFull();
        const browser = await this.ensureBrowser();
        const context = await browser.newContext({
            viewport: { width: 1280, height: 800 },
            locale: "zh-CN",
            ignoreHTTPSErrors: false,
        });
        const page = await context.newPage();
        page.setDefaultTimeout(DEFAULT_TIMEOUT_MS);
        session = {
            id: sessionId,
            context,
            page,
            refs: new Map(),
            console: [],
            pageErrors: [],
            failedRequests: [],
            lastUsed: Date.now(),
            busy: false,
            queue: Promise.resolve(),
        };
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
        });
        session.refs = captured.refs;
        return captured;
    }

    async executeInSession(session, task) {
        const action = String(task.action || "").trim();
        const timeout = clampTimeout(task.timeout_ms);
        const page = session.page;

        if (action === "navigate") {
            const url = validateNavigationUrl(task.url, proxyOptions(this.proxy.allowedPorts));
            const waitUntil = ["load", "domcontentloaded", "networkidle"].includes(task.wait_until)
                ? task.wait_until
                : "load";
            const response = await page.goto(url, { waitUntil, timeout });
            const proxyError = response?.headers()?.["x-skynet-proxy-error"];
            if (proxyError) {
                const reason = (await response.text().catch(() => "")).trim() || `代理拒绝访问 (${proxyError})`;
                throw new Error(reason);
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
            const { locator } = await this.locateTarget(session, task);
            const button = task.button === "right" || task.button === "middle" ? task.button : "left";
            if (task.double_click) {
                await locator.dblclick({ button, timeout });
            } else {
                await locator.click({ button, timeout });
            }
            await page.waitForTimeout(150);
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
            await locator.fill(task.value, { timeout });
            if (task.submit) {
                await locator.press("Enter", { timeout });
            }
            await page.waitForTimeout(120);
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
            if (task.ref || task.selector) {
                const { locator } = await this.locateTarget(session, task);
                await locator.press(task.key.trim(), { timeout });
            } else {
                await page.keyboard.press(task.key.trim());
            }
            await page.waitForTimeout(120);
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
            const wantPng = task.format === "png" || (typeof task.path === "string" && task.path.endsWith(".png"));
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
                for (const quality of [60, 45, 30]) {
                    buffer = await takeShot("jpeg", quality);
                    mimeType = "image/jpeg";
                    if (buffer.length <= MAX_SCREENSHOT_BYTES) break;
                }
            }
            if (buffer.length > MAX_SCREENSHOT_BYTES) {
                throw new Error("页面截图过大，请缩小区域或关闭 full_page 后重试");
            }
            const viewport = page.viewportSize() || { width: 1280, height: 800 };
            return {
                ok: true,
                action,
                ...(await this.diagnostics(session)),
                mime_type: mimeType,
                width: viewport.width,
                height: viewport.height,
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
            const evaluated = await frame.evaluate((source) => {
                const fn = new Function(`return (${source});`);
                const value = fn();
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

    async handle(task) {
        const sessionId = typeof task.session_id === "string" && task.session_id.trim()
            ? task.session_id.trim().slice(0, 128)
            : "default";
        if (task.action === "close") {
            const closed = await this.closeSession(sessionId);
            return { ok: true, action: "close", closed };
        }
        const session = await this.getSession(sessionId);
        // Serialize actions within the same browser session to avoid race conditions.
        const run = async () => {
            session.busy = true;
            session.lastUsed = Date.now();
            try {
                return await this.executeInSession(session, task);
            } finally {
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
const allowedPorts = parseAllowedPorts(process.env.AGENT_TOOL_TCP_PORTS);
const proxy = await startBrowserProxy({
    allowedPorts,
    webHostPort: WEB_HOST_PORT,
    webHostSocket: WEB_HOST_SOCKET,
});
const daemon = new BrowserDaemon(proxy);

if (existsSync(SOCKET_PATH)) unlinkSync(SOCKET_PATH);

const server = createServer((socket) => {
    const chunks = [];
    let total = 0;
    let expected = null;
    let handled = false;

    socket.on("data", (chunk) => {
        if (handled) return;
        chunks.push(chunk);
        total += chunk.length;
        if (expected === null && total >= 4) {
            const combined = Buffer.concat(chunks, total);
            expected = combined.readUInt32BE(0);
            if (expected <= 0 || expected > REQUEST_LIMIT) {
                handled = true;
                writeFramed(socket, { ok: false, error: "无效的浏览器请求长度" });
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
                writeFramed(socket, { ok: false, error: "浏览器请求 JSON 无效" });
                return;
            }
            daemon
                .handle(task)
                .then((result) => writeFramed(socket, result))
                .catch((error) =>
                    writeFramed(socket, {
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
