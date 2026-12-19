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
    const manifest = {
        schemaVersion: 1,
        minimumHostVersion: 1,
        stateVersion: 1,
        id,
        name: displayName,
        version,
        description,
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
    seq: number;
    lastReply: string;
    error: string;
}

export default defineApp<AppState>({
    initialState: () => ({ online: false, seq: 0, lastReply: "", error: "" }),
    reduce: (state, command) => {
        if (command.type === "$gateway") {
            const payload = command.payload as Record<string, unknown> | null;
            if (payload?.kind === "status") {
                return {
                    state: {
                        ...state,
                        online: payload.status === "online",
                    },
                };
            }
            return { state };
        }
        if (command.type === "ping") {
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
                state: { ...state, seq, error: "" },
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
                    state: { ...state, error: String(payload.error) },
                };
            }
            const value = payload?.value as Record<string, unknown> | null;
            if (typeof value?.data === "string") {
                const decoded = decodeBody(APP_ID, 2, value.data);
                if (decoded.name === "${prefix}PingRes") {
                    return {
                        state: {
                            ...state,
                            lastReply: String(decoded.body.text ?? ""),
                            error: "",
                        },
                    };
                }
            }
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
        return { state };
    },
});
`;
    const viewSource = withProtocol
        ? `import { createRoot } from "react-dom/client";
import { Banner, Button, Heading, Text, VStack } from "@astryxdesign/core";
import { app } from "@skynet/app-sdk";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import type { AppState } from "./runtime";

function App() {
    const snapshot = useAppSnapshot<AppState>();
    const state = snapshot?.state;
    return (
        <VStack as="main" gap={4} padding={4}>
            <Heading level={1}>${displayName}</Heading>
            {state?.error ? (
                <Banner status="error" title={state.error} />
            ) : null}
            <Text>
                {state?.lastReply
                    ? \`服务端响应：\${state.lastReply}\`
                    : "点击按钮验证前后端通道"}
            </Text>
            <Button
                label="发送 Ping"
                isDisabled={!state?.online}
                onClick={() => void app.command("ping", "hello")}
            />
        </VStack>
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <App />
    </AppBoundary>,
);
`
        : `import { createRoot } from "react-dom/client";
import { Button, Heading, VStack } from "@astryxdesign/core";
import { app } from "@skynet/app-sdk";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import type { AppState } from "./runtime";

function App() {
    const snapshot = useAppSnapshot<AppState>();
    const count = snapshot?.state?.count ?? 0;
    return (
        <VStack as="main" gap={4} padding={4}>
            <Heading level={1}>${displayName}</Heading>
            <Button
                label={\`计数 \${count}\`}
                onClick={() => void app.command("increment")}
            />
        </VStack>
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
  <title>${displayName}</title>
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
