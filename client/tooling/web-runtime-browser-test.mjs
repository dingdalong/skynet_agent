import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { agentDocument, login, openAgent } from "./web-test-support.mjs";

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
        const document = await agentDocument(history);
        await document.waitForFunction(() =>
            window.__webTestSnapshot?.state?.sessions?.[
                "wire-history-fixture"
            ]?.session.messages.some((message) =>
                message.reasoning?.some(
                    (block) => block.text.length === 1_200_000,
                ),
            ),
        );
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
            .waitFor({ timeout: 30_000 });
        assert(
            Date.now() - started >= 14_000,
            "Agent 运行时截止时间应为 15 秒",
        );
        await timed.getByRole("button", { name: "重新载入界面" }).click();
        await app.getByRole("button", { name: "选择项目" }).waitFor();
        await (
            await agentDocument(timed)
        ).waitForFunction(
            (old) => window.__skynetInitialSnapshot?.generation > old,
            generation,
            { timeout: 10_000 },
        );
    } finally {
        await timed.close();
        await context.unroute(browserRoot + "runtime.js");
        await context.unroute(browserRoot + "manifest.json");
    }
}
