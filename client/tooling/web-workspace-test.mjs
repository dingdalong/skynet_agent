import assert from "node:assert/strict";
import { editor, openAgent } from "./web-test-support.mjs";

export async function verifyWorkspace(page) {
    await openAgent(page);
    const agentFrame = await (
        await page.locator('iframe[title="Agent"]').elementHandle()
    ).contentFrame();
    const composerInteraction = await agentFrame.evaluate(() => {
        const input = document.querySelector("textarea, input");
        if (!input) return null;
        const ctx = new MouseEvent("contextmenu", {
            bubbles: true,
            cancelable: true,
        });
        input.dispatchEvent(ctx);
        return {
            userSelect:
                getComputedStyle(input).userSelect ||
                getComputedStyle(input).webkitUserSelect,
            contextBlocked: ctx.defaultPrevented,
        };
    });
    assert(composerInteraction);
    assert.equal(composerInteraction.userSelect, "text");
    assert.equal(composerInteraction.contextBlocked, false);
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
        .getByRole("heading", { name: "外观与显示", exact: true })
        .waitFor();
    const agentToolbar = page.getByRole("toolbar", {
        name: "Agent工具栏",
        exact: true,
    });
    const settingsToolbar = page.getByRole("toolbar", {
        name: "设置工具栏",
        exact: true,
    });
    // Hovering the home icon button shows a tooltip that is never occluded by the iframe below.
    await agentToolbar
        .getByRole("button", { name: "返回桌面", exact: true })
        .hover();
    await page
        .locator('[role="tooltip"]')
        .first()
        .waitFor({ state: "visible" });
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
        .getByRole("heading", { name: "外观与显示", exact: true })
        .waitFor();
    const reopened = await (
        await page.locator('iframe[title="设置"]').elementHandle()
    ).contentFrame();
    await reopened.waitForFunction(
        () => document.documentElement.dataset.theme === "dark",
    );

    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    const desktopInteraction = await page.evaluate(() => {
        const bodyStyle = getComputedStyle(document.body);
        const target =
            document.querySelector('[data-drop-area="desktop"]') ??
            document.body;
        const ctx = new MouseEvent("contextmenu", {
            bubbles: true,
            cancelable: true,
        });
        target.dispatchEvent(ctx);
        const drag = new Event("dragstart", {
            bubbles: true,
            cancelable: true,
        });
        target.dispatchEvent(drag);
        return {
            userSelect: bodyStyle.userSelect || bodyStyle.webkitUserSelect,
            contextBlocked: ctx.defaultPrevented,
            dragBlocked: drag.defaultPrevented,
        };
    });
    assert.equal(desktopInteraction.userSelect, "none");
    assert.equal(desktopInteraction.contextBlocked, true);
    assert.equal(desktopInteraction.dragBlocked, true);

    await page.getByRole("button", { name: "应用中心", exact: true }).click();
    const center = page.frameLocator('iframe[title="应用中心"]');
    await center.getByRole("heading", { name: "探索", exact: true }).waitFor();
    await center.getByText("此设备仅浏览", { exact: true }).waitFor();
    const centerFrame = await (
        await page.locator('iframe[title="应用中心"]').elementHandle()
    ).contentFrame();
    const coverInteraction = await centerFrame.evaluate(() => {
        const img = document.querySelector("[data-discover-app] img");
        if (!img) return null;
        const ctx = new MouseEvent("contextmenu", {
            bubbles: true,
            cancelable: true,
        });
        img.dispatchEvent(ctx);
        const drag = new Event("dragstart", {
            bubbles: true,
            cancelable: true,
        });
        img.dispatchEvent(drag);
        return {
            userSelect:
                getComputedStyle(img).userSelect ||
                getComputedStyle(img).webkitUserSelect,
            contextBlocked: ctx.defaultPrevented,
            dragBlocked: drag.defaultPrevented,
        };
    });
    assert(coverInteraction);
    assert.equal(coverInteraction.userSelect, "none");
    assert.equal(coverInteraction.contextBlocked, true);
    assert.equal(coverInteraction.dragBlocked, true);

    await center
        .locator('[data-discover-app="calendar"]')
        .getByRole("heading", { name: "日历", exact: true })
        .click();
    await center
        .getByRole("heading", { name: "权限与隐私", exact: true })
        .waitFor();
    const appDetailSelectable = await centerFrame.evaluate(() => {
        const meta = document.querySelector('[data-selectable="true"]');
        return meta
            ? getComputedStyle(meta).userSelect ||
                  getComputedStyle(meta).webkitUserSelect
            : null;
    });
    assert.equal(appDetailSelectable, "text");
    assert.equal(
        await center
            .getByRole("button", { name: "服务管理", exact: true })
            .count(),
        0,
    );
    assert(
        await center
            .getByRole("button", { name: "仅浏览", exact: true })
            .isDisabled(),
    );
    await center.getByRole("button", { name: "返回探索", exact: true }).click();
    const installedTab = center.getByRole("tab", {
        name: "已安装",
        exact: true,
    });
    await installedTab
        .or(center.getByRole("button", { name: "已安装", exact: true }))
        .first()
        .click();
    await center
        .getByRole("list", { name: "已安装的应用", exact: true })
        .getByText("Agent", { exact: true })
        .waitFor();
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page.getByRole("button", { name: "设置", exact: true }).click();
    await settings.getByText("应用", { exact: true }).first().click();
    await settings
        .getByRole("list", { name: "内置", exact: true })
        .getByText("Agent", { exact: true })
        .click();
    await settings
        .getByRole("heading", { name: "共享动作", exact: true })
        .waitFor();
    await settings.getByText("应用包大小", { exact: true }).waitFor();
}
