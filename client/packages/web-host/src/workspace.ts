import {
    DOCK_LIMITS,
    type LauncherLayout,
    type LayoutTier,
    type Workspace,
} from "@skynet/contracts";
import { HostError } from "./support";

type Wasm = Record<string, (...args: number[]) => number> & {
    memory: WebAssembly.Memory;
};

const LAYOUT_TIERS: readonly LayoutTier[] = ["wide", "narrow"];
const DEFAULT_DOCK = ["agent", "settings", "app-center"] as const;

export const workspaceCommands = [
    "home",
    "overview",
    "open",
    "restore",
    "close",
    "split",
    "resize",
    "dock",
    "undock",
    "collapse",
] as const;

function reconcileTier(
    known: Set<string>,
    layout: Partial<LauncherLayout> | undefined,
    dockLimit: number,
): LauncherLayout {
    const seen = new Set<string>();
    const take = (ids: unknown): string[] => {
        if (!Array.isArray(ids)) return [];
        const result: string[] = [];
        for (const id of ids) {
            if (typeof id === "string" && known.has(id) && !seen.has(id)) {
                seen.add(id);
                result.push(id);
            }
        }
        return result;
    };
    const validDock = take(layout?.dock ?? DEFAULT_DOCK);
    const dock = validDock.slice(0, dockLimit);
    const overflow = validDock.slice(dockLimit);
    const desktop = take(layout?.desktop);
    const missing = [...known].filter((id) => !seen.has(id)).sort();
    return {
        dock,
        desktop: [...overflow, ...desktop, ...missing],
    };
}

function deriveNarrow(wide: LauncherLayout): LauncherLayout {
    return {
        dock: wide.dock.slice(0, DOCK_LIMITS.narrow),
        desktop: [...wide.dock.slice(DOCK_LIMITS.narrow), ...wide.desktop],
    };
}

export function initialWorkspace(
    known: Set<string>,
    saved?: {
        layouts?: Partial<Record<LayoutTier, Partial<LauncherLayout>>>;
    },
): Workspace {
    const wide = reconcileTier(known, saved?.layouts?.wide, DOCK_LIMITS.wide);
    const narrow = saved?.layouts?.narrow
        ? reconcileTier(known, saved.layouts.narrow, DOCK_LIMITS.narrow)
        : reconcileTier(known, deriveNarrow(wide), DOCK_LIMITS.narrow);
    return {
        mode: "desktop",
        panes: [],
        ratio: 0.5,
        recent: [],
        layouts: { wide, narrow },
    };
}

export class WorkspaceEngine {
    #api: Wasm;
    constructor(private readonly wasm: WebAssembly.Module) {
        this.#api = this.instantiate();
    }

    private instantiate(): Wasm {
        const api = new WebAssembly.Instance(this.wasm, {
            env: { emscripten_notify_memory_growth() {} },
        }).exports as unknown as Wasm;
        api._initialize();
        return api;
    }

    dockLimit(tier: LayoutTier): number {
        const api = this.#api;
        const bytes = new TextEncoder().encode(tier + "\0");
        const ptr = api.malloc(bytes.length);
        if (!ptr) throw new HostError("workspace", "无法分配工作区资源");
        try {
            new Uint8Array(api.memory.buffer).set(bytes, ptr);
            return api.sk_workspace_dock_limit(ptr);
        } finally {
            api.free(ptr);
        }
    }

    apply(
        state: Workspace,
        command: string,
        input: Record<string, unknown>,
        known: Set<string>,
    ): Workspace {
        const api = this.#api;
        const allocated: number[] = [];
        const encoder = new TextEncoder();
        const decoder = new TextDecoder();
        let handle = 0;
        const alloc = (value: unknown) => {
            const bytes = encoder.encode(
                (typeof value === "string" ? value : "") + "\0",
            );
            const ptr = api.malloc(bytes.length);
            if (!ptr) throw new HostError("workspace", "无法分配工作区资源");
            allocated.push(ptr);
            new Uint8Array(api.memory.buffer).set(bytes, ptr);
            return ptr;
        };
        const read = (ptr: number) => {
            if (!ptr) return null;
            const view = new Uint8Array(api.memory.buffer);
            return decoder.decode(view.subarray(ptr, view.indexOf(0, ptr)));
        };
        const check = (code: number) => {
            if (code)
                throw new HostError(
                    read(api.sk_workspace_error_kind(code)) ?? "workspace",
                    read(api.sk_workspace_error(code)) ?? "工作区转换失败",
                );
        };
        try {
            handle = api.sk_workspace_create(alloc(state.mode), state.ratio);
            if (!handle) throw new HostError("workspace", "无法创建工作区状态");
            for (const [method, values] of [
                ["add_pane", state.panes],
                ["add_recent", state.recent],
                ["allow_app", [...known]],
            ] as const) {
                for (const item of values)
                    check(
                        api["sk_workspace_" + method](
                            handle,
                            item === null ? 0 : alloc(item),
                        ),
                    );
            }
            for (const tier of LAYOUT_TIERS) {
                const tierPtr = alloc(tier);
                for (const item of state.layouts[tier].dock) {
                    check(
                        api.sk_workspace_add_docked(
                            handle,
                            tierPtr,
                            alloc(item),
                        ),
                    );
                }
                for (const item of state.layouts[tier].desktop) {
                    check(
                        api.sk_workspace_add_desktop(
                            handle,
                            tierPtr,
                            alloc(item),
                        ),
                    );
                }
            }
            const ratio =
                typeof input.ratio === "number" ? input.ratio : undefined;
            const tier = typeof input.tier === "string" ? input.tier : "";
            check(
                api.sk_workspace_apply(
                    handle,
                    alloc(command),
                    alloc(input.appId),
                    alloc(input.edge),
                    ratio === undefined ? 0 : 1,
                    ratio ?? 0,
                    alloc(input.beforeAppId),
                    alloc(tier),
                ),
            );
            const collect = (key: string, count = key + "_count") =>
                Array.from(
                    { length: api["sk_workspace_" + count](handle) },
                    (_, i) => read(api["sk_workspace_" + key](handle, i)),
                );
            const readLayout = (tier: LayoutTier): LauncherLayout => {
                const tierPtr = alloc(tier);
                const dock = Array.from(
                    { length: api.sk_workspace_dock_count(handle, tierPtr) },
                    (_, i) => read(api.sk_workspace_docked(handle, tierPtr, i)),
                ) as string[];
                const desktop = Array.from(
                    { length: api.sk_workspace_desktop_count(handle, tierPtr) },
                    (_, i) =>
                        read(api.sk_workspace_desktop(handle, tierPtr, i)),
                ) as string[];
                return { dock, desktop };
            };
            return {
                mode: read(api.sk_workspace_mode(handle)) as Workspace["mode"],
                panes: collect("pane"),
                ratio: api.sk_workspace_ratio(handle),
                recent: collect("recent") as string[],
                layouts: {
                    wide: readLayout("wide"),
                    narrow: readLayout("narrow"),
                },
            };
        } catch (error) {
            if (!(error instanceof WebAssembly.RuntimeError)) throw error;
            this.#api = this.instantiate();
            throw new HostError("workspace", "工作区内核运行失败");
        } finally {
            if (this.#api === api) {
                if (handle) api.sk_workspace_destroy(handle);
                for (const ptr of allocated) api.free(ptr);
            }
        }
    }
}
