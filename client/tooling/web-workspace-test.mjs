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

    // Agent SessionSidebar constrains nested SideNavItem CSS grid tracks so long titles never overflow horizontally.
    const sidebarConstraint = await agentFrame.evaluate(() => {
        const nav = document.querySelector("[data-agent-sessions-nav]");
        if (!nav) return null;
        const scroller =
            Array.from(nav.querySelectorAll("div")).find((el) => {
                const cs = getComputedStyle(el);
                return cs.overflowY === "auto" || cs.overflowX === "hidden";
            }) ?? nav;
        const group = nav.querySelector('[role="group"]');
        return {
            hasNav: true,
            scrollWidth: scroller.scrollWidth,
            clientWidth: scroller.clientWidth,
            groupGridCols: group
                ? getComputedStyle(group).gridTemplateColumns
                : "none",
        };
    });
    assert(sidebarConstraint?.hasNav, "Agent sidebar nav missing");
    assert(
        sidebarConstraint.scrollWidth <= sidebarConstraint.clientWidth + 1,
        `Agent sidebar overflowed horizontally: ${sidebarConstraint.scrollWidth} > ${sidebarConstraint.clientWidth}`,
    );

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
    // Verify switching appearance between 深色 and 跟随系统 causes 0px vertical shift
    // on BOTH the 外观模式 heading AND the section below it, and InfoPopover opens/closes cleanly.
    const measureAppearanceLayout = () =>
        settingsFrame.evaluate(() => {
            const heading = Array.from(document.querySelectorAll("h2")).find(
                (el) => el.textContent?.trim() === "外观模式",
            );
            const glass = document.querySelector(
                "[data-glass-intensity-section]",
            );
            return {
                headingTop: heading?.getBoundingClientRect().top ?? -1,
                glassTop: glass?.getBoundingClientRect().top ?? -1,
            };
        });
    const layoutBeforeSystem = await measureAppearanceLayout();
    assert(
        layoutBeforeSystem.headingTop > 0 && layoutBeforeSystem.glassTop > 0,
    );
    await settings.getByText("跟随系统", { exact: true }).first().click();
    await settingsFrame.waitForFunction(
        () => document.querySelector("[data-appearance-effective]") !== null,
    );
    const layoutOnSystem = await measureAppearanceLayout();
    assert(
        Math.abs(layoutOnSystem.headingTop - layoutBeforeSystem.headingTop) <=
            0.5,
        `外观模式 heading shifted vertically on 跟随系统: ${layoutBeforeSystem.headingTop} -> ${layoutOnSystem.headingTop}`,
    );
    assert(
        Math.abs(layoutOnSystem.glassTop - layoutBeforeSystem.glassTop) <= 0.5,
        `液态玻璃 section shifted vertically on 跟随系统: ${layoutBeforeSystem.glassTop} -> ${layoutOnSystem.glassTop}`,
    );
    await settings
        .getByRole("button", { name: "液态玻璃说明", exact: true })
        .click();
    await settingsFrame.waitForFunction(
        () =>
            document.querySelector(
                '[role="dialog"][aria-label="液态玻璃说明"] [data-info-popover-content="true"]',
            ) !== null,
    );
    await page.keyboard.press("Escape");
    await settingsFrame.waitForFunction(
        () =>
            document.querySelector(
                '[role="dialog"][aria-label="液态玻璃说明"]',
            ) === null,
    );
    await settings.getByText("深色", { exact: true }).first().click();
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

    // Verify Liquid Glass slider saves on commit, syncs BOTH host AND sub-app iframe CSS vars
    // across 35 -> 100 -> 0 -> reload -> 35, and resets cleanly to default 35.
    const glassSlider = settings.getByRole("slider", {
        name: "液态玻璃质感",
        exact: true,
    });
    await glassSlider.waitFor();
    assert.equal(await glassSlider.getAttribute("aria-valuenow"), "35");
    await settingsFrame.waitForFunction(
        () =>
            document.documentElement.dataset.glassIntensity === "35" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim() === "28px" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-menu-blur")
                .trim() === "36px" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-popover-alpha-dark")
                .trim() === "82%",
    );
    await glassSlider.focus();
    await page.keyboard.press("End");
    await settingsFrame.waitForFunction(
        () =>
            document
                .querySelector('[data-glass-intensity-section] [role="slider"]')
                ?.getAttribute("aria-valuenow") === "100" &&
            document.documentElement.dataset.glassIntensity === "100" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim() === "40px" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-menu-blur")
                .trim() === "46px" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-popover-alpha-dark")
                .trim() === "92%",
    );
    await page.waitForFunction(
        () =>
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-menu-blur")
                .trim() === "46px",
    );
    await page.keyboard.press("Home");
    await settingsFrame.waitForFunction(
        () =>
            document
                .querySelector('[data-glass-intensity-section] [role="slider"]')
                ?.getAttribute("aria-valuenow") === "0" &&
            document.documentElement.dataset.glassIntensity === "0" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim() === "18px" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-menu-blur")
                .trim() === "22px" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-popover-alpha-dark")
                .trim() === "76%",
    );
    await page.waitForFunction(
        () =>
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-menu-blur")
                .trim() === "22px",
    );
    await page.keyboard.press("End");
    await settingsFrame.waitForFunction(
        () =>
            document
                .querySelector('[data-glass-intensity-section] [role="slider"]')
                ?.getAttribute("aria-valuenow") === "100" &&
            document.documentElement.dataset.glassIntensity === "100" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim() === "40px",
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
    await reopened.waitForFunction(
        () =>
            document
                .querySelector('[data-glass-intensity-section] [role="slider"]')
                ?.getAttribute("aria-valuenow") === "100" &&
            document.documentElement.dataset.glassIntensity === "100" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim() === "40px",
    );
    await settings
        .getByRole("button", { name: "恢复默认", exact: true })
        .click();
    await reopened.waitForFunction(
        () =>
            document
                .querySelector('[data-glass-intensity-section] [role="slider"]')
                ?.getAttribute("aria-valuenow") === "35" &&
            document.documentElement.dataset.glassIntensity === "35" &&
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim() === "28px",
    );
    await page.waitForFunction(
        () =>
            getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-menu-blur")
                .trim() === "36px",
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

    // Real Chromium pointer + keyboard Dock interaction regression suite:
    // drag-out, Escape cancel while focused on BODY, release outside viewport,
    // first/middle/last insertion, internal reorder, Alt+Arrow focus restore,
    // zero button overlap / glass overflow during expansion, and Escape non-conflict.
    const dockOrder = () =>
        page.evaluate(() =>
            Array.from(
                document.querySelectorAll(
                    '[data-drop-area="dock"] [data-launcher]',
                ),
                (el) => el.getAttribute("data-launcher"),
            ),
        );
    const desktopOrder = () =>
        page.evaluate(() =>
            Array.from(
                document.querySelectorAll(
                    '[data-drop-area="desktop"] [data-launcher]',
                ),
                (el) => el.getAttribute("data-launcher"),
            ),
        );
    const centerOf = async (selector) => {
        const box = await page.locator(selector).first().boundingBox();
        assert(box, `expected bounding box for ${selector}`);
        return {
            x: box.x + box.width / 2,
            y: box.y + box.height / 2,
            box,
        };
    };

    await page.locator('[data-launcher="settings"]').first().waitFor();
    const initialDock = await dockOrder();
    if (initialDock.includes("settings")) {
        // Real mouse drag-out: Dock 'settings' -> Desktop so desktop->Dock tests have a desktop icon
        const settingsInDock = await centerOf(
            '[data-drop-area="dock"] [data-launcher="settings"] [data-launcher-button]',
        );
        const desktopBox = await centerOf('[data-drop-area="desktop"]');
        await page.mouse.move(settingsInDock.x, settingsInDock.y);
        await page.mouse.down();
        await page.mouse.move(settingsInDock.x, settingsInDock.y - 24, {
            steps: 4,
        });
        await page.mouse.move(desktopBox.x, desktopBox.box.y + 120, {
            steps: 10,
        });
        await page.mouse.up();
        await page.waitForFunction(
            () =>
                document.querySelector(
                    '[data-drop-area="desktop"] [data-launcher="settings"]',
                ) !== null,
        );
        await page.waitForTimeout(380);
    } else if (initialDock.length < 2) {
        // Empty Dock (0 -> 1 -> 2): real mouse drag 'agent' and 'app-center' from Desktop into Dock
        const dockDropBox = await centerOf('[data-drop-area="dock"]');
        for (const appId of ["agent", "app-center"]) {
            if ((await dockOrder()).includes(appId)) continue;
            const src = await centerOf(
                `[data-drop-area="desktop"] [data-launcher="${appId}"] [data-launcher-button]`,
            );
            await page.mouse.move(src.x, src.y);
            await page.mouse.down();
            await page.mouse.move(src.x, src.y + 24, { steps: 4 });
            await page.mouse.move(dockDropBox.x + 20, dockDropBox.y, {
                steps: 10,
            });
            await page.mouse.up();
            await page.waitForFunction(
                (id) =>
                    document.querySelector(
                        `[data-drop-area="dock"] [data-launcher="${id}"]`,
                    ) !== null,
                appId,
            );
            await page.waitForTimeout(360);
        }
    }
    assert.deepEqual(await dockOrder(), ["agent", "app-center"]);
    assert((await desktopOrder()).includes("settings"));

    // 1b. Pre-threshold (<8px) mouse press + Escape cancel must suppress the subsequent click (no 'open'),
    //     while subsequent keyboard activation and normal single-click still open cleanly.
    const settingsPreEsc = await centerOf(
        '[data-drop-area="desktop"] [data-launcher="settings"] [data-launcher-button]',
    );
    await page.mouse.move(settingsPreEsc.x, settingsPreEsc.y);
    await page.mouse.down();
    await page.mouse.move(settingsPreEsc.x + 3, settingsPreEsc.y + 2);
    await page.keyboard.press("Escape");
    await page.mouse.up();
    await page.waitForTimeout(240);
    assert.equal(
        await page.locator('iframe[title="设置"]').isVisible(),
        false,
        "pre-threshold Escape cancel must not open the launcher on mouseup",
    );
    assert(
        await page
            .locator('[data-drop-area="desktop"] [data-launcher="settings"]')
            .isVisible(),
        "desktop should stay visible after pre-threshold Escape cancel",
    );

    // Pre-threshold Escape + release outside button -> next normal click still opens cleanly
    await page.mouse.move(settingsPreEsc.x, settingsPreEsc.y);
    await page.mouse.down();
    await page.keyboard.press("Escape");
    await page.mouse.move(settingsPreEsc.x + 120, settingsPreEsc.y + 120);
    await page.mouse.up();
    await page.waitForTimeout(120);
    await page.mouse.click(settingsPreEsc.x, settingsPreEsc.y);
    await page.locator('iframe[title="设置"]').waitFor({ state: "visible" });
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page
        .locator('[data-drop-area="desktop"] [data-launcher="settings"]')
        .waitFor();

    // Keyboard activation (Enter) still opens cleanly
    await page
        .locator(
            '[data-drop-area="desktop"] [data-launcher="settings"] [data-launcher-button]',
        )
        .focus();
    await page.keyboard.press("Enter");
    await page.locator('iframe[title="设置"]').waitFor({ state: "visible" });
    await page.getByRole("button", { name: "返回桌面", exact: true }).click();
    await page
        .locator('[data-drop-area="desktop"] [data-launcher="settings"]')
        .waitFor();

    // 1c. Real mouse drag-in aimed near an existing Dock icon's center (and sliding across it)
    //     must smoothly animate Dock width across multiple intermediate frames (never instant-snap 164->236).
    const settingsDragSmooth = await centerOf(
        '[data-drop-area="desktop"] [data-launcher="settings"] [data-launcher-button]',
    );
    const agentInDock2 = await centerOf(
        '[data-drop-area="dock"] [data-launcher="agent"] [data-launcher-button]',
    );
    const appCenterInDock2 = await centerOf(
        '[data-drop-area="dock"] [data-launcher="app-center"] [data-launcher-button]',
    );
    const baseDockW = (await centerOf('[data-drop-area="dock"]')).box.width;
    await page.mouse.move(settingsDragSmooth.x, settingsDragSmooth.y);
    await page.mouse.down();
    await page.mouse.move(settingsDragSmooth.x, settingsDragSmooth.y + 24, {
        steps: 4,
    });
    await page.evaluate(() => {
        const samples = [];
        let stop = false;
        window.__dockDragInSamples = samples;
        window.__stopDockDragInSamples = () => {
            stop = true;
        };
        const tick = () => {
            const dock = document.querySelector('[data-drop-area="dock"]');
            if (dock) {
                samples.push({
                    t: performance.now(),
                    w: +dock.getBoundingClientRect().width.toFixed(2),
                });
            }
            if (!stop) requestAnimationFrame(tick);
        };
        requestAnimationFrame(tick);
    });
    // Aim 6px left of Agent's center (the former ±15px ping-pong zone), pause 50ms, then slide diagonally past Agent!
    await page.mouse.move(agentInDock2.x - 6, agentInDock2.y, { steps: 6 });
    await page.waitForTimeout(55);
    await page.mouse.move(appCenterInDock2.x + 8, appCenterInDock2.y, {
        steps: 6,
    });
    await page.waitForTimeout(360);
    await page.keyboard.press("Escape");
    await page.mouse.up();
    await page.waitForTimeout(380);
    const dragInWidths = await page.evaluate(() => {
        window.__stopDockDragInSamples?.();
        return (window.__dockDragInSamples ?? []).map((s) => s.w);
    });
    const maxObservedW = Math.max(...dragInWidths);
    const intermediateDragWidths = dragInWidths.filter(
        (w) => w > baseDockW + 3 && w < baseDockW + 69,
    );
    assert(
        maxObservedW > baseDockW + 65,
        `expected Dock to expand during drag-in (base=${baseDockW}, max=${maxObservedW})`,
    );
    assert(
        intermediateDragWidths.length >= 4,
        `expected smooth multi-frame Dock expansion on drag-in near icon center & diagonal sweep, got ${intermediateDragWidths.length} intermediate frames: ${JSON.stringify(dragInWidths.slice(0, 30))}`,
    );

    // 2. Real mouse drag Desktop 'settings' into Dock -> press Escape while mouse held down (focus on BODY!) -> release mouse -> ZERO layout commit!
    const settingsOnDesktop = await centerOf(
        '[data-drop-area="desktop"] [data-launcher="settings"] [data-launcher-button]',
    );
    const dockTarget = await centerOf('[data-drop-area="dock"]');
    await page.mouse.move(settingsOnDesktop.x, settingsOnDesktop.y);
    await page.mouse.down();
    await page.mouse.move(settingsOnDesktop.x, settingsOnDesktop.y + 24, {
        steps: 4,
    });
    await page.mouse.move(dockTarget.x + 40, dockTarget.y, { steps: 10 });
    await page.locator("[data-drag-preview]").waitFor({ state: "visible" });
    await page.evaluate(() => {
        if (
            document.activeElement &&
            document.activeElement !== document.body
        ) {
            document.activeElement.blur();
        }
    });
    assert.equal(
        await page.evaluate(() => document.activeElement?.tagName),
        "BODY",
    );
    await page.keyboard.press("Escape");
    await page.locator("[data-drag-preview]").waitFor({ state: "hidden" });
    await page.waitForTimeout(160);
    // Still holding mouse button above Dock, now release -> must NOT dock!
    await page.mouse.up();
    await page.waitForTimeout(380);
    assert.deepEqual(await dockOrder(), ["agent", "app-center"]);
    assert((await desktopOrder()).includes("settings"));

    // 3. Release outside viewport cancels cleanly without committing
    const settingsDesktop2 = await centerOf(
        '[data-drop-area="desktop"] [data-launcher="settings"] [data-launcher-button]',
    );
    await page.mouse.move(settingsDesktop2.x, settingsDesktop2.y);
    await page.mouse.down();
    await page.mouse.move(settingsDesktop2.x, settingsDesktop2.y + 24, {
        steps: 4,
    });
    await page.mouse.move(dockTarget.x, dockTarget.y, { steps: 8 });
    await page.locator("[data-drag-preview]").waitFor({ state: "visible" });
    await page.mouse.move(-20, -20, { steps: 6 });
    await page.mouse.up();
    await page.locator("[data-drag-preview]").waitFor({ state: "hidden" });
    await page.waitForTimeout(380);
    assert.deepEqual(await dockOrder(), ["agent", "app-center"]);

    // 4. Keyboard Alt+ArrowDown (dock 'settings') with focus preservation + zero overlap & zero glass overflow across ALL visible buttons
    const settingsBtnDesktop = page
        .locator(
            '[data-drop-area="desktop"] [data-launcher="settings"] [data-launcher-button]',
        )
        .first();
    await settingsBtnDesktop.focus();
    const keyboardExpandBounds = await page.evaluate(async () => {
        const samples = [];
        const t0 = performance.now();
        const active = document.activeElement;
        active.dispatchEvent(
            new KeyboardEvent("keydown", {
                key: "ArrowDown",
                altKey: true,
                bubbles: true,
                cancelable: true,
            }),
        );
        await new Promise((resolve) => {
            const tick = () => {
                const dock = document.querySelector('[data-drop-area="dock"]');
                if (dock) {
                    const dr = dock.getBoundingClientRect();
                    const btns = Array.from(
                        dock.querySelectorAll("[data-launcher-button]"),
                    )
                        .map((el) => ({
                            r: el.getBoundingClientRect(),
                            op: parseFloat(getComputedStyle(el).opacity),
                        }))
                        .filter((b) => b.r.width > 0.2 && b.op > 0.01)
                        .sort((a, b) => a.r.left - b.r.left);
                    let overlap = 0;
                    let overflow = 0;
                    for (let i = 0; i < btns.length; i++) {
                        overflow = Math.max(
                            overflow,
                            dr.left - btns[i].r.left,
                            btns[i].r.right - dr.right,
                        );
                        if (i > 0) {
                            overlap = Math.max(
                                overlap,
                                btns[i - 1].r.right - btns[i].r.left,
                            );
                        }
                    }
                    samples.push({ overlap, overflow });
                }
                if (performance.now() - t0 < 380) requestAnimationFrame(tick);
                else resolve();
            };
            requestAnimationFrame(tick);
        });
        return {
            maxOverlap: Math.max(0, ...samples.map((s) => s.overlap)),
            maxOverflow: Math.max(0, ...samples.map((s) => s.overflow)),
            focusedLauncher:
                document.activeElement
                    ?.closest("[data-launcher]")
                    ?.getAttribute("data-launcher") ?? null,
        };
    });
    assert(
        keyboardExpandBounds.maxOverlap <= 0.5,
        `expected <=0.5pt overlap during Dock expand, got ${keyboardExpandBounds.maxOverlap}`,
    );
    assert(
        keyboardExpandBounds.maxOverflow <= 0.5,
        `expected <=0.5pt glass overflow during Dock expand, got ${keyboardExpandBounds.maxOverflow}`,
    );
    assert.equal(keyboardExpandBounds.focusedLauncher, "settings");
    assert.deepEqual(await dockOrder(), ["agent", "app-center", "settings"]);

    // 5. Real mouse internal Dock reorder (settings -> first slot, then drag-out back -> desktop)
    const settingsDockRe = await centerOf(
        '[data-drop-area="dock"] [data-launcher="settings"] [data-launcher-button]',
    );
    const agentDockRe = await centerOf(
        '[data-drop-area="dock"] [data-launcher="agent"] [data-launcher-button]',
    );
    await page.mouse.move(settingsDockRe.x, settingsDockRe.y);
    await page.mouse.down();
    await page.mouse.move(agentDockRe.x - 16, agentDockRe.y, { steps: 10 });
    await page.mouse.up();
    await page.waitForTimeout(380);
    assert.deepEqual(await dockOrder(), ["settings", "agent", "app-center"]);

    const desktopDropBox = await centerOf('[data-drop-area="desktop"]');
    const settingsDragOut = await centerOf(
        '[data-drop-area="dock"] [data-launcher="settings"] [data-launcher-button]',
    );
    await page.mouse.move(settingsDragOut.x, settingsDragOut.y);
    await page.mouse.down();
    await page.mouse.move(settingsDragOut.x, settingsDragOut.y - 24, {
        steps: 4,
    });
    await page.mouse.move(desktopDropBox.x, desktopDropBox.box.y + 120, {
        steps: 10,
    });
    await page.mouse.up();
    await page.waitForTimeout(380);
    assert.deepEqual(await dockOrder(), ["agent", "app-center"]);
    assert((await desktopOrder()).includes("settings"));

    // 6. Escape non-conflict: when NOT dragging, Command Palette still closes on Escape cleanly
    await page.keyboard.press("Control+k");
    await paletteDialog.waitFor();
    await page.keyboard.press("Escape");
    await palette.waitFor({ state: "hidden" });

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
