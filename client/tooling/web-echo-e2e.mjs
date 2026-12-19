import assert from "node:assert/strict";
import { browserTest, login } from "./web-test-support.mjs";

const { SKYNET_TEST_USERNAME: username, SKYNET_TEST_PASSWORD: password } =
    process.env;
if (!username || !password) throw Error("缺少 K8s Web 验收账号");

await browserTest(async ({ url, page }) => {
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("console", (msg) => {
        if (msg.type() === "error") errors.push(msg.text());
    });

    await login(page, url, username, password);

    const openAppCenter = async () => {
        await page
            .getByRole("button", { name: "应用中心", exact: true })
            .first()
            .click();
        return page.frameLocator('iframe[title="应用中心"]');
    };

    const confirmDialogIfShown = async (ac, label) => {
        const dialogBtn = ac
            .getByRole("alertdialog")
            .or(ac.getByRole("dialog"))
            .getByRole("button", { name: label, exact: true });
        if (await dialogBtn.isVisible({ timeout: 3_000 }).catch(() => false)) {
            await dialogBtn.click();
        }
    };

    // 1. 应用中心获取 Echo 1.0.2（真实 K8s App Center 分块下载 + 权限确认）
    const ac = await openAppCenter();
    await ac.getByRole("heading", { name: "探索", exact: true }).waitFor();
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "获取", exact: true })
        .click();
    await confirmDialogIfShown(ac, "获取");
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .waitFor({ timeout: 30_000 });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .click();

    // 2. 在 Echo 中发送真实 EchoRepeatReq，核对真实 K8s Echo Pod 回包与推送通知
    const echo = page.frameLocator('iframe[title="Echo"]');
    await echo
        .getByRole("heading", { name: "Echo 1.0.2", exact: true })
        .waitFor({ timeout: 20_000 });
    await echo.getByRole("button", { name: "发送 Echo", exact: true }).click();
    await echo.getByText("reply:echo-web-1", { exact: true }).waitFor({
        timeout: 20_000,
    });
    await echo.getByText("ntf:echo-web-1", { exact: true }).waitFor({
        timeout: 20_000,
    });
    await echo.getByText("计数 1", { exact: true }).waitFor();

    // 3. 刷新整个浏览器页面，验证从 IndexedDB 恢复 Echo 包和状态
    await page.reload();
    await page
        .getByRole("button", { name: "Echo", exact: true })
        .first()
        .click();
    await echo
        .getByRole("heading", { name: "Echo 1.0.2", exact: true })
        .waitFor({ timeout: 20_000 });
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
        timeout: 30_000,
    });
    await ac.getByRole("button", { name: "关闭", exact: true }).last().click();
    await echoService
        .getByText("运行中", { exact: true })
        .first()
        .waitFor({ timeout: 60_000 });

    const exploreNav = ac
        .getByRole("tab", { name: /探索/ })
        .or(ac.getByRole("button", { name: /探索/ }))
        .first();
    await exploreNav.click();
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "更新", exact: true })
        .waitFor({ timeout: 30_000 });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "更新", exact: true })
        .click();
    await confirmDialogIfShown(ac, "更新");
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .waitFor({ timeout: 30_000 });
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("button", { name: "打开", exact: true })
        .click();

    await echo
        .getByRole("heading", { name: "Echo 1.0.3", exact: true })
        .waitFor({ timeout: 20_000 });
    await echo.getByText("计数 1", { exact: true }).waitFor();
    const echoDeadline = Date.now() + 45_000;
    while (true) {
        await echo
            .getByRole("button", { name: "发送 Echo", exact: true })
            .click();
        const replied = await echo
            .getByText("reply:echo-web-2", { exact: true })
            .waitFor({ timeout: 3_000 })
            .then(() => true)
            .catch(() => false);
        if (replied) break;
        if (Date.now() >= echoDeadline) {
            throw Error("等待 Echo 1.0.3 服务端滚动上线并响应超时");
        }
        await page.waitForTimeout(500);
    }
    await echo.getByText("ntf:echo-web-2", { exact: true }).waitFor({
        timeout: 20_000,
    });
    await echo.getByText("计数 2", { exact: true }).waitFor();

    // 5. 卸载后验证移除，同来源重装后状态恢复为计数 2
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await openAppCenter();
    await ac
        .locator('[data-discover-app="echo"]')
        .getByRole("heading", { name: "Echo", exact: true })
        .click();
    await ac
        .getByRole("button", { name: "Echo 更多操作", exact: true })
        .click();
    await ac.getByRole("menuitem", { name: "卸载", exact: true }).click();
    await confirmDialogIfShown(ac, "卸载");
    await ac
        .getByRole("button", { name: "获取", exact: true })
        .waitFor({ timeout: 20_000 });

    await ac.getByRole("button", { name: "获取", exact: true }).click();
    await confirmDialogIfShown(ac, "获取");
    await ac
        .getByRole("button", { name: "打开", exact: true })
        .waitFor({ timeout: 30_000 });
    await ac.getByRole("button", { name: "打开", exact: true }).click();
    await echo
        .getByRole("heading", { name: "Echo 1.0.3", exact: true })
        .waitFor({ timeout: 20_000 });
    await echo.getByText("计数 2", { exact: true }).waitFor();

    assert.deepEqual(errors, [], "Web 动态 Echo 验收不应产生控制台或页面错误");
    console.log(
        "K8s + Web 宿主 Echo 动态获取、网关往返、刷新恢复、升级、卸载与重装全部通过",
    );
});
