import { readdir, readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { transform } from "esbuild";

const root = fileURLToPath(new URL("../", import.meta.url));
const failures = [];
const SUB_12PX_TEXT_SIZES = new Set(["xsm", "2xs", "3xs", "4xs"]);

/**
 * Extract the second argument (props expression) from esbuild-transformed
 * `auditElement(Text, <props>, ...)` calls, handling both object literals
 * and spread helpers while ignoring stripped comments.
 */
function findTextPropsExpressions(code) {
    const expressions = [];
    const pattern = /\bauditElement\(\s*Text\s*,\s*/g;
    for (const match of code.matchAll(pattern)) {
        let index = match.index + match[0].length;
        const start = index;
        let depth = 0;
        let quote = null;
        let escaped = false;
        for (; index < code.length; index += 1) {
            const ch = code[index];
            if (quote) {
                if (escaped) {
                    escaped = false;
                } else if (ch === "\\") {
                    escaped = true;
                } else if (ch === quote) {
                    quote = null;
                }
                continue;
            }
            if (ch === '"' || ch === "'" || ch === "`") {
                quote = ch;
            } else if (ch === "{" || ch === "(" || ch === "[") {
                depth += 1;
            } else if (ch === "}" || ch === ")" || ch === "]") {
                if (depth === 0) {
                    expressions.push(code.slice(start, index));
                    break;
                }
                depth -= 1;
            } else if (ch === "," && depth === 0) {
                expressions.push(code.slice(start, index));
                break;
            }
        }
    }
    return expressions;
}

export function auditCssTypography(css, relative) {
    const stripped = css.replace(/\/\*[\s\S]*?\*\//g, "");
    const tinyTokens = [
        ...stripped.matchAll(/--font-size-(?:xs|2xs|3xs|4xs)\b/g),
    ].map((match) => match[0]);
    return tinyTokens.length
        ? [
              `${relative}: 禁止使用低于 12px 的字号令牌 ${[...new Set(tinyTokens)].join(", ")}；请使用 --font-size-sm（12px）及以上`,
          ]
        : [];
}

export function auditSubappThemeAndLocale(source, transformedCode, relative) {
    const issues = [];
    const imports = [
        ...source.matchAll(
            /(?:from\s*|import\s*|require\s*\(\s*)["']([^"']+)["']/g,
        ),
    ].map((match) => match[1]);
    for (const name of imports) {
        if (
            name.startsWith("@astryxdesign/theme-") ||
            name.startsWith("@astryxdesign/core/i18n")
        ) {
            issues.push(
                `${relative}: 子应用直接复用 AppBoundary 注入的 Neutral 主题与中文语言包，禁止导入 ${name}`,
            );
        }
    }
    const stripped = source
        .replace(/\/\*[\s\S]*?\*\//g, "")
        .replace(/\/\/[^\n]*/g, "");
    if (/\bdefineTheme\s*\(/.test(stripped)) {
        issues.push(
            `${relative}: 子应用禁止调用 defineTheme 自建或派生主题，请复用 AppBoundary 注入的官方 Neutral 主题`,
        );
    }
    if (transformedCode) {
        const forbiddenProviders = [
            ...transformedCode.matchAll(
                /\bauditElement\(\s*(Theme|I18nProvider)\s*,/g,
            ),
        ].map((match) => match[1]);
        if (forbiddenProviders.length) {
            issues.push(
                `${relative}: 子应用禁止另行包裹 <${[...new Set(forbiddenProviders)].join("> / <")}>，请复用 AppBoundary 注入的主题与语言`,
            );
        }
    }
    return issues;
}

export function auditJsxTypography(transformedCode, relative) {
    const issues = [];
    for (const props of findTextPropsExpressions(transformedCode)) {
        const sizeMatch = props.match(/\bsize\s*:\s*["']([^"']+)["']/);
        const typeMatch = props.match(/\btype\s*:\s*["']([^"']+)["']/);
        if (sizeMatch && SUB_12PX_TEXT_SIZES.has(sizeMatch[1])) {
            issues.push(
                `${relative}: 禁止使用低于 12px 的 Text size="${sizeMatch[1]}"；中文辅助文案请使用 type="supporting"（12px）`,
            );
        }
        if (typeMatch?.[1] === "code" && sizeMatch?.[1] === "sm") {
            issues.push(
                `${relative}: 禁止将等宽 Text type="code" 压缩至 size="sm"（12px）；请使用默认 14px code 或改用 type="supporting"`,
            );
        }
    }
    return issues;
}

async function inspect(folder) {
    for (const entry of await readdir(folder, { withFileTypes: true })) {
        if (
            ["node_modules", "dist", ".build", "Pods", "DerivedData"].includes(
                entry.name,
            )
        )
            continue;
        const file = path.join(folder, entry.name);
        if (entry.isDirectory()) {
            await inspect(file);
            continue;
        }
        const relative = path.relative(root, file);
        if (entry.name.endsWith(".css")) {
            failures.push(
                ...auditCssTypography(await readFile(file, "utf8"), relative),
            );
            continue;
        }
        if (!/\.(tsx?|jsx?)$/.test(entry.name)) continue;
        const source = await readFile(file, "utf8");
        const isBuiltin = relative.startsWith("builtins/");
        const isRuntime = isBuiltin && /runtime\.ts$/.test(relative);
        const isAgentClient = relative.startsWith("packages/agent-client/");
        const isWorkspace = relative.startsWith("packages/workspace/");
        const isUi = relative.startsWith("packages/ui/");
        const isUiMainEntry =
            relative === "packages/ui/src/index.ts" ||
            relative === "packages/ui/src/LiquidGlass.tsx" ||
            relative === "packages/ui/src/glassMaterial.ts";
        const isBridge = relative.startsWith("packages/host-bridge/");
        const webUI = relative.startsWith("apps/host/web/");
        const webHost = relative.startsWith("packages/web-host/");
        let transformedCode = "";
        if (entry.name.endsWith(".tsx")) {
            const { code } = await transform(source, {
                loader: "tsx",
                jsx: "transform",
                jsxFactory: "auditElement",
            });
            transformedCode = code;
            const nativeTags = [
                ...code.matchAll(/\bauditElement\(\s*"([^"]+)"/g),
            ].map((match) => match[1]);
            if (nativeTags.length)
                failures.push(
                    `${relative}: 使用 Astryx 官方组件替代直接绘制的 ${[...new Set(nativeTags)].join(", ")}`,
                );
            failures.push(...auditJsxTypography(code, relative));
        }
        if (isBuiltin) {
            failures.push(
                ...auditSubappThemeAndLocale(source, transformedCode, relative),
            );
        }
        const imports = [
            ...source.matchAll(
                /(?:from\s*|import\s*|require\s*\(\s*)["']([^"']+)["']/g,
            ),
        ].map((match) => match[1]);
        for (const name of imports) {
            if (
                webHost &&
                /^(react(-dom)?(\/|$)|node:)|apps\/host|builtins\//.test(name)
            )
                failures.push(`${relative}: Web 宿主不能依赖 UI 或 Node`);
            if (webUI && /@skynet\/app-sdk|builtins\//.test(name))
                failures.push(`${relative}: Web UI 不能依赖子应用包或 SDK`);
            if (
                (webUI && entry.name === "app-bootstrap.ts") ||
                (webHost && entry.name === "runtime-worker.ts")
            )
                failures.push(`${relative}: 自包含启动脚本不能导入模块`);
            if (
                isBuiltin &&
                (/^(node:|@skynet\/host)/.test(name) ||
                    name.includes("/builtins/"))
            )
                failures.push(`${relative}: forbidden subapp import ${name}`);
            if (
                isRuntime &&
                !name.startsWith("@skynet/contracts") &&
                !name.startsWith("@skynet/app-runtime") &&
                name !== "@skynet/agent-client" &&
                name !== "../manifest.json" &&
                !name.startsWith("./")
            )
                failures.push(
                    `${relative}: runtime dependency ${name} crosses its boundary`,
                );
            if (
                isAgentClient &&
                !name.startsWith("./") &&
                name !== "@skynet/contracts" &&
                name !== "@skynet/app-sdk/platform" &&
                name !== "@skynet/app-sdk/protocol"
            )
                failures.push(
                    `${relative}: business protocol layer cannot import ${name}`,
                );
            if (
                relative.startsWith("apps/host/src/") &&
                /(@skynet\/app-sdk|builtins\/)/.test(name)
            )
                failures.push(
                    `${relative}: host must not import subapp presentation`,
                );
            if (
                (isWorkspace || isBridge || isUi) &&
                /^(@skynet\/app-sdk|node:)|apps\/host|builtins\//.test(name)
            )
                failures.push(
                    `${relative}: shared layer imports platform or subapp code ${name}`,
                );
            if (
                isUi &&
                /(packages\/workspace|@skynet\/workspace|\.\.\/workspace)/.test(
                    name,
                )
            )
                failures.push(
                    `${relative}: @skynet/ui must stay independent of workspace (${name})`,
                );
            if (
                isUiMainEntry &&
                /(liquidGlassCore|LiquidGlassRegion|\.\/s1|\.\.\/s1|@skynet\/ui\/s1|\.webp)/.test(
                    name,
                )
            )
                failures.push(
                    `${relative}: lightweight @skynet/ui entry must not pull S1 or wallpaper (${name})`,
                );
            if (
                (isBridge || webHost || isRuntime || isAgentClient) &&
                /^@skynet\/ui(\/|$)/.test(name)
            )
                failures.push(
                    `${relative}: non-UI layer must not import ${name}`,
                );
            if (isBridge && /^react(-dom)?(\/|$)/.test(name))
                failures.push(
                    `${relative}: transport store must not depend on a UI runtime`,
                );
        }
        if (webHost && /\b(?:window\.|document\.)/.test(source))
            failures.push(`${relative}: 宿主 Worker 不能使用 DOM`);
        if (webUI && /\b(?:new\s+WebSocket|indexedDB\.)/.test(source))
            failures.push(`${relative}: 网关和数据库归宿主 Worker 所有`);
        if (
            relative !== "apps/host/src/main.tsx" &&
            /\bwindow\.webkit\b/.test(source)
        )
            failures.push(`${relative}: WebKit 通道仅属于苹果入口`);
        if (
            (isWorkspace || isBridge) &&
            /\b(NativeModules|NativeEventEmitter|requireNativeComponent|mouseDownCanMoveWindow|enableFocusRing)\b/.test(
                source,
            )
        )
            failures.push(
                `${relative}: native implementation belongs in the platform adapter`,
            );
        if (
            relative.startsWith("packages/app-sdk/") &&
            /\bwindow\.webkit\b/.test(source)
        )
            failures.push(`${relative}: use the host-injected transport`);
        if (
            isBuiltin &&
            /\b(fetch\s*\(|new\s+(?:WebSocket|Worker|SharedWorker)\s*\(|XMLHttpRequest|window\.webkit)/.test(
                source,
            )
        )
            failures.push(
                `${relative}: use SDK capabilities; do not own native resources in the view`,
            );
        if (
            (isRuntime || isAgentClient) &&
            /\b(window|document|navigator|setTimeout|setInterval|fetch|WebSocket|Worker|XMLHttpRequest)\b/.test(
                source,
            )
        )
            failures.push(
                `${relative}: reducer must be synchronous and environment independent`,
            );
    }
}
if (
    process.argv[1] &&
    path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
    for (const folder of [
        "apps/host/src",
        "apps/host/web",
        "builtins",
        "packages",
    ])
        await inspect(`${root}${folder}`);
    if (failures.length) throw new Error(failures.join("\n"));
    console.log("Client import and resource boundaries passed");
}
