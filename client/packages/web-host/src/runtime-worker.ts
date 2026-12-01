type Runtime = {
    initialState(): unknown;
    start?: (state: unknown) => unknown;
    reduce(
        state: unknown,
        command: { type: string; payload: unknown },
    ): unknown;
    actions?: Record<string, (state: unknown, input: unknown) => unknown>;
};
type Input = { type: string; state: unknown; name?: string; payload?: unknown };

export function invokeRuntime(app: Runtime, input: Input) {
    if (!app || typeof app.initialState !== "function")
        throw Error("Invalid runtime exports");
    let value;
    switch (input.type) {
        case "load": {
            const state = input.state ?? app.initialState();
            if (
                state === undefined ||
                typeof (state as { then?: unknown } | null)?.then === "function"
            )
                throw Error("Initial state must be synchronous JSON");
            value = { state, result: null };
            break;
        }
        case "start":
            value = app.start ? app.start(input.state) : { state: input.state };
            break;
        case "action": {
            if (!input.name || !Object.hasOwn(app.actions ?? {}, input.name))
                throw Error("Unknown action");
            value = app.actions![input.name](input.state, input.payload);
            break;
        }
        case "command":
            if (!input.name) throw Error("Unknown command");
            value = app.reduce(input.state, {
                type: input.name,
                payload: input.payload,
            });
            break;
        default:
            throw Error("Unknown runtime message");
    }
    if (
        !value ||
        typeof (value as { then?: unknown }).then === "function" ||
        !Object.hasOwn(value, "state")
    )
        throw Error("Reducer must return a synchronous transition");
    return JSON.stringify(value);
}

// The host loads this script before the trusted application in a classic Blob Worker.
if ("importScripts" in globalThis) {
    const scope = globalThis as unknown as {
        SkynetApp: Runtime;
        onmessage: (event: MessageEvent<string>) => void;
        postMessage(value: unknown): void;
    };
    // This is fault isolation, not a permission sandbox.
    for (const key of [
        "fetch",
        "XMLHttpRequest",
        "WebSocket",
        "importScripts",
        "Worker",
        "SharedWorker",
        "indexedDB",
    ])
        Object.defineProperty(scope, key, {
            value: undefined,
            configurable: false,
            writable: false,
        });
    const send = scope.postMessage.bind(scope);
    scope.onmessage = ({ data }) => {
        try {
            send({
                value: invokeRuntime(
                    scope.SkynetApp,
                    JSON.parse(data) as Input,
                ),
            });
        } catch (error) {
            send({
                error: error instanceof Error ? error.message : String(error),
            });
        }
    };
}
