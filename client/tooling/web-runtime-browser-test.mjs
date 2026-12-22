import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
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
            { timeout: TEST_TIMEOUTS.sync },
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
}
