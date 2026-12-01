import type { Workspace } from "@skynet/contracts";
import { HostError } from "./support";

type Wasm = Record<string, (...args: number[]) => number> & {
    memory: WebAssembly.Memory;
};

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

export function initialWorkspace(
    known: Set<string>,
    layout?: Pick<Workspace, "dock" | "desktop">,
): Workspace {
    const dock = (layout?.dock ?? ["agent"]).filter((id) => known.has(id));
    const desktop = (layout?.desktop ?? []).filter(
        (id) => known.has(id) && !dock.includes(id),
    );
    return {
        mode: "desktop",
        panes: [],
        ratio: 0.5,
        recent: [],
        dock,
        desktop: [
            ...desktop,
            ...[...known]
                .filter((id) => !dock.includes(id) && !desktop.includes(id))
                .sort(),
        ],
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
                ["add_docked", state.dock],
                ["add_desktop", state.desktop],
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
            const ratio =
                typeof input.ratio === "number" ? input.ratio : undefined;
            check(
                api.sk_workspace_apply(
                    handle,
                    alloc(command),
                    alloc(input.appId),
                    alloc(input.edge),
                    ratio === undefined ? 0 : 1,
                    ratio ?? 0,
                    alloc(input.beforeAppId),
                ),
            );
            const collect = (key: string, count = key + "_count") =>
                Array.from(
                    { length: api["sk_workspace_" + count](handle) },
                    (_, i) => read(api["sk_workspace_" + key](handle, i)),
                );
            return {
                mode: read(api.sk_workspace_mode(handle)) as Workspace["mode"],
                panes: collect("pane"),
                ratio: api.sk_workspace_ratio(handle),
                recent: collect("recent") as string[],
                dock: collect("docked", "dock_count") as string[],
                desktop: collect("desktop") as string[],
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
