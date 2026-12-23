import { fileURLToPath } from "node:url";

export const clientRoot = fileURLToPath(new URL("../", import.meta.url));

/**
 * 独立应用与内置应用共用的模块别名真源表。
 * 构建（build-apps.mjs）与工具链生成 tsconfig.json（client-toolchain.mjs）共同读取此表。
 */
export function sharedAppAliases(root = clientRoot) {
    return {
        "react-dom": `${root}node_modules/react-dom`,
        react: `${root}node_modules/react`,
        "@heroicons/react": `${root}node_modules/@heroicons/react`,
        protobufjs: `${root}node_modules/protobufjs`,
        "@skynet/contracts": `${root}packages/contracts/src/index.ts`,
        "@skynet/app-runtime": `${root}packages/app-runtime/src/index.ts`,
        "@skynet/app-sdk/react": `${root}packages/app-sdk/src/react.tsx`,
        "@skynet/app-sdk/protocol": `${root}packages/app-sdk/src/protocol.ts`,
        "@skynet/app-sdk/platform": `${root}packages/app-sdk/src/platform.ts`,
        "@skynet/app-sdk": `${root}packages/app-sdk/src/bridge.ts`,
        "@skynet/ui/s1": `${root}packages/ui/src/s1.ts`,
        "@skynet/ui": `${root}packages/ui/src/index.ts`,
        "@skynet/tokens": `${root}packages/tokens/theme.ts`,
    };
}

export function appAliases(root = clientRoot) {
    return {
        ...sharedAppAliases(root),
        "@skynet/agent-client/selectors": `${root}packages/agent-client/src/selectors.ts`,
        "@skynet/agent-client/types": `${root}packages/agent-client/src/types.ts`,
        "@skynet/agent-client": `${root}packages/agent-client/src/index.ts`,
    };
}

/**
 * 基于同一张共享别名表派生独立应用工作区使用的 TypeScript compilerOptions.paths。
 */
export function tsconfigPaths(root = clientRoot) {
    /** @type {Record<string, string[]>} */
    const paths = {};
    for (const [key, value] of Object.entries(sharedAppAliases(root))) {
        if (
            key === "react" ||
            key === "react-dom" ||
            key === "@heroicons/react" ||
            key === "protobufjs"
        ) {
            continue;
        }
        paths[key] = [value];
    }
    paths.react = [`${root}node_modules/@types/react/index.d.ts`];
    paths["react/*"] = [`${root}node_modules/@types/react/*`];
    paths["react-dom"] = [`${root}node_modules/@types/react-dom/index.d.ts`];
    paths["react-dom/*"] = [`${root}node_modules/@types/react-dom/*`];
    paths["@astryxdesign/core"] = [
        `${root}node_modules/@astryxdesign/core/dist/index.d.ts`,
    ];
    paths["@astryxdesign/core/*"] = [
        `${root}node_modules/@astryxdesign/core/dist/*`,
    ];
    paths["@astryxdesign/theme-neutral"] = [
        `${root}node_modules/@astryxdesign/theme-neutral`,
    ];
    paths["@astryxdesign/theme-neutral/*"] = [
        `${root}node_modules/@astryxdesign/theme-neutral/*`,
    ];
    paths["@heroicons/react/*"] = [`${root}node_modules/@heroicons/react/*`];
    paths.protobufjs = [`${root}node_modules/protobufjs`];
    paths["protobufjs/*"] = [`${root}node_modules/protobufjs/*`];
    return paths;
}
