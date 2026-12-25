import assert from "node:assert/strict";
import {
    TEST_TIMEOUTS,
    browserTest,
    createBrowserContext,
    launcher,
    login,
    logout,
    openAgent,
} from "./web-test-support.mjs";

const {
    SKYNET_WEB_BOOTSTRAP_KEY: key,
    SKYNET_TEST_ADMIN_USERNAME: admin,
    SKYNET_TEST_ADMIN_PASSWORD: adminPassword,
    SKYNET_TEST_USERNAME: username,
    SKYNET_TEST_PASSWORD: password,
} = process.env;
assert(key && admin && adminPassword && username && password);

const chunks = [];
for await (const chunk of process.stdin) chunks.push(chunk);
let provider;
try {
    provider = JSON.parse(Buffer.concat(chunks).toString("utf8"));
} catch {
    throw Error("未从标准输入收到有效的模型服务配置");
}
assert(
    Array.isArray(provider.providers) &&
        provider.providers.length > 0 &&
        provider.providers[0].api_key &&
        provider.providers[0].models.length,
);

await browserTest(async ({ url, artifacts, browser, page }) => {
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
    await catalog
        .getByText("运行中", { exact: true })
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.rollout });
    await page.screenshot({ path: artifacts + "/first-run-approval.png" });

    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page.getByRole("button", { name: "设置", exact: true }).click();
    const settings = page.frameLocator('iframe[title="设置"]');
    await settings.getByText("用户管理", { exact: true }).first().click();
    await settings
        .getByRole("button", { name: "创建账号", exact: true })
        .click();
    const createDialog = settings.getByRole("dialog");
    await createDialog
        .getByRole("textbox", { name: "用户名", exact: true })
        .fill(username);
    await createDialog
        .locator('input[autocomplete="new-password"]')
        .fill(password);
    await createDialog
        .getByRole("button", { name: "创建账号", exact: true })
        .click();
    await settings
        .getByText("普通账号已创建", { exact: true })
        .first()
        .waitFor();
    await page.screenshot({ path: artifacts + "/first-run-account.png" });
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    const agent = await openAgent(page);
    await agent
        .getByText("Agent 管理员尚未配置模型服务", { exact: true })
        .filter({ visible: true })
        .first()
        .waitFor();
    // 普通账号在管理员保存前就已在线，验证不重新登录也能拿到新清单。
    const userContext = await createBrowserContext(browser);
    const userPage = await userContext.newPage();
    userPage.setDefaultTimeout(TEST_TIMEOUTS.ui);
    await login(userPage, url, username, password);
    const userAgent = await openAgent(userPage);
    const unconfigured = userAgent
        .getByText("Agent 管理员尚未配置模型服务", { exact: true })
        .filter({ visible: true })
        .first();
    await unconfigured.waitFor();
    await userAgent
        .getByRole("button", { name: "选择模型", exact: true })
        .click();
    await userAgent
        .locator('[data-agent-model-list="true"]')
        .getByText("暂无可用模型", { exact: true })
        .waitFor();
    const refresh = userAgent.getByRole("button", {
        name: "刷新模型",
        exact: true,
    });
    await agent
        .getByRole("button", { name: "Agent 设置", exact: true })
        .first()
        .click();
    const form = agent.getByRole("form", { name: "模型服务" });
    const firstProvider = provider.providers[0];
    await form.getByRole("button", { name: "添加供应商", exact: true }).click();
    await form
        .getByLabel("供应商名称", { exact: false })
        .fill(firstProvider.name || "默认供应商");
    await form
        .getByLabel("服务地址", { exact: false })
        .fill(firstProvider.base_url);
    for (const [i, model] of firstProvider.models.entries()) {
        await form
            .getByRole("button", { name: "手动添加模型", exact: true })
            .click();
        await form
            .getByLabel(new RegExp("^模型 ID " + (i + 1) + "(?:\\s|$)"))
            .fill(model.id);
        await form
            .getByLabel(new RegExp("^显示名称 " + (i + 1) + "(?:\\s|$)"))
            .fill(model.name);
    }
    const defaultRemoteId = provider.default_model_id.includes("/")
        ? provider.default_model_id.slice(
              provider.default_model_id.indexOf("/") + 1,
          )
        : provider.default_model_id;
    const permissionRemoteId = provider.permission_model_id?.includes("/")
        ? provider.permission_model_id.slice(
              provider.permission_model_id.indexOf("/") + 1,
          )
        : provider.permission_model_id;
    async function choose(label, remoteId) {
        const index = firstProvider.models.findIndex(
            (model) => model.id === remoteId,
        );
        assert(index >= 0);
        await form.getByRole("combobox", { name: label, exact: true }).click();
        await agent
            .getByRole("option")
            .nth(label === "权限判断模型" ? index + 1 : index)
            .click();
    }
    await choose("默认模型", defaultRemoteId);
    if (permissionRemoteId) await choose("权限判断模型", permissionRemoteId);
    const secret = form.locator('input[type="password"]');
    // Playwright 的失败调用记录可能包含 fill 的参数。
    try {
        await secret.fill(firstProvider.api_key);
    } catch {
        throw Error("模型密钥输入失败");
    }
    await form.getByRole("button", { name: "保存模型服务" }).click();
    await agent.getByText("模型服务已更新", { exact: true }).waitFor();
    await form.getByText("留空保持不变", { exact: true }).waitFor();
    assert((await secret.inputValue()) === "", "模型密钥输入框未清空");
    await refresh.click();
    const chosen = firstProvider.models.find(
        (model) => model.id === defaultRemoteId,
    );
    await userAgent
        .locator(`[data-agent-model-option$="/${chosen.id}"]`)
        .first()
        .waitFor();
    await userPage.screenshot({ path: artifacts + "/first-run-refresh.png" });
    await userPage.keyboard.press("Escape");
    await unconfigured.waitFor({ state: "hidden" });
    await userAgent
        .getByRole("button", { name: "选择模型", exact: true })
        .filter({ hasText: chosen.name })
        .waitFor();
    await userContext.close();
    await page.keyboard.press("Escape");
    await logout(page, admin);
    await login(page, url, username, password);
    console.log("独立回环部署首次注册、Web 审批和普通账号登录通过", url);
});
