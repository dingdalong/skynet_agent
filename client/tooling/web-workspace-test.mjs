import assert from "node:assert/strict";
import { editor, openAgent } from "./web-test-support.mjs";

export async function verifyWorkspace(page) {
    await openAgent(page);
    const palette = page.getByPlaceholder("搜索应用、分屏或工作区命令…");
    await editor(page).click();
    await page.keyboard.press("Control+k");
    await palette.waitFor();
    // The modal is above the iframe. Clicking its backdrop closes it.
    await page.mouse.click(8, 8);
    await palette.waitFor({ state: "hidden" });

    await editor(page).click();
    await page.keyboard.press("Control+k");
    await page.getByText("与 设置 并排分屏", { exact: true }).click();
    const settings = page.frameLocator('iframe[title="设置"]');
    await settings
        .getByRole("heading", { name: "外观模式", exact: true })
        .waitFor();
    const agentToolbar = page.getByRole("toolbar", {
        name: "Agent工具栏",
        exact: true,
    });
    const settingsToolbar = page.getByRole("toolbar", {
        name: "设置工具栏",
        exact: true,
    });
    await page.waitForFunction(
        () =>
            document.querySelector('[data-pane-toolbar="settings"]')?.dataset
                .activePane === "true",
    );
    await editor(page).click();
    await page.waitForFunction(
        () =>
            document.querySelector('[data-pane-toolbar="agent"]')?.dataset
                .activePane === "true",
    );
    assert(
        (await agentToolbar.isVisible()) && (await settingsToolbar.isVisible()),
    );

    await settings.getByText("深色", { exact: true }).first().click();
    await page.locator('html:has(iframe[title="设置"])').waitFor();
    const settingsFrame = await (
        await page.locator('iframe[title="设置"]').elementHandle()
    ).contentFrame();
    await settingsFrame.waitForFunction(
        () => document.documentElement.dataset.theme === "dark",
    );
    await page.reload();
    await page.getByRole("button", { name: "设置", exact: true }).click();
    await settings
        .getByRole("heading", { name: "外观模式", exact: true })
        .waitFor();
    const reopened = await (
        await page.locator('iframe[title="设置"]').elementHandle()
    ).contentFrame();
    await reopened.waitForFunction(
        () => document.documentElement.dataset.theme === "dark",
    );

    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page.getByRole("button", { name: "应用中心", exact: true }).click();
    const center = page.frameLocator('iframe[title="应用中心"]');
    await center.getByText("发现", { exact: true }).first().waitFor();
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page.getByRole("button", { name: "设置", exact: true }).waitFor();
}
