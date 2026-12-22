import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import {
    TEST_TIMEOUTS,
    agentDocument,
    browserTest,
    editor,
    frame,
    launcher,
    login,
    logout,
    openAgent,
    sendAgent,
    waitAppSnapshot,
    waitOrSurfaceError,
} from "./web-test-support.mjs";

const { SKYNET_TEST_USERNAME: username, SKYNET_TEST_PASSWORD: password } =
    process.env;
if (!username || !password) throw Error("缺少真实 Web 验收账号");
await browserTest(async ({ url, artifacts, browser, page }) => {
    const evidence = await fetch(url + "/host-version.json").then((r) =>
        r.json(),
    );
    await login(page, url, username, password);
    const app = await openAgent(page);
    const version = await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) => snapshot?.about?.gatewayVersion,
            "读取 Gateway 版本",
        ),
        "读取 Gateway 版本",
    );
    console.log(
        "Web",
        evidence.version + "+" + evidence.build,
        "Gateway",
        version,
        "Chromium",
        browser.version(),
    );

    const marker = "web-accept-" + randomUUID().slice(0, 8);
    await app.getByRole("button", { name: "选择项目", exact: true }).click();
    await app.getByRole("menuitem", { name: /新建项目/ }).click();
    await app.getByRole("textbox", { name: "项目名称" }).fill(marker);
    await app.getByRole("button", { name: "创建项目", exact: true }).click();
    await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) =>
                snapshot?.state?.projects?.some(
                    (project) =>
                        !project.removed && project.cloud_project === marker,
                ),
            "新建云端项目入库",
        ),
        "新建云端项目入库",
    );
    const choose = app.getByRole("button", { name: "选择项目", exact: true });
    if (await choose.isVisible()) {
        await choose.click();
        await app.getByRole("menuitem", { name: marker, exact: true }).click();
    }
    const file = marker + ".txt";
    await sendAgent(
        page,
        "在当前云端项目创建 " +
            file +
            "，只写入 " +
            marker +
            "，然后实际用工具读回并验证。验证后删除这个验收文件，不修改其他文件。",
    );
    const sessionId = await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) => {
                const sessions = Object.values(snapshot?.state?.sessions ?? {});
                const session = sessions.find(({ session }) => {
                    const messages = session.messages;
                    const own = messages.findIndex(
                        (message) =>
                            message.role === 1 &&
                            message.content.includes(marker),
                    );
                    if (own < 0 || session.run_id) return false;
                    const reply = messages
                        .slice(own + 1)
                        .findLast((message) => message.role === 2);
                    const tools = reply?.tool_calls ?? [];
                    return (
                        reply?.status === 2 &&
                        tools.some(
                            (tool) =>
                                tool.status === "completed" &&
                                tool.output.includes(marker),
                        ) &&
                        tools.some(
                            (tool) =>
                                tool.status === "completed" &&
                                (tool.arguments.includes(marker) ||
                                    tool.changed_files?.some((f) =>
                                        f.includes(marker),
                                    )),
                        )
                    );
                });
                return session?.session.id;
            },
            "真实模型完成文件创建与验证",
            { timeout: TEST_TIMEOUTS.liveModel },
        ),
        "真实模型完成文件创建与验证",
    );
    await app.getByText(marker, { exact: false }).first().waitFor();
    await page.screenshot({ path: artifacts + "/live-agent.png" });
    const document = await agentDocument(page);
    const presentation = await document.evaluate(
        () => window.__skynetPresentationId,
    );
    await document.evaluate(() => {
        // 异步触发 iframe 自重载，确保 evaluate 在导航前正常返回。
        setTimeout(() => location.reload(), 0);
    });
    await waitOrSurfaceError(
        page,
        "agent",
        editor(page).waitFor(),
        "Agent 自重载后恢复输入框",
    );
    await (
        await agentDocument(page)
    ).waitForFunction(
        (id) =>
            window.__skynetPresentationId &&
            window.__skynetPresentationId !== id,
        presentation,
    );
    await frame(page).getByText(marker, { exact: false }).first().waitFor();

    await page.reload();
    await launcher(page).waitFor();
    await openAgent(page);
    await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) => !!snapshot?.state?.sessions?.[sessionId],
            "整页刷新后恢复会话记录",
        ),
        "整页刷新后恢复会话记录",
    );
    const storageAfterReload = await page.evaluate(() => ({
        session: sessionStorage.getItem("skynet-host.resume"),
        local: localStorage.getItem("skynet-host.resume"),
        cookie: document.cookie,
    }));
    assert.deepEqual(storageAfterReload, {
        session: null,
        local: null,
        cookie: "",
    });
    const sessionCookie = (
        await page.context().cookies(new URL("/auth/resume", page.url()).href)
    ).find((item) => item.name === "skynet_session_v1");
    assert.equal(sessionCookie?.httpOnly, true);
    assert.equal(sessionCookie?.sameSite, "Strict");
    await page.screenshot({ path: artifacts + "/live-resume.png" });
    if (!process.env.SKYNET_WEB_RECOVERY_PROJECT) {
        const restored = frame(page);
        await restored
            .getByRole("button", {
                name: "项目「" + marker + "」的操作",
                exact: true,
            })
            .click();
        await restored
            .getByRole("menuitem", { name: "移除项目", exact: true })
            .click();
        await restored
            .getByRole("button", { name: "删除项目及云端文件", exact: true })
            .click();
        await restored
            .getByRole("button", {
                name: "项目「" + marker + "」的操作",
                exact: true,
            })
            .waitFor({ state: "hidden" });
    }
    await logout(page, username);
    assert.equal(
        await page.evaluate(() => sessionStorage.getItem("skynet-host.resume")),
        null,
    );
    assert.equal(
        (
            await page
                .context()
                .cookies(new URL("/auth/resume", page.url()).href)
        ).find((item) => item.name === "skynet_session_v1"),
        undefined,
    );
    console.log(
        "真实模型创建、读回和清理测试文件；面板重载、自动恢复及退出通过",
    );
});
