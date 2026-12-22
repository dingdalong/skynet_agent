import assert from "node:assert/strict";
import { editor, openAgent, waitOrSurfaceError } from "./web-test-support.mjs";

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

    // Pasting over-limit text mid-draft must reject the paste cleanly without truncating existing text.
    const box = editor(page);
    await box.fill("hello world");
    await agentFrame.evaluate(() => {
        const editable = document.querySelector(
            '#agent-message [contenteditable="true"]',
        );
        if (!editable) throw Error("composer editable not found");
        editable.focus();
        const textNode = editable.firstChild;
        if (textNode && textNode.nodeType === Node.TEXT_NODE) {
            const range = document.createRange();
            range.setStart(textNode, 6);
            range.collapse(true);
            const sel = window.getSelection();
            sel?.removeAllRanges();
            sel?.addRange(range);
        }
        const dt = new DataTransfer();
        dt.setData("text/plain", "x".repeat(25_000));
        editable.dispatchEvent(
            new ClipboardEvent("paste", {
                bubbles: true,
                cancelable: true,
                clipboardData: dt,
            }),
        );
    });
    assert.equal(await box.innerText(), "hello world");
    await page
        .frameLocator('iframe[title="Agent"]')
        .getByText(/未粘贴/)
        .first()
        .waitFor();
    await box.fill("");
    const palette = page.getByPlaceholder("搜索应用、分屏或工作区命令…");
    const paletteDialog = page.locator("dialog[data-command-palette]:modal");
    await editor(page).click();
    await page.keyboard.press("Control+k");
    await paletteDialog.waitFor();
    await palette.waitFor();
    await paletteDialog.locator('[role="option"]').first().waitFor();
    // The modal is above the iframe. Clicking its backdrop closes it.
    await page.mouse.click(8, 8);
    await palette.waitFor({ state: "hidden" });

    await editor(page).click();
    await page.keyboard.press("Control+k");
    await page.getByText("与 设置 并排分屏", { exact: true }).click();
    const settings = page.frameLocator('iframe[title="设置"]');
    await waitOrSurfaceError(
        page,
        "settings",
        settings
            .getByRole("heading", { name: "外观与显示", exact: true })
            .waitFor(),
        "并排分屏打开设置",
    );
    const agentToolbar = page.getByRole("toolbar", {
        name: "Agent工具栏",
        exact: true,
    });
    const settingsToolbar = page.getByRole("toolbar", {
        name: "设置工具栏",
        exact: true,
    });
    // Hovering the home icon button shows a top-layer tooltip that never occludes or blocks clicks/scroll to the iframe below.
    await agentToolbar
        .getByRole("button", { name: "返回桌面", exact: true })
        .hover();
    await page
        .locator('[role="tooltip"]')
        .first()
        .waitFor({ state: "visible" });
    const tooltipProbe = await page.evaluate(() => {
        const tip = document.querySelector('[role="tooltip"]');
        const iframe = document.querySelector('iframe[title="Agent"]');
        if (!tip || !iframe) return null;
        const tipRect = tip.getBoundingClientRect();
        const frameRect = iframe.getBoundingClientRect();
        const left = Math.max(tipRect.left, frameRect.left);
        const right = Math.min(tipRect.right, frameRect.right);
        const top = Math.max(tipRect.top, frameRect.top);
        const bottom = Math.min(tipRect.bottom, frameRect.bottom);
        const hitX = left + (right - left) / 2;
        const hitY = top + (bottom - top) / 2;
        const hitStack =
            right > left && bottom > top
                ? document
                      .elementsFromPoint(hitX, hitY)
                      .map((el) =>
                          el === iframe
                              ? "agent-iframe"
                              : el.getAttribute("role") || el.tagName,
                      )
                : [];
        return {
            topLayer: tip.matches(":popover-open"),
            pointerEvents: getComputedStyle(tip).pointerEvents,
            iframeClipPath: getComputedStyle(iframe).clipPath,
            iframeInert: iframe.inert,
            iframePointerEvents: getComputedStyle(iframe).pointerEvents,
            overlaps: right > left && bottom > top,
            hitX,
            hitY,
            hitStack,
        };
    });
    assert(tooltipProbe);
    assert.equal(tooltipProbe.topLayer, true);
    assert.equal(tooltipProbe.pointerEvents, "none");
    assert.equal(tooltipProbe.iframeClipPath, "none");
    assert.equal(tooltipProbe.iframeInert, false);
    assert.equal(tooltipProbe.iframePointerEvents, "auto");
    assert.equal(tooltipProbe.overlaps, true);
    assert.equal(tooltipProbe.hitStack[0], "agent-iframe");

    await agentFrame.evaluate(() => {
        window.__tooltipPassThrough = { clicks: 0, wheels: 0 };
        document.addEventListener(
            "pointerdown",
            () => {
                window.__tooltipPassThrough.clicks += 1;
            },
            { once: true, capture: true },
        );
        document.addEventListener(
            "wheel",
            () => {
                window.__tooltipPassThrough.wheels += 1;
            },
            { once: true, capture: true },
        );
    });
    await page.mouse.move(tooltipProbe.hitX, tooltipProbe.hitY);
    await page.mouse.wheel(0, 24);
    await page.mouse.click(tooltipProbe.hitX, tooltipProbe.hitY);
    const passThrough = await agentFrame.evaluate(
        () => window.__tooltipPassThrough,
    );
    assert.equal(passThrough.wheels, 1);
    assert.equal(passThrough.clicks, 1);
    // Clicking through the tooltip into the inactive Agent pane also activated it.
    await page.waitForFunction(
        () =>
            document.querySelector('[data-pane-toolbar="agent"]')?.dataset
                .activePane === "true",
    );

    // Shell toast (`input: "area"`) leaves the app pane interactive outside its rect and handles its own button click once.
    await page.evaluate(() => {
        window.dispatchEvent(
            new CustomEvent("workspace:error", { detail: "提示层输入检查" }),
        );
    });
    const toast = page.locator("[data-toast-id]").first();
    await toast.waitFor({ state: "visible" });
    const toastState = await page.evaluate(() => {
        const iframe = document.querySelector('iframe[title="Agent"]');
        return iframe
            ? {
                  inert: iframe.inert,
                  pointerEvents: getComputedStyle(iframe).pointerEvents,
              }
            : null;
    });
    assert(toastState);
    assert.equal(toastState.inert, false);
    assert.equal(toastState.pointerEvents, "auto");
    const toastClose = toast.locator("button").first();
    if ((await toastClose.count()) > 0) {
        await toastClose.click();
        await toast.waitFor({ state: "hidden" });
    }

    // Re-activate settings pane before checking toolbar layout and pane switching.
    await settings
        .getByRole("heading", { name: "外观与显示", exact: true })
        .click();
    const toolbarLayout = await page.evaluate(() => {
        const toolbar = document.querySelector('[data-pane-toolbar="agent"]');
        if (!toolbar) return null;
        const slots = Array.from(toolbar.children).filter(
            (el) => el.tagName === "DIV" && !el.hasAttribute("popover"),
        );
        const popovers = Array.from(toolbar.children).filter((el) =>
            el.hasAttribute("popover"),
        );
        return {
            flexWrap: getComputedStyle(toolbar).flexWrap,
            slotGrows: slots.map((el) => getComputedStyle(el).flexGrow),
            popoverGrows: popovers.map((el) => getComputedStyle(el).flexGrow),
        };
    });
    assert(toolbarLayout);
    assert.equal(toolbarLayout.flexWrap, "nowrap");
    assert.equal(toolbarLayout.slotGrows[0], "0");
    assert(toolbarLayout.slotGrows.slice(1).every((grow) => grow === "1"));
    assert(toolbarLayout.popoverGrows.every((grow) => grow !== "1"));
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
    // Toggle in-app reduced motion and verify real computed CSS tokens & animations.
    const reduceSwitch = settings.getByRole("switch", {
        name: "减少动态效果",
        exact: true,
    });
    await reduceSwitch.click();
    await settingsFrame.waitForFunction(
        () => document.documentElement.dataset.reduceMotion === "true",
    );
    const reducedStyles = await settingsFrame.evaluate(() => {
        const rootStyle = getComputedStyle(document.documentElement);
        const themed = document.querySelector("[data-astryx-theme]");
        const themedStyle = themed ? getComputedStyle(themed) : rootStyle;
        const spin = document.createElement("div");
        spin.className = "skynet-spin";
        const scrim = document.createElement("div");
        scrim.className = "skynet-overview-scrim skynet-pane-enter";
        const toast = document.createElement("div");
        toast.setAttribute("data-toast-id", "probe");
        document.body.append(spin, scrim, toast);
        try {
            return {
                rootDurationMedium: rootStyle
                    .getPropertyValue("--duration-medium")
                    .trim(),
                themedDurationMedium: themedStyle
                    .getPropertyValue("--duration-medium")
                    .trim(),
                slowMin: themedStyle
                    .getPropertyValue("--_astryx-pre-tempo-duration-slow-min")
                    .trim(),
                spinDuration: getComputedStyle(spin).animationDuration,
                scrimDuration: getComputedStyle(scrim).animationDuration,
                toastTransition: parseFloat(
                    getComputedStyle(toast).transitionDuration,
                ),
            };
        } finally {
            spin.remove();
            scrim.remove();
            toast.remove();
        }
    });
    assert.equal(reducedStyles.rootDurationMedium, "0s");
    assert.equal(reducedStyles.themedDurationMedium, "0s");
    assert.equal(reducedStyles.slowMin, "3s");
    assert.equal(reducedStyles.spinDuration, "2.4s");
    assert.equal(reducedStyles.scrimDuration, "0s");
    assert(
        reducedStyles.toastTransition > 0 &&
            reducedStyles.toastTransition < 0.001,
        `expected tiny positive toast transition duration, got ${reducedStyles.toastTransition}`,
    );
    await reduceSwitch.click();
    await settingsFrame.waitForFunction(
        () => document.documentElement.dataset.reduceMotion !== "true",
    );
    const restoredMedium = await settingsFrame.evaluate(() =>
        getComputedStyle(
            document.querySelector("[data-astryx-theme]") ??
                document.documentElement,
        )
            .getPropertyValue("--duration-medium")
            .trim(),
    );
    assert.notEqual(restoredMedium, "0s");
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
    await waitOrSurfaceError(
        page,
        "app-center",
        center.getByRole("heading", { name: "探索", exact: true }).waitFor(),
        "打开应用中心探索页",
    );
    assert.equal(
        await center.getByText("此设备仅浏览", { exact: true }).count(),
        0,
        "Web 宿主支持动态安装后不应再提示仅浏览",
    );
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
    // 阶段三b 后所有已登录用户均可见「服务管理」入口（用于「新建应用」立项与管理本人拥有的应用），非管理员不会看到平台服务审批条目。
    assert.equal(
        await center
            .getByRole("button", { name: "服务管理", exact: true })
            .count(),
        1,
    );
    assert(
        await center
            .getByRole("button", { name: "获取", exact: true })
            .isEnabled(),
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
