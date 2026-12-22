import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
    RECOVERABLE_SURFACE_TIMEOUT_TITLE,
    TEST_TIMEOUTS,
    agentDocument,
    login,
    openAgent,
    waitAppSnapshot,
    waitOrSurfaceError,
} from "./web-test-support.mjs";

// The deliberately timed-out page is not watched; its runtime failure is the assertion.
export async function verifyReleaseLimits(context, url, origin, watch) {
    const history = await context.newPage();
    const unwatch = watch(history);
    try {
        await login(
            history,
            url,
            "fragment-history",
            "native-fixture-password",
        );
        const app = await openAgent(history);
        await app.getByText("大消息验收", { exact: true }).first().click();
        await waitAppSnapshot(
            history,
            "Agent",
            (snapshot) =>
                snapshot?.state?.sessions?.[
                    "wire-history-fixture"
                ]?.session.messages.some((message) =>
                    message.reasoning?.some(
                        (block) => block.text.length === 180_000,
                    ),
                ),
            "大消息历史（180KB 思考块）送达快照",
            { appId: "agent", timeout: TEST_TIMEOUTS.sync },
        );
        const document = await agentDocument(history);
        // The blocked fetch below reports a CSP violation by design.
        unwatch();
        assert.equal(
            await document.evaluate(async () => {
                try {
                    await fetch("/host-version.json");
                    return "allowed";
                } catch {
                    return "blocked";
                }
            }),
            "blocked",
        );
    } finally {
        await history.close();
        await context.clearCookies();
    }

    // The probe supplies an isolated, correctly hashed fixture, never a runtime branch.
    const root = url + "/builtins/agent.skapp/";
    const browserRoot = origin + "/builtins/agent.skapp/";
    const original = await fetch(root + "runtime.js").then((response) =>
        response.text(),
    );
    const runtime =
        original +
        `
        (() => {
            const app = globalThis.SkynetApp;
            globalThis.SkynetApp = {...app,reduce(state,command) {
                if (command.type === "project.select") for (;;) {}
                return app.reduce(state,command);
            }};
        })();
    `;
    const manifest = await fetch(root + "manifest.json").then((response) =>
        response.json(),
    );
    manifest.files["runtime.js"] = createHash("sha256")
        .update(runtime)
        .digest("hex");
    await context.route(browserRoot + "runtime.js", (route) =>
        route.fulfill({ body: runtime, contentType: "text/javascript" }),
    );
    await context.route(browserRoot + "manifest.json", (route) =>
        route.fulfill({ json: manifest }),
    );
    const timed = await context.newPage();
    try {
        await login(timed, url, "timeout-fixture", "native-fixture-password");
        const app = await openAgent(timed);
        const document = await agentDocument(timed);
        const generation = await document.evaluate(
            () => window.__skynetInitialSnapshot.generation,
        );
        await app.getByRole("button", { name: "选择项目" }).click();
        await app.getByRole("menuitem", { name: "原生验收项目" }).click();
        // Agent's frame limit exceeds 1 MiB, so it gets the native 15-second deadline.
        const started = Date.now();
        await timed
            .getByText("业务运行超时", { exact: true })
            .first()
            .waitFor({ timeout: TEST_TIMEOUTS.sync });
        assert(
            Date.now() - started >= 14_000,
            "Agent 运行时截止时间应为 15 秒",
        );

        // 1) 不可恢复宿主错误应触发当前应用槽位在 2 秒内速断；
        const fastFailStart = Date.now();
        await assert.rejects(
            () =>
                waitOrSurfaceError(
                    timed,
                    "agent",
                    new Promise(() => {}),
                    "Agent 业务超时速断验证",
                    { timeout: TEST_TIMEOUTS.ui },
                ),
            /应用槽位 agent 出现不可恢复宿主错误「业务运行超时」/,
        );
        assert(
            Date.now() - fastFailStart < 2_000,
            `不可恢复宿主错误应在 2 秒内速断，实际耗时 ${Date.now() - fastFailStart}ms`,
        );

        // 2) 分屏另一侧出错不得误伤当前应用槽位：保持 Agent 报错态，并排打开设置应正常通过。
        await timed.locator('[data-app-slot="agent"]').click();
        await timed.keyboard.press("Control+k");
        await timed.getByText("与 设置 并排分屏", { exact: true }).click();
        const settings = timed.frameLocator('iframe[title="设置"]');
        await waitOrSurfaceError(
            timed,
            "settings",
            settings
                .getByRole("heading", { name: "外观与显示", exact: true })
                .waitFor(),
            "分屏设置页不受 Agent 槽位错误影响",
        );

        const reloadBtn = timed
            .locator('[data-app-slot="agent"]')
            .getByRole("button", { name: "重新载入界面" });
        await reloadBtn.click();
        await reloadBtn.waitFor({ state: "hidden", timeout: TEST_TIMEOUTS.ui });
        await waitOrSurfaceError(
            timed,
            "agent",
            app.getByRole("button", { name: "选择项目" }).waitFor(),
            "Agent 重载后恢复选择项目",
        );
        await (
            await agentDocument(timed)
        ).waitForFunction(
            (old) => window.__skynetInitialSnapshot?.generation > old,
            generation,
            { timeout: TEST_TIMEOUTS.ui },
        );
    } finally {
        await timed.close();
        await context.clearCookies();
        await context.unroute(browserRoot + "runtime.js");
        await context.unroute(browserRoot + "manifest.json");
    }

    // 真实 Chromium 验证 Web AppSurface 首屏 20s 超时与放行入口 JS 后的迟到自动恢复：
    // 严格在登录完成（内置资源校验结束）后才注册路由，且仅暂扣首个 resourceType === "script" 请求。
    const settingsAssetPattern =
        origin + "/builtins/settings.skapp/ui/assets/*.js";
    let heldRoute = null;
    let routeHandled = false;
    let resolveHeld;
    const heldReady = new Promise((resolve) => {
        resolveHeld = resolve;
    });
    const releaseHeldRoute = async () => {
        if (!heldRoute) return;
        const route = heldRoute;
        heldRoute = null;
        await route.continue().catch(() => {});
    };
    const firstRenderPage = await context.newPage();
    try {
        await login(
            firstRenderPage,
            url,
            "first-render-timeout",
            "native-fixture-password",
        );
        await context.route(settingsAssetPattern, async (route) => {
            if (!routeHandled && route.request().resourceType() === "script") {
                routeHandled = true;
                heldRoute = route;
                resolveHeld();
                return;
            }
            await route.continue();
        });

        await firstRenderPage
            .getByRole("button", { name: "设置", exact: true })
            .first()
            .click();
        const started = Date.now();
        let heldTimer;
        try {
            await Promise.race([
                heldReady,
                new Promise((_, reject) => {
                    heldTimer = setTimeout(
                        () => reject(Error("未拦截到设置应用入口 script 请求")),
                        TEST_TIMEOUTS.ui,
                    );
                }),
            ]);
        } finally {
            clearTimeout(heldTimer);
        }

        const settingsSlot = firstRenderPage.locator(
            '[data-app-slot="settings"]',
        );
        const timeoutPrompt = settingsSlot.getByText(
            RECOVERABLE_SURFACE_TIMEOUT_TITLE,
            { exact: true },
        );
        const settingsHeading = firstRenderPage
            .frameLocator('iframe[title="设置"]')
            .getByRole("heading", { name: "外观与显示", exact: true });

        let waitSettled = false;
        let waitError = null;
        const recoveryWait = waitOrSurfaceError(
            firstRenderPage,
            "settings",
            settingsHeading.waitFor({ timeout: TEST_TIMEOUTS.sync }),
            "设置页 20s 首屏超时后迟到自动恢复",
            { timeout: TEST_TIMEOUTS.sync },
        ).then(
            () => {
                waitSettled = true;
            },
            (error) => {
                waitSettled = true;
                waitError = error;
            },
        );

        // 1) 负向观测窗口：越过旧 10s 阈值满 11s 时不得提前报首屏超时。
        const waitTo11s = Math.max(0, 11_000 - (Date.now() - started));
        if (waitTo11s > 0) {
            await new Promise((resolve) => setTimeout(resolve, waitTo11s));
        }
        assert.equal(
            await timeoutPrompt.count(),
            0,
            "满 11s 时不应触发 20s 首屏超时提示",
        );
        assert.equal(waitSettled, false, "11s 时等待器不应提前结束");

        // 2) 业务首屏超时固定为 20s（不乘测试倍率）：出现提示时耗时须 >= 19s，且 waitOrSurfaceError 不得误速断。
        await timeoutPrompt.waitFor({ timeout: TEST_TIMEOUTS.ui });
        const timeoutElapsed = Date.now() - started;
        assert(
            timeoutElapsed >= 19_000,
            `Web 首屏超时不应早于 19s，实际耗时 ${timeoutElapsed}ms`,
        );
        // 负向观测窗口：跨过至少一个 waitOrSurfaceError 轮询周期，确认可恢复首屏超时不会触发速断。
        await new Promise((resolve) => setTimeout(resolve, 350));
        assert.equal(
            waitSettled,
            false,
            `可恢复首屏超时不应触发速断：${waitError}`,
        );

        // 3) 放行暂扣的入口 JS，验证迟到 view.ready 自动清错并解除 iframe inert / 恢复显示。
        await releaseHeldRoute();
        await recoveryWait;
        if (waitError) throw waitError;
        await timeoutPrompt.waitFor({
            state: "hidden",
            timeout: TEST_TIMEOUTS.ui,
        });
        await firstRenderPage.waitForFunction(
            () => {
                const frame = document.querySelector('iframe[title="设置"]');
                return (
                    frame instanceof HTMLIFrameElement &&
                    !frame.inert &&
                    frame.style.opacity === "1" &&
                    frame.style.pointerEvents === "auto"
                );
            },
            null,
            { timeout: TEST_TIMEOUTS.ui },
        );
        await settingsHeading.waitFor({
            state: "visible",
            timeout: TEST_TIMEOUTS.ui,
        });
    } finally {
        await releaseHeldRoute();
        await context.unroute(settingsAssetPattern).catch(() => {});
        await firstRenderPage.close();
        await context.clearCookies();
    }
}
