import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { get } from "node:http";
import { fixtureGateway } from "./fixture-gateway.mjs";
import { verifyReleaseLimits } from "./web-runtime-browser-test.mjs";
import { verifyWorkspace } from "./web-workspace-test.mjs";
import {
    agentDocument,
    browserTest,
    editor,
    frame,
    launcher,
    login,
    logout,
    openAgent,
    sendAgent,
} from "./web-test-support.mjs";

const gateway = await fixtureGateway({
    port: Number(process.env.SKYNET_WEB_GATEWAY_PORT),
    persistChats: true,
});
try {
    await browserTest(async ({ url, artifacts, context, page, browser }) => {
        const errors = [];
        // Every page that should stay healthy reports its frames' errors here.
        const watch = (target) => {
            const failed = (error) => errors.push(error.message);
            const logged = (m) => {
                if (m.type() === "error") errors.push(m.text());
            };
            target.on("pageerror", failed);
            target.on("console", logged);
            return () => {
                target.off("pageerror", failed);
                target.off("console", logged);
            };
        };
        watch(page);
        try {
            const refused = await fetch(url + "/agent", {
                headers: { origin: "http://localhost:1" },
            });
            assert.equal(refused.status, 403);
            const refusedAuth = await fetch(url + "/auth/resume", {
                method: "POST",
                headers: {
                    origin: "http://localhost:1",
                    "X-Skynet-Auth": "1",
                },
            });
            assert.equal(refusedAuth.status, 403);
            const badHost = await new Promise((resolve, reject) =>
                get(
                    url + "/",
                    { headers: { Host: "example.invalid" } },
                    (response) => {
                        response.resume();
                        resolve(response.statusCode);
                    },
                ).once("error", reject),
            );
            assert.equal(badHost, 403);
            const webHostHeader =
                "skynet-" +
                new URL(url).port +
                ".localhost:" +
                new URL(url).port;
            const fetchHeaders = (path) =>
                new Promise((resolve, reject) =>
                    get(
                        url + path,
                        { headers: { Host: webHostHeader } },
                        (response) => {
                            response.resume();
                            resolve({
                                status: response.statusCode,
                                headers: response.headers,
                            });
                        },
                    ).once("error", reject),
                );
            const mainRes = await fetchHeaders("/");
            assert.equal(mainRes.status, 200);
            const mainCsp = mainRes.headers["content-security-policy"] ?? "";
            assert.match(mainCsp, /script-src 'self' 'wasm-unsafe-eval';/);
            assert.doesNotMatch(mainCsp, /script-src[^;]*data:/);
            assert.doesNotMatch(mainCsp, /font-src[^;]*data:/);
            assert.equal(mainRes.headers["x-frame-options"], "DENY");
            const catRes = await fetchHeaders("/catalog-frame.html");
            assert.equal(catRes.status, 200);
            const catCsp = catRes.headers["content-security-policy"] ?? "";
            assert.match(catCsp, /script-src 'self' blob:;/);
            assert.match(catCsp, /frame-ancestors 'self'/);
            assert.equal(catRes.headers["x-frame-options"], "SAMEORIGIN");
            const username = "native-agent";
            await login(page, url, username, "native-fixture-password");
            assert.equal(await page.locator("#gateway-url").count(), 0);
            // HttpOnly Cookie 与宿主隔离：页面 JS 读不到 Cookie，也不写入 sessionStorage / localStorage。
            assert.deepEqual(
                await page.evaluate(() => ({
                    cookie: document.cookie,
                    session: sessionStorage.getItem("skynet-host.resume"),
                    local: localStorage.getItem("skynet-host.resume"),
                })),
                { cookie: "", session: null, local: null },
            );
            const origin = new URL(page.url()).origin;
            const authUrl = origin + "/auth/resume";
            assert.equal(
                new URL(origin).hostname,
                "skynet-" + new URL(url).port + ".localhost",
            );
            const initialCookies = await context.cookies(authUrl);
            assert(
                (await context.cookies(origin + "/agent")).some(
                    (item) => item.name === "skynet_session_v1",
                ),
            );
            for (const unrelated of [
                url + "/auth/resume",
                "http://skynet-1.localhost:1/auth/resume",
            ]) {
                assert(
                    !(await context.cookies(unrelated)).some(
                        (item) => item.name === "skynet_session_v1",
                    ),
                );
            }
            const sessionCookie = initialCookies.find(
                (item) => item.name === "skynet_session_v1",
            );
            assert(sessionCookie);
            assert.equal(sessionCookie.httpOnly, true);
            assert.equal(sessionCookie.sameSite, "Strict");
            const app = await openAgent(page);
            await app.getByRole("button", { name: "选择项目" }).click();
            await app.getByRole("menuitem", { name: "原生验收项目" }).click();
            await sendAgent(page, "Web 流式验收");
            await app.getByText("binary✓", { exact: false }).first().waitFor();
            const hostUpgrade = gateway.requests.find(
                (request) => request.name === "Upgrade",
            );
            const firstChat = gateway.requests.find(
                (request) => request.name === "AgentChatReq",
            );
            assert(hostUpgrade && firstChat);
            assert.equal(
                firstChat.connectionId,
                hostUpgrade.connectionId,
                "Agent 应复用宿主唯一 WebSocket 连接",
            );
            const before = await (
                await agentDocument(page)
            ).evaluate(() => window.__skynetPresentationId);
            await (
                await agentDocument(page)
            ).evaluate(() => setTimeout(() => location.reload(), 0));
            await editor(page).waitFor();
            await (
                await agentDocument(page)
            ).waitForFunction(
                (id) =>
                    window.__skynetPresentationId &&
                    window.__skynetPresentationId !== id,
                before,
            );
            assert.deepEqual(
                gateway.requests
                    .filter((request) => request.name === "Upgrade")
                    .map((request) => request.connectionId),
                [hostUpgrade.connectionId],
            );
            await frame(page)
                .getByText("binary✓", { exact: false })
                .first()
                .waitFor();
            await page.screenshot({ path: artifacts + "/agent.png" });

            await page.reload();
            await launcher(page).waitFor();
            await openAgent(page);
            await (
                await agentDocument(page)
            ).waitForFunction(
                () => !!window.__webTestSnapshot?.state?.sessions?.session,
            );
            assert(gateway.requests.some((request) => request.resumed));
            assert.equal(
                gateway.requests.filter(
                    (request) => request.name === "AgentChatReq",
                ).length,
                1,
            );
            assert.equal(
                gateway.requests.filter((request) => request.name === "Upgrade")
                    .length,
                2,
            );

            const other = await context.newPage();
            watch(other);
            await other.goto(url);
            await other
                .getByText("已在其他标签页打开", { exact: true })
                .waitFor();
            await page.close();
            await other
                .getByRole("button", { name: "重试", exact: true })
                .click();
            // 关闭旧标签页后，新标签页通过同源 HttpOnly Cookie 自动免登录，且不透明令牌保持不变。
            await launcher(other).waitFor();
            const resumedCookie = (await context.cookies(authUrl)).find(
                (item) => item.name === "skynet_session_v1",
            );
            assert(
                resumedCookie && resumedCookie.value === sessionCookie.value,
            );

            gateway.expireSessions();
            await other.reload();
            await other
                .getByRole("button", { name: "登录", exact: true })
                .waitFor();
            assert.equal(
                (await context.cookies(authUrl)).find(
                    (item) => item.name === "skynet_session_v1",
                ),
                undefined,
            );
            await login(other, url, username, "native-fixture-password");
            await verifyWorkspace(other);
            await logout(other, username);
            assert.equal(
                (await context.cookies(authUrl)).find(
                    (item) => item.name === "skynet_session_v1",
                ),
                undefined,
            );
            await other.reload();
            await other
                .getByRole("button", { name: "登录", exact: true })
                .waitFor();
            await other.close();

            // 验证 Web 宿主动态获取、校验、运行、刷新恢复、更新、卸载与重装目录 .skapp 应用。
            const catalogPage = await context.newPage();
            const unwatchCatalog = watch(catalogPage);
            try {
                await login(
                    catalogPage,
                    url,
                    "catalog-fixture",
                    "native-fixture-password",
                );
                await catalogPage
                    .getByRole("button", { name: "应用中心", exact: true })
                    .click();
                const ac = catalogPage.frameLocator('iframe[title="应用中心"]');
                await ac
                    .getByRole("heading", { name: "探索", exact: true })
                    .waitFor();

                // 1. 损坏包必须被摘要校验拦截且不能入库。
                await ac
                    .locator('[data-discover-app="broken"]')
                    .getByRole("button", { name: "获取", exact: true })
                    .click();
                await ac
                    .getByRole("alertdialog")
                    .or(ac.getByRole("dialog"))
                    .getByRole("button", { name: "获取", exact: true })
                    .click();
                await ac
                    .getByText(/摘要不一致/)
                    .first()
                    .waitFor();

                // 2. 获取正常多块包（日历 1.0.0，含 525 KiB large.bin）并确认权限与网络来源。
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "获取", exact: true })
                    .click();
                await ac
                    .getByRole("alertdialog")
                    .or(ac.getByRole("dialog"))
                    .getByRole("button", { name: "获取", exact: true })
                    .click();
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "打开", exact: true })
                    .waitFor({ timeout: 20_000 });
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "打开", exact: true })
                    .click();

                const cal = catalogPage.frameLocator('iframe[title="日历"]');
                await cal
                    .getByRole("heading", { name: "日历 1.0.0", exact: true })
                    .waitFor();
                // 校验目录应用在独立 iframe 中保留了 <head><style>、<html>/<body style> 并补发了 DOMContentLoaded/load。
                await cal
                    .locator('body[data-loaded="yes"]')
                    .waitFor({ timeout: 5_000 });
                const calStyleCheck = await cal.locator("h1").evaluate((h1) => {
                    const doc = h1.ownerDocument;
                    return {
                        htmlClass: doc.documentElement.className,
                        htmlData: doc.documentElement.dataset.cal ?? "",
                        h1Color: getComputedStyle(h1).color,
                        bodyPaddingTop: getComputedStyle(doc.body).paddingTop,
                    };
                });
                assert.equal(calStyleCheck.htmlClass, "cal-theme");
                assert.equal(calStyleCheck.htmlData, "1");
                assert.equal(calStyleCheck.h1Color, "rgb(18, 52, 86)");
                assert.equal(calStyleCheck.bodyPaddingTop, "12px");
                await cal
                    .getByRole("button", { name: "计数 0", exact: true })
                    .click();
                await cal
                    .getByRole("button", { name: "计数 1", exact: true })
                    .waitFor();

                // 3. 刷新整个浏览器页面，验证从 IndexedDB 恢复已安装目录应用和持久化状态。
                await catalogPage.reload();
                await catalogPage
                    .getByRole("button", { name: "日历", exact: true })
                    .first()
                    .click();
                await cal
                    .getByRole("heading", { name: "日历 1.0.0", exact: true })
                    .waitFor();
                await cal
                    .getByRole("button", { name: "计数 1", exact: true })
                    .waitFor();

                // 4. 服务端上架 1.0.1，应用中心确认新增来源后升级，验证新版本生效且状态保留。
                gateway.advanceCalendar();
                await catalogPage
                    .getByRole("button", { name: "返回桌面", exact: true })
                    .click();
                await catalogPage
                    .getByRole("button", { name: "应用中心", exact: true })
                    .click();
                await ac
                    .getByRole("heading", { name: "探索", exact: true })
                    .waitFor();
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "更新", exact: true })
                    .waitFor({ timeout: 20_000 });
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "更新", exact: true })
                    .click();
                await ac
                    .getByRole("alertdialog")
                    .or(ac.getByRole("dialog"))
                    .getByRole("button", { name: "更新", exact: true })
                    .click();
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "打开", exact: true })
                    .waitFor({ timeout: 20_000 });
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "打开", exact: true })
                    .click();
                await cal
                    .getByRole("heading", { name: "日历 1.0.1", exact: true })
                    .waitFor();
                await cal
                    .getByRole("button", { name: "计数 1", exact: true })
                    .click();
                await cal
                    .getByRole("button", { name: "计数 2", exact: true })
                    .waitFor();

                // 5. 卸载后桌面移除，同来源重装后状态恢复为计数 2。
                await catalogPage
                    .getByRole("button", { name: "返回桌面", exact: true })
                    .click();
                await catalogPage
                    .getByRole("button", { name: "应用中心", exact: true })
                    .click();
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("heading", { name: "日历", exact: true })
                    .click();
                await ac
                    .getByRole("button", { name: "日历 更多操作", exact: true })
                    .click();
                await ac
                    .getByRole("menuitem", { name: "卸载", exact: true })
                    .click();
                await ac
                    .getByRole("alertdialog")
                    .or(ac.getByRole("dialog"))
                    .getByRole("button", { name: "卸载", exact: true })
                    .click();
                await ac
                    .getByRole("button", { name: "获取", exact: true })
                    .waitFor({ timeout: 20_000 });

                await ac
                    .getByRole("button", { name: "获取", exact: true })
                    .click();
                await ac
                    .getByRole("alertdialog")
                    .or(ac.getByRole("dialog"))
                    .getByRole("button", { name: "获取", exact: true })
                    .click();
                await ac
                    .getByRole("button", { name: "打开", exact: true })
                    .waitFor({ timeout: 20_000 });
                await ac
                    .getByRole("button", { name: "打开", exact: true })
                    .click();
                await cal
                    .getByRole("heading", { name: "日历 1.0.1", exact: true })
                    .waitFor();
                await cal
                    .getByRole("button", { name: "计数 2", exact: true })
                    .waitFor();
                await logout(catalogPage, "catalog-fixture");
            } finally {
                unwatchCatalog();
                await catalogPage.close();
            }

            await verifyReleaseLimits(context, url, origin, watch);
            console.log(
                "Chromium fixture integration passed",
                browser.version(),
            );
            assert.deepEqual(errors, []);
        } finally {
            await writeFile(
                artifacts + "/browser-console.log",
                errors.join("\n") + "\n",
            );
        }
    });
} finally {
    await gateway.close();
}
