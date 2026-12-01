import assert from "node:assert/strict";
import { browserTest, launcher, login, logout } from "./web-test-support.mjs";

const {
    SKYNET_WEB_BOOTSTRAP_KEY: key,
    SKYNET_WEB_REQUEST_ID: requestId,
    SKYNET_TEST_ADMIN_USERNAME: admin,
    SKYNET_TEST_ADMIN_PASSWORD: adminPassword,
    SKYNET_TEST_USERNAME: username,
    SKYNET_TEST_PASSWORD: password,
} = process.env;
assert(key && requestId && admin && adminPassword && username && password);

await browserTest(async ({ url, artifacts, page }) => {
    await page.goto(url);
    await page.locator("#gateway-bootstrap-key").waitFor();
    await page
        .getByRole("textbox", { name: "用户名", exact: true })
        .fill(admin);
    await page
        .locator('input[type="password"]')
        .filter({ visible: true })
        .first()
        .fill(adminPassword);
    await page.locator("#gateway-bootstrap-key").fill(key);
    await page.getByRole("button", { name: "注册账号", exact: true }).click();
    await launcher(page).waitFor();

    await page.getByRole("button", { name: "应用中心", exact: true }).click();
    const catalog = page.frameLocator('iframe[title="应用中心"]');
    await catalog
        .getByRole("tab", { name: "服务管理", exact: true })
        .or(catalog.getByRole("button", { name: "服务管理", exact: true }))
        .first()
        .click();
    await catalog
        .getByRole("button", { name: "查看 Agent 详情", exact: true })
        .click();
    await catalog.getByText(requestId, { exact: false }).first().waitFor();
    await catalog
        .getByRole("button", { name: "批准", exact: true })
        .filter({ visible: true })
        .last()
        .click();
    await catalog
        .getByText("运行中", { exact: true })
        .first()
        .waitFor({ timeout: 90_000 });
    await page.screenshot({ path: artifacts + "/first-run-approval.png" });

    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page.getByRole("button", { name: "设置", exact: true }).click();
    const settings = page.frameLocator('iframe[title="设置"]');
    await settings.getByText("用户管理", { exact: true }).first().click();
    await settings
        .getByRole("button", { name: "创建普通账号", exact: true })
        .click();
    await settings
        .getByRole("textbox", { name: "用户名", exact: true })
        .fill(username);
    await settings.locator('input[autocomplete="new-password"]').fill(password);
    await settings
        .getByRole("button", { name: "创建账号", exact: true })
        .click();
    await settings
        .getByText("普通账号已创建", { exact: true })
        .first()
        .waitFor();
    await page.screenshot({ path: artifacts + "/first-run-account.png" });
    await logout(page, admin);
    await login(page, url, username, password);
    console.log("独立回环部署首次注册、Web 审批和普通账号登录通过", url);
});
