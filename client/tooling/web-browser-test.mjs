import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { get } from "node:http";
import { fixtureGateway } from "./fixture-gateway.mjs";
import { verifyReleaseLimits } from "./web-runtime-browser-test.mjs";
import { verifyWorkspace } from "./web-workspace-test.mjs";
import {
    TEST_TIMEOUTS,
    agentDocument,
    browserTest,
    editor,
    frame,
    launcher,
    login,
    logout,
    openAgent,
    sendAgent,
    waitAppSnapshot,
    waitOrSurfaceError,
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
            ).evaluate(() => {
                // 异步触发 iframe 自重载，确保 evaluate 在导航前正常返回。
                setTimeout(() => location.reload(), 0);
            });
            await waitOrSurfaceError(
                page,
                "agent",
                editor(page).waitFor(),
                "Agent 自重载后恢复输入框",
            );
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
            await waitOrSurfaceError(
                page,
                "agent",
                waitAppSnapshot(
                    page,
                    "Agent",
                    (snapshot) => !!snapshot?.state?.sessions?.session,
                    "整页刷新后恢复 Agent 会话快照",
                ),
                "整页刷新后恢复 Agent 会话快照",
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

            // 阶段二浏览器实测：打开已恢复会话，粘贴超大 PNG 自动缩放铺白底转 JPEG 0.85 上传 → 草稿缩略图 → 发送 → 气泡缩略图 → Lightbox（遵守 LC-051 等过渡结束）与下载。
            const appFrame = frame(page);
            await appFrame
                .getByText("Native Agent", { exact: true })
                .first()
                .click();
            await appFrame
                .getByText("binary✓", { exact: false })
                .first()
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            const attachBtn = appFrame.getByRole("button", {
                name: "添加附件",
                exact: true,
            });
            await attachBtn.waitFor({ timeout: TEST_TIMEOUTS.ui });
            const agentFrame = await agentDocument(page);
            await waitOrSurfaceError(
                page,
                "agent",
                waitAppSnapshot(
                    page,
                    "Agent",
                    (snapshot) =>
                        !snapshot?.state?.sessions?.session?.session?.run_id,
                    "Agent 会话运行完成",
                    { timeout: TEST_TIMEOUTS.ui },
                ),
                "Agent 会话运行完成",
            );
            await agentFrame.evaluate(async () => {
                const canvas = document.createElement("canvas");
                canvas.width = 2600;
                canvas.height = 1600;
                const ctx = canvas.getContext("2d");
                if (!ctx) throw new Error("2d context unavailable");
                // 使用伪随机高熵像素，确保 2600x1600 PNG 体积 > 2 MiB 且压缩为 2048px JPEG 0.85 后明显变小。
                const imageData = ctx.createImageData(2600, 1600);
                const buf = imageData.data;
                let seed = 0x12345678;
                for (let i = 0; i < buf.length; i += 4) {
                    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
                    buf[i] = seed & 255;
                    buf[i + 1] = (seed >>> 8) & 255;
                    buf[i + 2] = (seed >>> 16) & 255;
                    buf[i + 3] = 255;
                }
                ctx.putImageData(imageData, 0, 0);
                const blob = await new Promise((resolve) =>
                    canvas.toBlob(resolve, "image/png"),
                );
                if (!blob) throw new Error("failed to build large png");
                const file = new File([blob], "retina-shot.png", {
                    type: "image/png",
                });
                const dt = new DataTransfer();
                dt.items.add(file);
                const editable = document.querySelector(
                    "#agent-message [contenteditable]",
                );
                if (!editable) throw new Error("agent editor not found");
                const pasteEvent = new ClipboardEvent("paste", {
                    bubbles: true,
                    cancelable: true,
                    clipboardData: dt,
                });
                editable.dispatchEvent(pasteEvent);
            });
            await appFrame
                .locator('[data-draft-attachments="true"] img')
                .first()
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            const uploadDeadline = Date.now() + TEST_TIMEOUTS.ui;
            while (
                gateway.agentHttpLog.uploads.length === 0 &&
                Date.now() < uploadDeadline
            ) {
                // 短间隔轮询内存中的夹具上传日志，截止时间受 TEST_TIMEOUTS.ui 约束。
                await new Promise((r) => setTimeout(r, 50));
            }
            if (gateway.agentHttpLog.uploads.length !== 1) {
                const draftText = await appFrame
                    .locator('[data-draft-attachments="true"]')
                    .textContent()
                    .catch(() => "<missing>");
                const statusText = await appFrame
                    .locator('[role="status"], [role="alert"]')
                    .allTextContents()
                    .catch(() => []);
                throw new Error(
                    `expected 1 upload, got ${gateway.agentHttpLog.uploads.length}; draft=${JSON.stringify(draftText)}; status=${JSON.stringify(statusText)}`,
                );
            }
            const uploadedImg = gateway.agentHttpLog.uploads[0];
            assert.equal(uploadedImg.kind, "image");
            assert.equal(uploadedImg.mime_type, "image/jpeg");
            assert.equal(uploadedImg.name, "retina-shot.jpg");
            assert(uploadedImg.size_bytes < 2 * 1024 * 1024);

            // 1) 模拟缩略图首次遇到 429（非 404）：展示「图片加载失败」+「重试」按钮而非误报「原图已移除」，点击重试后恢复缩略图
            gateway.failNextPreviewOnce(429);

            // 点击发送按钮（纯图无文字发送），校验 429 可重试恢复与消息气泡缩略图渲染
            await appFrame
                .getByRole("button", { name: "Send" })
                .or(appFrame.getByRole("button", { name: "发送" }))
                .first()
                .click();
            await appFrame
                .getByText("收到 1 个附件", { exact: false })
                .first()
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            const retryCard = appFrame
                .locator("[data-attachment-error]")
                .first();
            await retryCard.waitFor({ timeout: TEST_TIMEOUTS.ui });
            await retryCard
                .getByText("图片加载失败", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            assert.equal(
                await appFrame.locator("[data-attachment-missing]").count(),
                0,
                "429 临时限流绝不能误报为原图已移除",
            );
            await retryCard
                .getByRole("button", { name: "重试", exact: true })
                .click();
            const bubbleImg = appFrame
                .locator('[data-message-attachments="true"] img')
                .first();
            await bubbleImg.waitFor({ timeout: TEST_TIMEOUTS.ui });
            await bubbleImg.click();
            // 遵守 LC-051：等待 Lightbox 有限过渡动画全部完成后再断言终态并点击下载原图。
            const lightboxDownloadBtn = appFrame.getByRole("button", {
                name: "下载原图",
                exact: true,
            });
            await lightboxDownloadBtn.waitFor({ timeout: TEST_TIMEOUTS.ui });
            await agentFrame.evaluate(async () => {
                const anims = document
                    .getAnimations()
                    .filter(
                        (anim) =>
                            anim.effect?.getTiming().iterations !== Infinity,
                    );
                await Promise.allSettled(anims.map((anim) => anim.finished));
            });
            const downloadPromise = page.waitForEvent("download");
            await lightboxDownloadBtn.click();
            const download = await downloadPromise;
            assert.equal(download.suggestedFilename(), "retina-shot.jpg");
            assert.equal(gateway.agentHttpLog.downloads.length, 1);
            await page.keyboard.press("Escape");
            await lightboxDownloadBtn.waitFor({
                state: "detached",
                timeout: TEST_TIMEOUTS.ui,
            });

            // 阶段三浏览器实测：打开项目文件抽屉（遵守 LC-051 等有限过渡动画完成）→ 新建目录 → 上传与代码预览 → 前置重名确认覆盖 → 导出 .tar.gz → 删非空报错与删空目录。
            const waitAgentAnimations = async () => {
                await agentFrame.evaluate(async () => {
                    const anims = document
                        .getAnimations()
                        .filter(
                            (anim) =>
                                anim.effect?.getTiming().iterations !==
                                Infinity,
                        );
                    await Promise.allSettled(
                        anims.map((anim) => anim.finished),
                    );
                });
            };
            await appFrame
                .getByRole("button", { name: "项目文件", exact: true })
                .click();
            const drawerBody = appFrame.locator(
                '[data-project-files-drawer="true"]',
            );
            await drawerBody.waitFor({ timeout: TEST_TIMEOUTS.ui });
            await waitAgentAnimations();
            await appFrame
                .getByRole("button", { name: "新建目录", exact: true })
                .click();
            await waitAgentAnimations();
            await appFrame
                .getByRole("textbox", { name: "目录名称", exact: true })
                .fill("docs");
            await appFrame
                .getByRole("button", { name: "创建", exact: true })
                .click();
            await appFrame
                .getByRole("button", { name: "docs", exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("button", { name: "docs", exact: true })
                .click();
            await appFrame
                .getByText("当前目录为空", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });

            const projectFileInput = drawerBody.locator('input[type="file"]');
            await projectFileInput.setInputFiles({
                name: "notes.txt",
                mimeType: "text/plain",
                buffer: Buffer.from("hello-v1\n", "utf8"),
            });
            await appFrame
                .getByRole("button", { name: "notes.txt", exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });

            // 预览代码弹窗
            await appFrame
                .getByRole("button", { name: "notes.txt", exact: true })
                .click();
            await waitAgentAnimations();
            await appFrame
                .getByText("hello-v1", { exact: false })
                .first()
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("dialog", { name: "notes.txt" })
                .getByRole("button", { name: "关闭", exact: true })
                .last()
                .click();
            await waitAgentAnimations();

            // 前置重名检查：再次选择同名 notes.txt 应先弹 AlertDialog 选「覆盖」再覆盖上传
            await projectFileInput.setInputFiles({
                name: "notes.txt",
                mimeType: "text/plain",
                buffer: Buffer.from("hello-v2-overwrite\n", "utf8"),
            });
            await appFrame
                .getByText("检测到同名文件", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await waitAgentAnimations();
            await appFrame
                .getByRole("button", { name: "覆盖", exact: true })
                .click();
            await appFrame
                .getByText("上传完成", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("button", { name: "notes.txt", exact: true })
                .click();
            await waitAgentAnimations();
            await appFrame
                .getByText("hello-v2-overwrite", { exact: false })
                .first()
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("dialog", { name: "notes.txt" })
                .getByRole("button", { name: "关闭", exact: true })
                .last()
                .click();
            await waitAgentAnimations();

            // 导出 .tar.gz 触发浏览器原生下载
            const archiveDownloadPromise = page.waitForEvent("download");
            await appFrame
                .getByRole("button", { name: "导出 .tar.gz", exact: true })
                .click();
            const archiveDownload = await archiveDownloadPromise;
            assert.equal(archiveDownload.suggestedFilename(), "docs.tar.gz");
            assert.equal(gateway.agentHttpLog.archives.length, 1);

            // 返回根目录，先删非空目录验证 409 提示，再删文件后删空目录
            await appFrame.getByText("根目录", { exact: true }).first().click();
            await appFrame
                .getByRole("button", { name: "docs", exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("button", { name: "删除目录 docs", exact: true })
                .click();
            await waitAgentAnimations();
            await appFrame
                .getByRole("button", { name: "删除", exact: true })
                .click();
            await appFrame
                .getByText("目录非空，请先删除目录内文件", { exact: false })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });

            await appFrame
                .getByRole("button", { name: "docs", exact: true })
                .click();
            await appFrame
                .getByRole("button", {
                    name: "删除文件 notes.txt",
                    exact: true,
                })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("button", {
                    name: "删除文件 notes.txt",
                    exact: true,
                })
                .click();
            await waitAgentAnimations();
            await appFrame
                .getByRole("button", { name: "删除", exact: true })
                .click();
            await appFrame
                .getByText("当前目录为空", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });

            await appFrame.getByText("根目录", { exact: true }).first().click();
            await appFrame
                .getByRole("button", { name: "删除目录 docs", exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            await appFrame
                .getByRole("button", { name: "删除目录 docs", exact: true })
                .click();
            await waitAgentAnimations();
            await appFrame
                .getByRole("button", { name: "删除", exact: true })
                .click();
            await appFrame
                .getByRole("button", { name: "docs", exact: true })
                .waitFor({ state: "detached", timeout: TEST_TIMEOUTS.ui });
            await page.keyboard.press("Escape");
            await waitAgentAnimations();

            // 2) 遇到 415（格式不受支持）时显示「无法在线预览」且不展示重试按钮
            gateway.failNextPreviewOnce(415);
            await page.reload();
            await launcher(page).waitFor();
            await openAgent(page);
            const unsupportedFrame = frame(page);
            await unsupportedFrame
                .getByText("Native Agent", { exact: true })
                .first()
                .click();
            const unsupportedCard = unsupportedFrame
                .locator(`[data-attachment-unsupported="${uploadedImg.path}"]`)
                .first();
            await unsupportedCard.waitFor({ timeout: TEST_TIMEOUTS.ui });
            await unsupportedCard
                .getByText("无法在线预览", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            assert.equal(
                await unsupportedCard
                    .getByRole("button", { name: "重试", exact: true })
                    .count(),
                0,
                "415 不支持在线预览不应显示重试按钮",
            );

            // 3) 删除已发送附件文件后刷新：服务端返回 404 时才显示「原图已移除」（且不展示重试按钮）
            gateway.deleteAgentFile(uploadedImg.projectId, uploadedImg.path);
            await page.reload();
            await launcher(page).waitFor();
            await openAgent(page);
            const reloadedFrame = frame(page);
            await reloadedFrame
                .getByText("Native Agent", { exact: true })
                .first()
                .click();
            const missingCard = reloadedFrame
                .locator(`[data-attachment-missing="${uploadedImg.path}"]`)
                .first();
            await missingCard.waitFor({ timeout: TEST_TIMEOUTS.ui });
            await missingCard
                .getByText("原图已移除", { exact: true })
                .waitFor({ timeout: TEST_TIMEOUTS.ui });
            assert.equal(
                await missingCard
                    .getByRole("button", { name: "重试", exact: true })
                    .count(),
                0,
                "404 原图已移除不应显示重试按钮",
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
                await waitOrSurfaceError(
                    catalogPage,
                    "app-center",
                    ac
                        .getByRole("heading", { name: "探索", exact: true })
                        .waitFor(),
                    "应用中心探索页就绪",
                );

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
                    .waitFor({ timeout: TEST_TIMEOUTS.sync });
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "打开", exact: true })
                    .click();

                const cal = catalogPage.frameLocator('iframe[title="日历"]');
                await waitOrSurfaceError(
                    catalogPage,
                    "calendar",
                    cal
                        .getByRole("heading", {
                            name: "日历 1.0.0",
                            exact: true,
                        })
                        .waitFor(),
                    "日历 1.0.0 首次打开",
                );
                // 校验目录应用在独立 iframe 中保留了 <head><style>、<html>/<body style> 并补发了 DOMContentLoaded/load。
                await cal
                    .locator('body[data-loaded="yes"]')
                    .waitFor({ timeout: TEST_TIMEOUTS.ui });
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
                //    同时暂扣升级触发的 catalog-frame.html，等后台 Worker 恢复「计数 1」（status=running）后再放行，
                //    确定性回归验证 470764a（启动期 catalog.init 与 app-bootstrap.js 不丢失已恢复快照）。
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
                    .waitFor({ timeout: TEST_TIMEOUTS.sync });
                const catalogFramePattern = origin + "/catalog-frame.html*";
                let heldCatalogFrame = null;
                let catalogFrameHandled = false;
                let resolveCatalogFrameHeld;
                const catalogFrameHeld = new Promise((resolve) => {
                    resolveCatalogFrameHeld = resolve;
                });
                const releaseCatalogFrame = async () => {
                    if (!heldCatalogFrame) return;
                    const route = heldCatalogFrame;
                    heldCatalogFrame = null;
                    await route.continue().catch(() => {});
                };
                try {
                    await context.route(catalogFramePattern, async (route) => {
                        if (
                            !catalogFrameHandled &&
                            route.request().resourceType() === "document"
                        ) {
                            catalogFrameHandled = true;
                            heldCatalogFrame = route;
                            resolveCatalogFrameHeld();
                            return;
                        }
                        await route.continue();
                    });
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
                        .waitFor({ timeout: TEST_TIMEOUTS.sync });
                    let holdTimer;
                    try {
                        await Promise.race([
                            catalogFrameHeld,
                            new Promise((_, reject) => {
                                holdTimer = setTimeout(
                                    () =>
                                        reject(
                                            Error(
                                                "升级日历 1.0.1 时未拦截到 catalog-frame.html 请求",
                                            ),
                                        ),
                                    TEST_TIMEOUTS.ui,
                                );
                            }),
                        ]);
                    } finally {
                        clearTimeout(holdTimer);
                    }
                    // 通过应用中心公开的 snapshot 桥接确认日历 1.0.1 后台 Worker 已恢复为 running，再放行 catalog-frame.html。
                    const acFrame = await (
                        await catalogPage
                            .locator('iframe[title="应用中心"]')
                            .elementHandle()
                    ).contentFrame();
                    await acFrame.waitForFunction(
                        async () => {
                            const reqId =
                                "cal-ready-" +
                                Math.random().toString(36).slice(2);
                            const value = await new Promise((resolve) => {
                                const onMsg = (event) => {
                                    if (event.detail?.requestId === reqId) {
                                        window.removeEventListener(
                                            "skynet:message",
                                            onMsg,
                                        );
                                        resolve(event.detail.value);
                                    }
                                };
                                window.addEventListener(
                                    "skynet:message",
                                    onMsg,
                                );
                                window.__skynetTransport.postMessage({
                                    kind: "snapshot",
                                    requestId: reqId,
                                    input: {},
                                });
                            });
                            return (
                                value?.apps?.find(
                                    (item) => item.id === "calendar",
                                )?.status === "running"
                            );
                        },
                        null,
                        { timeout: TEST_TIMEOUTS.ui },
                    );
                    await releaseCatalogFrame();
                } finally {
                    await releaseCatalogFrame();
                    await context.unroute(catalogFramePattern).catch(() => {});
                }
                await ac
                    .locator('[data-discover-app="calendar"]')
                    .getByRole("button", { name: "打开", exact: true })
                    .click();
                await waitOrSurfaceError(
                    catalogPage,
                    "calendar",
                    cal
                        .getByRole("heading", {
                            name: "日历 1.0.1",
                            exact: true,
                        })
                        .waitFor(),
                    "日历 1.0.1 更新后打开",
                );
                await cal
                    .locator('body[data-loaded="yes"]')
                    .waitFor({ timeout: TEST_TIMEOUTS.ui });
                assert.equal(
                    (await cal.locator("#inc").textContent())?.trim(),
                    "计数 1",
                    "放行 catalog-frame.html 后界面应直接显示已恢复的计数 1，不能停在空状态计数 0",
                );
                const calFrame = await (
                    await catalogPage
                        .locator('iframe[title="日历"]')
                        .elementHandle()
                ).contentFrame();
                assert.equal(
                    await calFrame.evaluate(
                        () => window.__skynetInitialSnapshot?.state?.count,
                    ),
                    1,
                    "暂扣 catalog-frame.html 待后台恢复后放行，启动快照应已包含计数 1",
                );
                await cal
                    .getByRole("button", { name: "计数 1", exact: true })
                    .click();
                await cal
                    .getByRole("button", { name: "计数 2", exact: true })
                    .waitFor();
                assert.equal(
                    await calFrame.evaluate(
                        () => window.__skynetInitialSnapshot?.state?.count,
                    ),
                    2,
                    "宿主推送新快照后，启动快照视图应同步推进至计数 2",
                );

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
                    .waitFor({ timeout: TEST_TIMEOUTS.sync });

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
                    .waitFor({ timeout: TEST_TIMEOUTS.sync });
                await ac
                    .getByRole("button", { name: "打开", exact: true })
                    .click();
                await waitOrSurfaceError(
                    catalogPage,
                    "calendar",
                    cal
                        .getByRole("heading", {
                            name: "日历 1.0.1",
                            exact: true,
                        })
                        .waitFor(),
                    "日历 1.0.1 重装后打开",
                );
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
