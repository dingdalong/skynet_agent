import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { get } from "node:http";
import { fixtureGateway } from "./fixture-gateway.mjs";
import { verifyReleaseLimits } from "./web-runtime-browser-test.mjs";
import { verifyWorkspace } from "./web-workspace-test.mjs";
import {
    agentDocument,
    browserTest,
    editor,
    frame,
    launcher,
    login,
    logout,
    openAgent,
    sendAgent,
} from "./web-test-support.mjs";

const gateway = await fixtureGateway({
    port: Number(process.env.SKYNET_WEB_GATEWAY_PORT),
    persistChats: true,
});
try {
    await browserTest(async ({ url, artifacts, context, page, browser }) => {
        const errors = [];
        // Every page that should stay healthy reports its frames' errors here.
        const watch = (target) => {
            const failed = (error) => errors.push(error.message);
            const logged = (m) => {
                if (m.type() === "error") errors.push(m.text());
            };
            target.on("pageerror", failed);
            target.on("console", logged);
            return () => {
                target.off("pageerror", failed);
                target.off("console", logged);
            };
        };
        watch(page);
        try {
            const refused = await fetch(url + "/agent", {
                headers: { origin: "http://localhost:1" },
            });
            assert.equal(refused.status, 403);
            const badHost = await new Promise((resolve, reject) =>
                get(
                    url + "/",
                    { headers: { Host: "example.invalid" } },
                    (response) => {
                        response.resume();
                        resolve(response.statusCode);
                    },
                ).once("error", reject),
            );
            assert.equal(badHost, 403);
            const username = "native-agent";
            await login(page, url, username, "native-fixture-password");
            assert.equal(await page.locator("#gateway-url").count(), 0);
            const app = await openAgent(page);
            await app.getByRole("button", { name: "选择项目" }).click();
            await app.getByRole("menuitem", { name: "原生验收项目" }).click();
            await sendAgent(page, "Web 流式验收");
            await app.getByText("binary✓", { exact: false }).first().waitFor();
            const agentLogin = gateway.requests.find(
                (request) => request.agentTicket,
            );
            assert(agentLogin);
            const before = await (
                await agentDocument(page)
            ).evaluate(() => window.__skynetPresentationId);
            await (
                await agentDocument(page)
            ).evaluate(() => setTimeout(() => location.reload(), 0));
            await editor(page).waitFor();
            await (
                await agentDocument(page)
            ).waitForFunction(
                (id) =>
                    window.__skynetPresentationId &&
                    window.__skynetPresentationId !== id,
                before,
            );
            assert.deepEqual(
                gateway.requests
                    .filter((request) => request.agentTicket)
                    .map((request) => request.connectionId),
                [agentLogin.connectionId],
            );
            await frame(page)
                .getByText("binary✓", { exact: false })
                .first()
                .waitFor();
            await page.screenshot({ path: artifacts + "/agent.png" });

            await page.reload();
            await launcher(page).waitFor();
            await openAgent(page);
            await (
                await agentDocument(page)
            ).waitForFunction(
                () => !!window.__webTestSnapshot?.state?.sessions?.session,
            );
            assert(gateway.requests.some((request) => request.resumed));
            assert.equal(
                gateway.requests.filter(
                    (request) => request.name === "AgentChatReq",
                ).length,
                1,
            );
            assert.equal(
                gateway.requests.filter((request) => request.agentTicket)
                    .length,
                2,
            );

            const other = await context.newPage();
            watch(other);
            await other.goto(url);
            await other
                .getByText("已在其他标签页打开", { exact: true })
                .waitFor();
            await page.close();
            await other
                .getByRole("button", { name: "重试", exact: true })
                .click();
            await other
                .getByRole("button", { name: "登录", exact: true })
                .waitFor();
            await login(other, url, username, "native-fixture-password");

            gateway.expireSessions();
            await other.reload();
            await other
                .getByRole("button", { name: "登录", exact: true })
                .waitFor();
            assert.equal(
                await other.evaluate(() =>
                    sessionStorage.getItem("skynet-host.resume"),
                ),
                null,
            );
            await login(other, url, username, "native-fixture-password");
            await verifyWorkspace(other);
            await logout(other, username);
            assert.equal(
                await other.evaluate(() =>
                    sessionStorage.getItem("skynet-host.resume"),
                ),
                null,
            );
            await other.reload();
            await other
                .getByRole("button", { name: "登录", exact: true })
                .waitFor();
            await other.close();
            await verifyReleaseLimits(context, url, watch);
            console.log(
                "Chromium fixture integration passed",
                browser.version(),
            );
            assert.deepEqual(errors, []);
        } finally {
            await writeFile(
                artifacts + "/browser-console.log",
                errors.join("\n") + "\n",
            );
        }
    });
} finally {
    await gateway.close();
}
