import { HostError } from "./support";

export interface DocumentStore {
    read<T>(key: string): Promise<T | undefined>;
    write<T>(key: string, value: T): Promise<void>;
    remove?(key: string): Promise<void>;
    batch?(writes: Array<[string, unknown]>, deletes?: string[]): Promise<void>;
    close(): void;
}

export async function openDocumentStore(): Promise<DocumentStore> {
    const database = await new Promise<IDBDatabase>((resolve, reject) => {
        const request = indexedDB.open("skynet-host", 1);
        request.onupgradeneeded = () =>
            request.result.createObjectStore("documents");
        request.onerror = () => reject(request.error);
        request.onblocked = () =>
            reject(new HostError("storage", "数据库被其他页面占用"));
        request.onsuccess = () => resolve(request.result);
    });
    database.onversionchange = () => database.close();
    function operation<T>(
        mode: IDBTransactionMode,
        action: (store: IDBObjectStore) => IDBRequest<T>,
    ) {
        return new Promise<T>((resolve, reject) => {
            const transaction = database.transaction("documents", mode);
            const request = action(transaction.objectStore("documents"));
            transaction.oncomplete = () => resolve(request.result);
            transaction.onabort = () =>
                reject(
                    transaction.error ??
                        request.error ??
                        Error("数据库事务已取消"),
                );
        });
    }
    return {
        read: <T>(key: string) =>
            operation<T | undefined>("readonly", (store) => store.get(key)),
        async write(key, value) {
            await operation("readwrite", (store) => store.put(value, key));
        },
        async remove(key) {
            await operation("readwrite", (store) => store.delete(key));
        },
        async batch(writes, deletes = []) {
            await new Promise<void>((resolve, reject) => {
                const transaction = database.transaction(
                    "documents",
                    "readwrite",
                );
                const store = transaction.objectStore("documents");
                for (const [key, value] of writes) store.put(value, key);
                for (const key of deletes) store.delete(key);
                transaction.oncomplete = () => resolve();
                transaction.onabort = () =>
                    reject(transaction.error ?? Error("数据库事务已取消"));
            });
        },
        close: () => database.close(),
    };
}
