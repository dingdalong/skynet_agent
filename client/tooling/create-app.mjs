import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const APP_ID_PATTERN = /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/;
const RESERVED_APP_IDS = new Set(["login", "app-center", "user-management"]);

export function validateAppId(id) {
    if (
        typeof id !== "string" ||
        id.length === 0 ||
        id.length > 63 ||
        !APP_ID_PATTERN.test(id) ||
        RESERVED_APP_IDS.has(id)
    ) {
        throw new Error(
            `无效的应用 ID「${String(id ?? "")}」：仅允许小写字母、数字和连字符，长度 1–63 且不能使用平台保留 ID`,
        );
    }
}

function appProtoPrefix(id) {
    return id
        .split("-")
        .map((part) => part[0].toUpperCase() + part.slice(1))
        .join("");
}

function escapeHtmlText(value) {
    return String(value)
        .replaceAll("&", "&amp;")
        .replaceAll("<", "&lt;")
        .replaceAll(">", "&gt;")
        .replaceAll('"', "&quot;")
        .replaceAll("'", "&#39;");
}

export async function createAppScaffold({
    id,
    name = id,
    destination,
    version = "0.1.0",
    description = `${name}独立应用。`,
    permissions = ["gateway", "user.identity"],
    withProtocol = false,
}) {
    validateAppId(id);
    if (typeof name !== "string" || !name.trim() || [...name].length > 64) {
        throw new Error("应用名称无效（长度 1–64 个字符）");
    }
    const displayName = name.trim();
    const prefix = appProtoPrefix(id);
    await mkdir(path.join(destination, "src"), { recursive: true });
    await mkdir(path.join(destination, "store", "screenshots"), {
        recursive: true,
    });
    const manifest = {
        schemaVersion: 1,
        minimumHostVersion: 1,
        stateVersion: 1,
        id,
        name: displayName,
        version,
        description,
        store: {
            category: "utilities",
            introduction: "",
            releaseNotes: "",
            icon: "",
            screenshots: [],
        },
        permissions,
        networkOrigins: [],
        actions: {},
    };
    const runtimeSource = withProtocol
        ? `import { defineApp } from "@skynet/app-runtime";
import { createCodec, gatewayMaxMessageBytes } from "@skynet/app-sdk/protocol";
import schema from "./protocol.json";

const APP_ID = ${JSON.stringify(id)};
const { encodeBody, decodeBody } = createCodec([
    { id: APP_ID, schema, namespace: "skynet.agent.v1" },
]);

export interface AppState {
    online: boolean;
    pending: boolean;
    seq: number;
    lastReply: string;
    error: string;
}

export default defineApp<AppState>({
    initialState: () => ({
        online: false,
        pending: false,
        seq: 0,
        lastReply: "",
        error: "",
    }),
    reduce: (state, command) => {
        if (command.type === "$gateway") {
            const payload = command.payload as Record<string, unknown> | null;
            if (payload?.kind === "status") {
                const online = payload.status === "online";
                return {
                    state: {
                        ...state,
                        online,
                        pending: online ? state.pending : false,
                    },
                };
            }
            return { state };
        }
        if (command.type === "ping") {
            if (!state.online || state.pending) return { state };
            const seq = state.seq + 1;
            const text =
                typeof command.payload === "string" && command.payload.trim()
                    ? command.payload.trim()
                    : "hello";
            const data = encodeBody(
                "${prefix}PingReq",
                { text },
                APP_ID,
                gatewayMaxMessageBytes,
            );
            return {
                state: { ...state, seq, pending: true, error: "" },
                effects: [
                    {
                        id: \`ping:\${seq}\`,
                        kind: "gateway.request",
                        input: { data },
                    },
                ],
            };
        }
        if (command.type === "$effect") {
            const payload = command.payload as Record<string, unknown> | null;
            if (payload?.error) {
                return {
                    state: {
                        ...state,
                        pending: false,
                        error: String(payload.error),
                    },
                };
            }
            const value = payload?.value as Record<string, unknown> | null;
            if (typeof value?.data === "string") {
                const decoded = decodeBody(APP_ID, 2, value.data);
                if (decoded.name === "${prefix}PingRes") {
                    return {
                        state: {
                            ...state,
                            pending: false,
                            lastReply: String(decoded.body.text ?? ""),
                            error: "",
                        },
                    };
                }
            }
            return { state: { ...state, pending: false } };
        }
        return { state };
    },
});
`
        : `import { defineApp } from "@skynet/app-runtime";

export interface AppState {
    count: number;
}

export default defineApp<AppState>({
    initialState: () => ({ count: 0 }),
    reduce: (state, command) => {
        if (command.type === "increment") {
            return { state: { count: state.count + 1 } };
        }
        if (command.type === "reset") {
            return { state: { count: 0 } };
        }
        return { state };
    },
});
`;
    const viewSource = withProtocol
        ? `import { useCallback, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    Badge,
    Banner,
    Button,
    Card,
    Center,
    EmptyState,
    Heading,
    HStack,
    Layout,
    LayoutContent,
    LayoutHeader,
    Spinner,
    Text,
    VStack,
} from "@astryxdesign/core";
import { app } from "@skynet/app-sdk";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import type { AppState } from "./runtime";

const APP_NAME = ${JSON.stringify(displayName)};

function App() {
    const snapshot = useAppSnapshot<AppState>();
    const [commandError, setCommandError] = useState("");
    const state = snapshot?.state;

    const sendPing = useCallback(() => {
        setCommandError("");
        void app.command("ping", "hello").catch((error: unknown) => {
            setCommandError(
                error instanceof Error ? error.message : String(error),
            );
        });
    }, []);

    if (!snapshot) {
        return (
            <Center axis="both" height="100dvh" padding={6}>
                <Spinner label="正在载入应用…" />
            </Center>
        );
    }

    if (snapshot.error || !state) {
        return (
            <Center axis="both" height="100dvh" padding={6}>
                <EmptyState
                    headingLevel={2}
                    title="应用暂时不可用"
                    description={snapshot.error || "应用运行时未返回有效状态。"}
                    actions={
                        <Button
                            label="重新载入"
                            variant="primary"
                            onClick={() => location.reload()}
                        />
                    }
                />
            </Center>
        );
    }

    const errorMessage = commandError || state.error;

    return (
        <Layout
            height="fill"
            contentWidth="40rem"
            header={
                <LayoutHeader hasDivider padding={4}>
                    <HStack
                        gap={2}
                        hAlign="between"
                        vAlign="center"
                        wrap="wrap"
                        width="100%"
                    >
                        <Heading
                            level={1}
                            style={{ overflowWrap: "anywhere" }}
                        >
                            {APP_NAME}
                        </Heading>
                        <Badge
                            variant={state.online ? "success" : "neutral"}
                            label={state.online ? "已连接" : "未连接"}
                        />
                    </HStack>
                </LayoutHeader>
            }
            content={
                <LayoutContent
                    isScrollable
                    padding={4}
                    style={{ overscrollBehavior: "contain" }}
                >
                    <VStack as="main" gap={4} width="100%">
                        {!state.online && (
                            <Banner
                                status="warning"
                                title="当前未连接服务器"
                                description="请检查网络连接，恢复后即可重新发送请求。"
                            />
                        )}
                        {errorMessage && (
                            <Banner
                                status="error"
                                title="请求未完成"
                                description={errorMessage}
                                data-selectable="true"
                                endContent={
                                    <Button
                                        label="重试"
                                        variant="secondary"
                                        size="sm"
                                        isDisabled={
                                            !state.online || state.pending
                                        }
                                        onClick={sendPing}
                                    />
                                }
                            />
                        )}
                        {state.lastReply ? (
                            <Card padding={4} width="100%">
                                <VStack gap={3} width="100%">
                                    <Heading level={2}>服务端响应</Heading>
                                    <Text
                                        data-selectable="true"
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {state.lastReply}
                                    </Text>
                                    <HStack gap={2} wrap="wrap">
                                        <Button
                                            label="再次发送"
                                            variant="primary"
                                            isLoading={state.pending}
                                            isDisabled={!state.online}
                                            onClick={sendPing}
                                        />
                                    </HStack>
                                </VStack>
                            </Card>
                        ) : (
                            <EmptyState
                                headingLevel={2}
                                title="尚未收到服务端响应"
                                description="点击下方按钮验证当前应用与服务端的双向通道。"
                                actions={
                                    <Button
                                        label="发送请求"
                                        variant="primary"
                                        isLoading={state.pending}
                                        isDisabled={!state.online}
                                        onClick={sendPing}
                                    />
                                }
                            />
                        )}
                    </VStack>
                </LayoutContent>
            }
        />
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <App />
    </AppBoundary>,
);
`
        : `import { useCallback, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    Banner,
    Button,
    Card,
    Center,
    EmptyState,
    Heading,
    HStack,
    Layout,
    LayoutContent,
    LayoutHeader,
    Spinner,
    Text,
    VStack,
} from "@astryxdesign/core";
import { app } from "@skynet/app-sdk";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import type { AppState } from "./runtime";

const APP_NAME = ${JSON.stringify(displayName)};

function App() {
    const snapshot = useAppSnapshot<AppState>();
    const [commandError, setCommandError] = useState("");
    const state = snapshot?.state;

    const runCommand = useCallback((name: "increment" | "reset") => {
        setCommandError("");
        void app.command(name).catch((error: unknown) => {
            setCommandError(
                error instanceof Error ? error.message : String(error),
            );
        });
    }, []);

    if (!snapshot) {
        return (
            <Center axis="both" height="100dvh" padding={6}>
                <Spinner label="正在载入应用…" />
            </Center>
        );
    }

    if (snapshot.error || !state) {
        return (
            <Center axis="both" height="100dvh" padding={6}>
                <EmptyState
                    headingLevel={2}
                    title="应用暂时不可用"
                    description={snapshot.error || "应用运行时未返回有效状态。"}
                    actions={
                        <Button
                            label="重新载入"
                            variant="primary"
                            onClick={() => location.reload()}
                        />
                    }
                />
            </Center>
        );
    }

    return (
        <Layout
            height="fill"
            contentWidth="40rem"
            header={
                <LayoutHeader hasDivider padding={4}>
                    <Heading level={1} style={{ overflowWrap: "anywhere" }}>
                        {APP_NAME}
                    </Heading>
                </LayoutHeader>
            }
            content={
                <LayoutContent
                    isScrollable
                    padding={4}
                    style={{ overscrollBehavior: "contain" }}
                >
                    <VStack as="main" gap={4} width="100%">
                        {commandError && (
                            <Banner
                                status="error"
                                title="操作未完成"
                                description={commandError}
                                data-selectable="true"
                            />
                        )}
                        {state.count > 0 ? (
                            <Card padding={4} width="100%">
                                <VStack gap={3} width="100%">
                                    <Heading level={2}>当前记录</Heading>
                                    <Text hasTabularNumbers>
                                        已记录{" "}
                                        {state.count.toLocaleString("zh-CN")} 次
                                    </Text>
                                    <HStack gap={2} wrap="wrap">
                                        <Button
                                            label="再记一次"
                                            variant="primary"
                                            onClick={() =>
                                                runCommand("increment")
                                            }
                                        />
                                        <Button
                                            label="清零"
                                            variant="secondary"
                                            onClick={() => runCommand("reset")}
                                        />
                                    </HStack>
                                </VStack>
                            </Card>
                        ) : (
                            <EmptyState
                                headingLevel={2}
                                title="还没有记录"
                                description="点击下方按钮记录第一次操作，状态会自动随当前账号保存。"
                                actions={
                                    <Button
                                        label="记录一次"
                                        variant="primary"
                                        onClick={() => runCommand("increment")}
                                    />
                                }
                            />
                        )}
                    </VStack>
                </LayoutContent>
            }
        />
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <App />
    </AppBoundary>,
);
`;
    const sources = {
        "manifest.json": `${JSON.stringify(manifest, null, 2)}\n`,
        "src/runtime.ts": runtimeSource,
        "src/view.tsx": viewSource,
        "index.html": `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
  <meta name="color-scheme" content="light dark">
  <title>${escapeHtmlText(displayName)}</title>
</head>
<body>
  <div id="root"></div>
  <script type="module" src="./src/view.tsx"></script>
</body>
</html>
`,
    };
    for (const [file, source] of Object.entries(sources)) {
        await writeFile(path.join(destination, file), source, { flag: "wx" });
    }
    return manifest;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
    const id = process.argv[2];
    const target = process.argv[3];
    if (!id || !target) {
        console.error("用法: node tooling/create-app.mjs <app-id> <目标目录>");
        process.exit(2);
    }
    const destination = path.resolve(target);
    await createAppScaffold({ id, name: id, destination, version: "0.1.0" });
    console.log(
        `Created ${destination}; check: node tooling/client-toolchain.mjs check ${destination}`,
    );
}
