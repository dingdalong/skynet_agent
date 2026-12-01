import { deferred, HostError } from "./support";

export type Transition = {
    state: unknown;
    result?: unknown;
    effects?: unknown;
};

export interface BusinessRuntime {
    request(
        input: Record<string, unknown>,
        maximum: number,
    ): Promise<Transition>;
    stop(error?: Error): void;
}

export class WorkerRuntime implements BusinessRuntime {
    #worker: Worker;
    #request?: {
        reply: ReturnType<typeof deferred<Transition>>;
        timer: ReturnType<typeof setTimeout>;
        maximum: number;
    };
    #stopped = false;

    constructor(
        dispatcher: string,
        source: string,
        private readonly failed: (reason: Error) => void,
    ) {
        const url = URL.createObjectURL(
            new Blob([dispatcher, "\n;", source], { type: "text/javascript" }),
        );
        try {
            this.#worker = new Worker(url);
        } finally {
            URL.revokeObjectURL(url);
        }
        this.#worker.onmessage = ({
            data,
        }: MessageEvent<{ value?: unknown; error?: unknown }>) => {
            const request = this.#request;
            if (!request) return;
            this.#request = undefined;
            clearTimeout(request.timer);
            if (typeof data?.error === "string") {
                request.reply.reject(new HostError("runtime", data.error));
                return;
            }
            try {
                if (
                    typeof data?.value !== "string" ||
                    new TextEncoder().encode(data.value).length >
                        request.maximum
                )
                    throw new HostError("runtime", "运行时结果无效或超过上限");
                const reply = JSON.parse(data.value) as Transition;
                if (!reply || !Object.hasOwn(reply, "state"))
                    throw new HostError("runtime", "运行时没有返回状态");
                request.reply.resolve(reply);
            } catch (error) {
                request.reply.reject(error);
            }
        };
        this.#worker.onerror = () =>
            this.fail(new HostError("runtime", "业务 Worker 运行失败"));
        this.#worker.onmessageerror = () =>
            this.fail(new HostError("runtime", "无法读出业务 Worker 结果"));
    }

    request(input: Record<string, unknown>, maximum: number) {
        if (this.#stopped || this.#request)
            throw new HostError("runtime", "业务 Worker 不可用");
        const frame = JSON.stringify(input);
        const bytes = new TextEncoder().encode(frame).length;
        if (bytes > maximum)
            throw new HostError("runtime", "运行时输入超过上限");
        const reply = deferred<Transition>();
        // Match native runtimes: apps allowed large frames get the longer deadline.
        const timer = setTimeout(
            () => this.fail(new HostError("timeout", "业务运行超时")),
            maximum > 1_048_576 ? 15_000 : 2_000,
        );
        this.#request = { reply, timer, maximum };
        try {
            this.#worker.postMessage(frame);
        } catch (error) {
            this.fail(new HostError("runtime", String(error)));
        }
        return reply.promise;
    }

    private fail(error: Error) {
        if (this.#stopped) return;
        console.warn("[web-host] runtime worker", error.message);
        this.stop(error);
        this.failed(error);
    }

    stop(error: Error = new HostError("stopped", "业务 Worker 已停止")) {
        if (this.#stopped) return;
        this.#stopped = true;
        this.#worker.terminate();
        const request = this.#request;
        if (!request) return;
        this.#request = undefined;
        clearTimeout(request.timer);
        request.reply.reject(error);
    }
}
