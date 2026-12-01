import type { AppSummary } from "@skynet/contracts";
import { checkSchema } from "./schema";
import { HostError, object } from "./support";

export type AppEntry = {
    id: string;
    name: string;
    version: string;
    build: string;
    permissions: string[];
    defaults: Record<string, unknown>;
    actions: AppSummary["actions"];
    html: string;
    runtime: string;
};

export async function digest(data: BufferSource) {
    return Array.from(
        new Uint8Array(await crypto.subtle.digest("SHA-256", data)),
        (value) => value.toString(16).padStart(2, "0"),
    ).join("");
}

export async function asset(path: string) {
    const response = await fetch(path, { redirect: "error" });
    if (!response.ok) throw new HostError("asset", "无法加载 " + path);
    return response;
}

export async function loadCatalog() {
    const ids: unknown = await (await asset("/builtins/catalog.json")).json();
    if (
        !Array.isArray(ids) ||
        !ids.includes("agent") ||
        ids.length > 3 ||
        new Set(ids).size !== ids.length
    )
        throw new HostError("asset", "内置应用目录无效");
    const entries = await Promise.all(
        ids.map(async (id: unknown) => {
            if (
                typeof id !== "string" ||
                !["agent", "settings", "app-center"].includes(id)
            )
                throw new HostError("asset", "只能加载可信的内置应用");
            const root = "/builtins/" + id + ".skapp/";
            const raw = await (
                await asset(root + "manifest.json")
            ).arrayBuffer();
            const manifest = object(JSON.parse(new TextDecoder().decode(raw)));
            if (
                manifest.id !== id ||
                manifest.schemaVersion !== 1 ||
                manifest.stateVersion !== 1 ||
                manifest.minimumHostVersion !== 1 ||
                typeof manifest.name !== "string" ||
                typeof manifest.version !== "string" ||
                !Array.isArray(manifest.permissions) ||
                !manifest.permissions.every(
                    (value) => typeof value === "string",
                )
            )
                throw new HostError("asset", "内置应用清单无效：" + id);
            const files = object(manifest.files);
            async function read(path: string) {
                const bytes = await (await asset(root + path)).arrayBuffer();
                if ((await digest(bytes)) !== files[path])
                    throw new HostError(
                        "asset",
                        "内置资源摘要不一致：" + id + "/" + path,
                    );
                return new TextDecoder().decode(bytes);
            }
            const [html, runtime, sha] = await Promise.all([
                read("ui/index.html"),
                read("runtime.js"),
                digest(raw),
            ]);
            const actions = object(manifest.actions);
            for (const [action, value] of Object.entries(actions)) {
                const definition = object(value);
                if (
                    !/^[-a-zA-Z0-9.]{1,128}$/.test(action) ||
                    typeof definition.title !== "string" ||
                    !definition.title
                )
                    throw new HostError("asset", "内置应用动作无效：" + id);
                checkSchema(definition.input);
                checkSchema(definition.output);
            }
            return {
                id,
                name: manifest.name,
                version: manifest.version,
                build: sha.slice(0, 12),
                permissions: manifest.permissions as string[],
                defaults: object(manifest.sessionDefaults),
                actions: actions as AppSummary["actions"],
                html,
                runtime,
            } satisfies AppEntry;
        }),
    );
    return new Map(entries.map((entry) => [entry.id, entry]));
}
