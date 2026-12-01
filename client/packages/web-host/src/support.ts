export class HostError extends Error {
    constructor(
        readonly kind: string,
        message: string,
    ) {
        super(message);
    }
}

export function isRecord(value: unknown): value is Record<string, unknown> {
    return !!value && typeof value === "object" && !Array.isArray(value);
}

export function object(value: unknown): Record<string, unknown> {
    return isRecord(value) ? value : {};
}

export function message(error: unknown): string {
    return error instanceof Error ? error.message : String(error);
}

export function deferred<T>() {
    let resolve!: (value: T) => void;
    let reject!: (error: unknown) => void;
    const promise = new Promise<T>((yes, no) => {
        resolve = yes;
        reject = no;
    });
    return { promise, resolve, reject };
}

export function size(value: unknown): number {
    return new TextEncoder().encode(JSON.stringify(value)).length;
}
