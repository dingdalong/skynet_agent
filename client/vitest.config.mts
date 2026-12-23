import { defineConfig } from "vitest/config";
import { fileURLToPath } from "node:url";

const local = (file: string) => fileURLToPath(new URL(file, import.meta.url));

export default defineConfig({
    resolve: {
        alias: {
            "@skynet/contracts": local("./packages/contracts/src/index.ts"),
            "@skynet/app-runtime": local("./packages/app-runtime/src/index.ts"),
            "@skynet/app-sdk/platform": local(
                "./packages/app-sdk/src/platform.ts",
            ),
            "@skynet/app-sdk/protocol": local(
                "./packages/app-sdk/src/protocol.ts",
            ),
            "@skynet/app-sdk/react": local("./packages/app-sdk/src/react.tsx"),
            "@skynet/app-sdk": local("./packages/app-sdk/src/bridge.ts"),
            "@skynet/ui/s1": local("./packages/ui/src/s1.ts"),
            "@skynet/ui": local("./packages/ui/src/index.ts"),
            "@skynet/agent-client/selectors": local(
                "./packages/agent-client/src/selectors.ts",
            ),
            "@skynet/agent-client/types": local(
                "./packages/agent-client/src/types.ts",
            ),
            "@skynet/agent-client": local(
                "./packages/agent-client/src/index.ts",
            ),
            "@skynet/tokens": local("./packages/tokens/theme.ts"),
            "@skynet/host-bridge": local("./packages/host-bridge/src/index.ts"),
        },
    },
    test: { include: ["tooling/**/*.test.ts"] },
});
