import { asset, loadCatalog } from "./app-catalog";
import type { ResumeCredential } from "./gateway-session";
import { HostCore } from "./host-core";
import { openDocumentStore } from "./indexed-db-store";
import { HostError, message, object } from "./support";
import { WorkerRuntime } from "./worker-runtime";
import { WorkspaceEngine } from "./workspace";

function runHostWorker() {
    const scope = globalThis as unknown as {
        location: Location;
        postMessage(value: unknown): void;
        onmessage: (event: MessageEvent<unknown>) => void;
    };
    const emit = (kind: string, value: unknown) =>
        scope.postMessage({ kind, value });
    const leases = new Map<string, { appId: string; generation: number }>();
    let starting: Promise<HostCore> | undefined;

    async function start(resume?: ResumeCredential) {
        const url = new URL("/agent", scope.location.href);
        url.protocol = "ws:";
        const [entries, wasm, dispatcher, version] = await Promise.all([
            loadCatalog(),
            WebAssembly.compileStreaming(asset("/workspace.wasm")),
            asset("/runtime-worker.js").then((response) => response.text()),
            asset("/host-version.json").then(
                (response) =>
                    response.json() as Promise<{
                        version: string;
                        build: string;
                    }>,
            ),
        ]);
        const engine = new WorkspaceEngine(wasm);
        const store = await openDocumentStore();
        console.info(
            "[web-host] initialized",
            version.version,
            version.build,
            [...entries.keys()],
            url.host,
        );
        const core = new HostCore(
            url.href,
            entries,
            store,
            engine,
            (entry, failed) =>
                new WorkerRuntime(dispatcher, entry.runtime, failed),
            (address) => new WebSocket(address),
            emit,
            version,
        );
        await core.restore(resume);
        return core;
    }

    scope.onmessage = ({ data }) => {
        const request = object(data);
        const { callId, kind, input } = request;
        if (typeof callId !== "number" || typeof kind !== "string") return;
        let replied = false;
        const reply = (value: unknown) => {
            if (replied) return;
            scope.postMessage({ callId, value });
            replied = true;
        };
        void (async () => {
            const body = object(input);
            if (kind === "start") {
                starting ??= start(body.resume as ResumeCredential | undefined);
                return (await starting).snapshot();
            }
            if (!starting) throw new HostError("host", "宿主未初始化");
            const core = await starting;
            switch (kind) {
                case "initial":
                    return core.snapshot();
                case "command":
                    return core.command(String(body.name), object(body.input));
                case "attach": {
                    const appId = String(body.appId),
                        leaseId = String(body.leaseId);
                    const value = core.presentation(appId);
                    leases.set(leaseId, {
                        appId,
                        generation: value.snapshot.generation,
                    });
                    return value;
                }
                case "detach":
                    leases.delete(String(body.leaseId));
                    return null;
                case "app": {
                    const lease = leases.get(String(body.leaseId));
                    if (
                        !lease ||
                        core.presentation(lease.appId).snapshot.generation !==
                            lease.generation
                    )
                        throw new HostError("app", "应用租约已失效");
                    return core.appRequest(
                        lease.appId,
                        String(body.kind),
                        object(body.input),
                        reply,
                    );
                }
                default:
                    throw new HostError("host", "不支持的宿主消息");
            }
        })().then(reply, (error) => {
            if (!replied) scope.postMessage({ callId, error: message(error) });
        });
    };
}

runHostWorker();
