import assert from "node:assert/strict";
import {
    TEST_TIMEOUTS,
    browserTest,
    login,
    waitOrSurfaceError,
} from "./web-test-support.mjs";

const { SKYNET_TEST_USERNAME: username, SKYNET_TEST_PASSWORD: password } =
    process.env;
if (!username || !password) throw Error("缺少 K8s Web 验收账号");

await browserTest(async ({ url, context, page }) => {
    const errors = [];
    let allowExpected413Console = false;
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("console", (msg) => {
        if (msg.type() === "error") {
            if (allowExpected413Console && msg.text().includes("413")) return;
            errors.push(msg.text());
        }
    });

    await login(page, url, username, password);

    const openAppCenter = async () => {
        await page
            .getByRole("button", { name: "应用中心", exact: true })
            .first()
            .click();
        return page.frameLocator('iframe[title="应用中心"]');
    };

    // 仅对明确会触发确认弹窗的业务动作调用：首次获取、卸载、重装均必弹；Echo 1.0.2 → 1.0.3 权限未变，更新不弹窗。
    const confirmDialog = async (ac, label) => {
        const dialogBtn = ac
            .getByRole("alertdialog")
            .or(ac.getByRole("dialog"))
            .getByRole("button", { name: label, exact: true });
        await dialogBtn.waitFor({ timeout: TEST_TIMEOUTS.ui });
        await dialogBtn.click();
    };

    // 1. 应用中心获取 Echo 1.0.2（真实 K8s App Center 分块下载 + 权限确认 + 商店真实图标校验）
    const ac = await openAppCenter();
    await waitOrSurfaceError(
        page,
        "app-center",
        ac.getByRole("heading", { name: "探索", exact: true }).waitFor(),
        "应用中心探索页就绪",
    );
    await ac
        .locator(
            '[data-discover-app="echo"] [data-app-icon-tile="artwork"] img',
        )
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "获取", exact: true })
        .click();
    await confirmDialog(ac, "获取");
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .click();

    // 2. 在 Echo 中发送真实 EchoRepeatReq，核对真实 K8s Echo Pod 回包与推送通知
    const echo = page.frameLocator('iframe[title="Echo"]');
    await waitOrSurfaceError(
        page,
        "echo",
        echo
            .getByRole("heading", { name: "Echo 1.0.2", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "Echo 1.0.2 首次打开",
    );
    await echo.getByRole("button", { name: "发送 Echo", exact: true }).click();
    await echo.getByText("reply:echo-web-1", { exact: true }).waitFor({
        timeout: TEST_TIMEOUTS.sync,
    });
    await echo.getByText("ntf:echo-web-1", { exact: true }).waitFor({
        timeout: TEST_TIMEOUTS.sync,
    });
    await echo.getByText("计数 1", { exact: true }).waitFor();

    // 3. 刷新整个浏览器页面，验证从 IndexedDB 恢复 Echo 包、真实桌面图标和持久化状态
    await page.reload();
    await page
        .locator('[data-app-artwork="tile"][data-app-artwork-id="echo"] img')
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await page
        .getByRole("button", { name: "Echo", exact: true })
        .first()
        .click();
    await waitOrSurfaceError(
        page,
        "echo",
        echo
            .getByRole("heading", { name: "Echo 1.0.2", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "刷新后恢复 Echo 1.0.2",
    );
    await echo.getByText("reply:echo-web-1", { exact: true }).waitFor();
    await echo.getByText("计数 1", { exact: true }).waitFor();

    // 4. 在应用中心服务管理批准待审的 Echo 1.0.3 升级，等待新版本在线后在探索页完成更新
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await openAppCenter();
    const servicesNav = ac
        .getByRole("tab", { name: /服务管理/ })
        .or(ac.getByRole("button", { name: /服务管理/ }))
        .first();
    await servicesNav.click();
    const echoService = ac.locator('[data-service-id="echo"]');
    await echoService
        .getByRole("button", { name: "审核", exact: true })
        .click();
    await ac.getByRole("button", { name: "批准", exact: true }).click();
    await ac.getByText("已批准上架申请", { exact: false }).first().waitFor({
        timeout: TEST_TIMEOUTS.sync,
    });
    await ac.getByRole("button", { name: "返回服务管理", exact: true }).click();
    await echoService
        .getByText("运行中", { exact: true })
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.rollout });

    const exploreNav = ac
        .getByRole("tab", { name: /探索/ })
        .or(ac.getByRole("button", { name: /探索/ }))
        .first();
    await exploreNav.click();
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "更新", exact: true })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "更新", exact: true })
        .click();
    // Echo 1.0.2 → 1.0.3 未新增权限或网络来源，不弹出确认框，直接等待更新完成后出现「打开」。
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .click();

    await waitOrSurfaceError(
        page,
        "echo",
        echo
            .getByRole("heading", { name: "Echo 1.0.3", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "Echo 1.0.3 更新后打开",
    );
    await echo.getByText("计数 1", { exact: true }).waitFor();
    const echoDeadline = Date.now() + TEST_TIMEOUTS.rollout;
    while (true) {
        await echo
            .getByRole("button", { name: "发送 Echo", exact: true })
            .click();
        // 单次重试探针保持 3s 上限，避免放大后显著减少外层 rollout 窗口内的重试次数。
        const replied = await echo
            .getByText("reply:echo-web-2", { exact: true })
            .waitFor({ timeout: 3_000 })
            .then(() => true)
            .catch(() => false);
        if (replied) break;
        if (Date.now() >= echoDeadline) {
            throw Error("等待 Echo 1.0.3 服务端滚动上线并响应超时");
        }
        // 滚动上线重试退避间隔，受外层 echoDeadline（TEST_TIMEOUTS.rollout）约束。
        await page.waitForTimeout(500);
    }
    await echo.getByText("ntf:echo-web-2", { exact: true }).waitFor({
        timeout: TEST_TIMEOUTS.sync,
    });
    await echo.getByText("计数 2", { exact: true }).waitFor();

    // 5. 详情页校验预览画廊与灯箱，卸载后验证移除，同来源重装后状态恢复为计数 2
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await openAppCenter();
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("heading", { name: "Echo", exact: true })
        .click();
    await ac
        .locator('[data-screenshot-gallery="echo"] img')
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .locator(
            '[data-app-detail-hero="true"] [data-app-icon-tile="artwork"] img',
        )
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .getByRole("button", { name: "Echo 更多操作", exact: true })
        .click();
    await ac.getByRole("menuitem", { name: "卸载", exact: true }).click();
    await confirmDialog(ac, "卸载");
    await ac
        .getByRole("button", { name: "获取", exact: true })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });

    await ac.getByRole("button", { name: "获取", exact: true }).click();
    await confirmDialog(ac, "获取");
    await ac
        .getByRole("button", { name: "打开", exact: true })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac.getByRole("button", { name: "打开", exact: true }).click();
    await waitOrSurfaceError(
        page,
        "echo",
        echo
            .getByRole("heading", { name: "Echo 1.0.3", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "Echo 1.0.3 重装后打开",
    );
    await echo.getByText("计数 2", { exact: true }).waitFor();

    // 6. 在应用中心服务详情通过 apps.openTest（「打开测试版」）打开独立测试子域（1.0.4），
    //    校验哈希票据即时擦除、测试槽独立往返、F5 刷新不断连、不顶掉主站登录与正式版存储，并清理测试槽。
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await openAppCenter();
    await servicesNav.click();
    await echoService
        .getByRole("button", { name: "查看 Echo 详情", exact: true })
        .click();
    const testScopeBtn = ac
        .getByRole("radio", { name: "隔离测试槽", exact: true })
        .or(ac.getByRole("button", { name: "隔离测试槽", exact: true }))
        .first();
    await testScopeBtn.waitFor({ timeout: TEST_TIMEOUTS.ui });
    await testScopeBtn.click();
    // 阶段 4：在隔离测试槽详情通过真实 Web 宿主桥点击「运行 AI 审查」，经 3 秒轮询展示服务端通过报告（含增量审查与模型信息）。
    const runAiReviewBtn = ac.getByRole("button", {
        name: "运行 AI 审查",
        exact: true,
    });
    await runAiReviewBtn.waitFor({ timeout: TEST_TIMEOUTS.sync });
    await runAiReviewBtn.click();
    await ac
        .getByText("假模型确定性审查通过", { exact: false })
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .getByText("增量审查", { exact: true })
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await ac
        .getByText("模型：fake-review-model", { exact: true })
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    const openTestBtn = ac.getByRole("button", {
        name: "打开测试版",
        exact: true,
    });
    await openTestBtn.waitFor({ timeout: TEST_TIMEOUTS.sync });
    const [testPage] = await Promise.all([
        context.waitForEvent("page", { timeout: TEST_TIMEOUTS.sync }),
        openTestBtn.click(),
    ]);
    const testErrors = [];
    testPage.on("pageerror", (error) => testErrors.push(error.message));
    testPage.on("console", (msg) => {
        if (msg.type() === "error") testErrors.push(msg.text());
    });
    await testPage.waitForLoadState("domcontentloaded");
    const testEcho = testPage.frameLocator('iframe[title="Echo"]');
    await waitOrSurfaceError(
        testPage,
        "echo",
        testEcho
            .getByRole("heading", { name: "Echo 1.0.4", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "测试子域 Echo 1.0.4 打开",
    );
    assert.match(
        new URL(testPage.url()).hostname,
        /^skynet-test-[0-9a-f]{12}-[0-9]+\.localhost$/,
        `测试标签页域名不符合预期: ${testPage.url()}`,
    );
    assert.equal(
        new URL(testPage.url()).hash,
        "",
        `测试票据哈希未被即时擦除: ${testPage.url()}`,
    );
    await testEcho
        .getByRole("button", { name: "发送 Echo", exact: true })
        .click();
    await testEcho.getByText("reply:echo-web-1", { exact: true }).waitFor({
        timeout: TEST_TIMEOUTS.sync,
    });
    await testEcho.getByText("ntf:echo-web-1", { exact: true }).waitFor({
        timeout: TEST_TIMEOUTS.sync,
    });
    await testEcho.getByText("计数 1", { exact: true }).waitFor();

    // 测试子域刷新（F5）经 /auth/status + /auth/resume 存活，状态保持为测试版计数 1。
    await testPage.reload();
    await waitOrSurfaceError(
        testPage,
        "echo",
        testEcho
            .getByRole("heading", { name: "Echo 1.0.4", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "测试子域刷新后恢复 Echo 1.0.4",
    );
    await testEcho.getByText("计数 1", { exact: true }).waitFor();
    await testPage.close();
    assert.deepEqual(testErrors, [], "测试子域不应产生控制台或页面错误");

    // 切回主站并刷新，主登录态与正式版 Echo 1.0.3（计数 2）毫发无损。
    await page.reload();
    await page
        .getByRole("button", { name: "Echo", exact: true })
        .first()
        .click();
    await waitOrSurfaceError(
        page,
        "echo",
        echo
            .getByRole("heading", { name: "Echo 1.0.3", exact: true })
            .waitFor({ timeout: TEST_TIMEOUTS.sync }),
        "主站刷新后恢复 Echo 1.0.3",
    );
    await echo.getByText("计数 2", { exact: true }).waitFor();

    // 通过真实 Chromium + Nginx 向 /apps/echo 发送 20 MiB 提前拒收与中途拒收请求，验证 Gateway 排空后浏览器稳定读到 413 JSON（非网络重置）。
    allowExpected413Console = true;
    try {
        const reject20m = await page.evaluate(async () => {
            const payload = new Blob([new Uint8Array(20 * 1024 * 1024)], {
                type: "application/octet-stream",
            });
            const earlyRes = await fetch("/apps/echo/stream/reject-early", {
                method: "POST",
                credentials: "same-origin",
                headers: { "X-Skynet-Auth": "1" },
                body: payload,
            });
            const earlyJson = await earlyRes.json();
            const midRes = await fetch("/apps/echo/stream/reject-mid", {
                method: "POST",
                credentials: "same-origin",
                headers: { "X-Skynet-Auth": "1" },
                body: payload,
            });
            const midJson = await midRes.json();
            return {
                earlyStatus: earlyRes.status,
                earlyError: earlyJson?.error ?? "",
                midStatus: midRes.status,
                midError: midJson?.error ?? "",
            };
        });
        assert.equal(reject20m.earlyStatus, 413);
        assert.equal(reject20m.earlyError, "测试提前拒收 413");
        assert.equal(reject20m.midStatus, 413);
        assert.equal(reject20m.midError, "测试流写中途拒收 413");
    } finally {
        allowExpected413Console = false;
    }

    // 在应用中心清理测试槽。
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await openAppCenter();
    await servicesNav.click();
    await echoService
        .getByRole("button", { name: "查看 Echo 详情", exact: true })
        .click();
    await testScopeBtn.waitFor({ timeout: TEST_TIMEOUTS.ui });
    await testScopeBtn.click();
    await ac.getByRole("button", { name: "清理测试槽", exact: true }).click();
    await ac
        .getByRole("alertdialog")
        .getByRole("button", { name: "清理测试槽", exact: true })
        .click();
    await openTestBtn.waitFor({
        state: "hidden",
        timeout: TEST_TIMEOUTS.sync,
    });

    // 7. 阶段 5：超级管理员在「设置 → 基础设施」只读查看 MongoDB/Gitea 摘要并执行 MongoDB ping 与 Gitea 连通测试
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page
        .getByRole("button", { name: "设置", exact: true })
        .first()
        .click();
    const settingsFrame = page.frameLocator('iframe[title="设置"]');
    const infraNav = settingsFrame
        .getByRole("button", { name: "基础设施", exact: true })
        .or(settingsFrame.getByRole("tab", { name: "基础设施", exact: true }))
        .first();
    await infraNav.waitFor({ timeout: TEST_TIMEOUTS.sync });
    await infraNav.click();
    await settingsFrame
        .locator('[data-infra-card="mongodb"]')
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await settingsFrame
        .locator('[data-infra-card="mongodb"]')
        .getByRole("button", { name: "测试连接", exact: true })
        .click();
    await settingsFrame
        .getByText("MongoDB 连接检测通过", { exact: false })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });
    await settingsFrame
        .locator('[data-infra-card="gitea"]')
        .getByRole("button", { name: "测试当前连接", exact: true })
        .click();
    await settingsFrame
        .getByText("Gitea 连接校验通过", { exact: false })
        .waitFor({ timeout: TEST_TIMEOUTS.sync });

    assert.deepEqual(errors, [], "Web 动态 Echo 验收不应产生控制台或页面错误");
    console.log(
        "K8s + Web 宿主 Echo 动态获取、网关往返、刷新恢复、升级、测试子域隔离、卸载与重装全部通过",
    );
});
