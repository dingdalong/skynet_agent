import { mkdir } from "node:fs/promises";
import { chromium } from "playwright-core";

export function parseTimeoutScale(raw = process.env.SKYNET_TEST_TIMEOUT_SCALE) {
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

export const TEST_TIMEOUT_SCALE = parseTimeoutScale();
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
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        context.setDefaultTimeout(TEST_TIMEOUTS.sync);
        await context.addInitScript(() => {
            if (window === parent) return;
            window.addEventListener("skynet:message", (event) => {
                if (event.detail?.kind === "snapshot") {
                    window.__webTestSnapshot = event.detail.value;
                    window.dispatchEvent(
                        new CustomEvent("skynet:test-snapshot", {
                            detail: event.detail.value,
                        }),
                    );
                }
            });
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUTS.ui);
        await run({ url, artifacts, browser, context, page });
    } finally {
        await browser.close();
    }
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
    await editor(page).waitFor();
    return frame(page);
}

export async function logout(page, username) {
    const back = page.getByRole("button", { name: "返回桌面", exact: true });
    const account = page
        .getByText(username, { exact: true })
        .filter({ visible: true })
        .first();
    if (!(await account.isVisible()) && (await back.isVisible())) {
        await back.click({ timeout: 2_000 }).catch(async (error) => {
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
