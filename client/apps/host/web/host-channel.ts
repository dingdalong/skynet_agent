export class HostChannel {
    #id = 0;
    #waiting = new Map<
        number,
        { resolve(value: unknown): void; reject(reason: Error): void }
    >();
    #stopped = false;

    constructor(
        private readonly worker: Worker,
        onEvent: (kind: string, value: unknown) => void,
        private readonly onFailure: (error: Error) => void,
    ) {
        worker.onmessage = ({
            data,
        }: MessageEvent<{
            callId?: number;
            value?: unknown;
            kind?: string;
            error?: string;
        }>) => {
            if (typeof data.callId !== "number") {
                if (typeof data.kind === "string")
                    onEvent(data.kind, data.value);
                return;
            }
            const request = this.#waiting.get(data.callId);
            if (!request) return;
            this.#waiting.delete(data.callId);
            if (typeof data.error === "string")
                request.reject(Error(data.error));
            else request.resolve(data.value);
        };
        const fail = () => {
            this.stop();
            this.onFailure(Error("宿主 Worker 意外停止"));
        };
        worker.onerror = fail;
        worker.onmessageerror = fail;
    }

    call<T = unknown>(kind: string, input?: unknown): Promise<T> {
        return new Promise<T>((resolve, reject) => {
            if (this.#stopped || this.#waiting.size >= 128) {
                reject(Error("宿主已停止或请求过多"));
                return;
            }
            const callId = ++this.#id;
            this.#waiting.set(callId, {
                resolve: (v) => resolve(v as T),
                reject,
            });
            try {
                this.worker.postMessage({ callId, kind, input });
            } catch (error) {
                this.#waiting.delete(callId);
                reject(error);
            }
        });
    }

    stop() {
        if (this.#stopped) return;
        this.#stopped = true;
        this.worker.terminate();
        for (const request of this.#waiting.values())
            request.reject(Error("宿主已停止"));
        this.#waiting.clear();
    }
}
