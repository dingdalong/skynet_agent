import {
    DEFAULT_GLASS_INTENSITY,
    isValidGlassIntensity,
    normalizeGlassIntensity,
    type AppSnapshot,
    type AppSummary,
    type HostAuthState,
    type HostCapabilities,
    type HostSnapshot,
    type HostTestScope,
    type Json,
    type Preferences,
    type SystemRole,
    type Workspace,
} from "@skynet/contracts";
import { fromBase64, gatewayMaxMessageBytes } from "@skynet/app-sdk/protocol";
import {
    detectSafeRasterMime,
    digest,
    INSTALLED_APPS_KEY,
    MAX_FILE_BYTES,
    MAX_MANIFEST_BYTES,
    MAX_PACKAGE_BYTES,
    MAX_PACKAGE_FILES,
    MAX_STORE_SCREENSHOT_BYTES,
    PACKAGE_KEY_PREFIX,
    safePackagePath,
    safeStoreAssetPath,
    validAppId,
    validDigest,
    verifyPackage,
    type AppEntry,
    type InstalledAppRecord,
} from "./app-catalog";
import {
    createCookieAuthClient,
    GatewaySession,
    type AuthClient,
    type GatewayEvent,
} from "./gateway-session";
import type { SocketFactory } from "./gateway-transport";
import type { DocumentStore } from "./indexed-db-store";
import { ResourceBroker } from "./resource-broker";
import { validateSchema } from "./schema";
import {
    deferred,
    HostError,
    isRecord,
    message,
    object,
    size,
} from "./support";
import {
    initialWorkspace,
    workspaceCommands,
    type WorkspaceEngine,
} from "./workspace";
import type { BusinessRuntime, Transition } from "./worker-runtime";

type Data = Record<string, unknown>;
type Saved = { state: unknown; revision: number; pendingTasks: string[] };
type Settings = Preferences & Pick<Workspace, "layouts">;

function layoutsEqual(a: Workspace["layouts"], b: Workspace["layouts"]) {
    return (
        a.wide.dock.join("\0") === b.wide.dock.join("\0") &&
        a.wide.desktop.join("\0") === b.wide.desktop.join("\0") &&
        a.narrow.dock.join("\0") === b.narrow.dock.join("\0") &&
        a.narrow.desktop.join("\0") === b.narrow.desktop.join("\0")
    );
}
type Commit = { result: unknown; revision: number };
type Reply = (value: unknown) => void;
type Job = {
    input: Data;
    reply: ReturnType<typeof deferred<Commit>>;
    onCommit?: (value: Commit) => void;
};
type RuntimeFactory = (
    app: AppEntry,
    failure: (error: Error) => void,
) => BusinessRuntime;
type HostEvent = (kind: string, value: unknown) => void;

const defaults: Preferences = {
    appearance: "system",
    wallpaper: "coast",
    reduceMotion: false,
    glassIntensity: DEFAULT_GLASS_INTENSITY,
};
const maxPending = 64;
const downloadChunkBytes = 192 * 1024;
const defaultInstallTimeouts = {
    totalMs: 120_000,
    idleMs: 30_000,
};
const TEST_SUBDOMAIN_HOST_RE = /^skynet-test-[0-9a-f]{12}-([0-9]+)\.localhost$/;

function isTestSubdomainUrl(url: string): boolean {
    try {
        return TEST_SUBDOMAIN_HOST_RE.test(new URL(url).hostname.toLowerCase());
    } catch {
        return false;
    }
}

function isLoopbackOrigin(url: string): boolean {
    try {
        const host = new URL(url).hostname
            .toLowerCase()
            .replace(/^\[|\]$/g, "");
        return (
            host === "127.0.0.1" ||
            host === "localhost" ||
            host === "::1" ||
            host.endsWith(".localhost")
        );
    } catch {
        return false;
    }
}

type InstallOperation = {
    appId: string;
    account: { key: string; generation: number };
    aborted: Error | null;
    abort(error: Error): void;
    onAbort(listener: (error: Error) => void): () => void;
    touch(): void;
    dispose(): void;
};

async function commitStore(
    store: DocumentStore,
    writes: Array<[string, unknown]>,
    deletes: string[] = [],
) {
    if (store.batch) {
        await store.batch(writes, deletes);
        return;
    }
    for (const [key, value] of writes) await store.write(key, value);
    for (const key of deletes) await store.remove?.(key);
}

function sameSet(a: readonly string[], b: readonly string[]) {
    const setA = new Set(a);
    const setB = new Set(b);
    if (setA.size !== setB.size) return false;
    for (const item of setA) if (!setB.has(item)) return false;
    return true;
}

class Actor {
    state: unknown = null;
    revision = 0;
    readonly tasks = new Map<string, symbol>();
    readonly mailbox: Job[] = [];
    ready = false;
    pumping = false;
    closing = false;
    error: string | null = null;
    transaction?: Promise<void>;

    constructor(
        readonly entry: AppEntry,
        readonly generation: number,
        readonly runtime: BusinessRuntime,
        readonly resources: ResourceBroker,
        readonly key: string,
    ) {}
}

export class HostCore {
    readonly gateway: GatewaySession;
    readonly capabilities: HostCapabilities = {
        platform: "web",
        splitView: true,
        installApplications: true,
        runtimeIsolation: "worker",
    };
    #workspace: Workspace;
    #preferences = { ...defaults };
    #actors = new Map<string, Actor>();
    #generations = new Map<string, number>();
    #sessionDefaults = new Map<string, Data>();
    #installed: Record<string, InstalledAppRecord> = {};
    #operations = new Map<string, InstallOperation>();
    #httpQueues = new Map<
        string,
        { active: number; waiters: Array<() => void> }
    >();
    #catalogAssets = new Map<
        string,
        { type: "image/png" | "image/webp" | "image/jpeg"; bytes: Uint8Array }
    >();
    #catalogAssetInflight = new Map<
        string,
        Promise<{
            type: "image/png" | "image/webp" | "image/jpeg";
            bytes: Uint8Array;
        }>
    >();
    #catalogAssetQueue = { active: 0, waiters: [] as Array<() => void> };
    #installTimeouts = defaultInstallTimeouts;
    #revision = 0;
    #account?: { key: string; generation: number };
    #accountClosing = Promise.resolve();
    #commands = Promise.resolve();
    #systemRole: SystemRole = "user";
    #permissionsRevision = 0;
    #catalogRevision = 0;
    #auth: HostAuthState = { status: "idle" };
    #testSubdomain = false;
    #testScope?: HostTestScope;
    #loggingOut = false;
    #lastUsername?: string;
    private readonly auth: AuthClient;
    private readonly hostOrigin: string;
    private readonly logInfo: (
        event: string,
        detail: Record<string, string>,
    ) => void;

    constructor(
        url: string,
        private readonly entries: Map<string, AppEntry>,
        private readonly store: DocumentStore,
        private readonly workspaceEngine: Pick<WorkspaceEngine, "apply">,
        private readonly makeRuntime: RuntimeFactory,
        private readonly makeSocket: SocketFactory,
        private readonly emit: HostEvent,
        private readonly version: { version: string; build: string },
        auth?: AuthClient,
        options?: {
            installed?: Record<string, InstalledAppRecord>;
            installTimeouts?: { totalMs: number; idleMs: number };
            testSubdomain?: boolean;
            fetcher?: typeof fetch;
            logInfo?: (event: string, detail: Record<string, string>) => void;
        },
    ) {
        this.hostOrigin = url;
        this.auth = auth ?? createCookieAuthClient(url, options?.fetcher);
        this.logInfo =
            options?.logInfo ??
            ((event, detail) => console.info("[web-host]", event, detail));
        this.#testSubdomain = options?.testSubdomain ?? isTestSubdomainUrl(url);
        this.#installed = options?.installed ? { ...options.installed } : {};
        if (options?.installTimeouts)
            this.#installTimeouts = options.installTimeouts;
        this.#workspace = initialWorkspace(this.known());
        this.gateway = new GatewaySession(
            url,
            makeSocket,
            this.auth,
            (event) => this.onGatewayEvent(event),
            options?.fetcher,
        );
        this.logInfo("versions.init", {
            host: this.fullVersion(this.version.version, this.version.build),
            apps: this.localVersionsSummary(),
        });
    }

    private fullVersion(version?: string, build?: string): string {
        const cleanVersion = version?.trim() ?? "";
        if (!cleanVersion) return "unreported";
        const cleanBuild = build?.trim() ?? "";
        return cleanBuild ? `${cleanVersion}+${cleanBuild}` : cleanVersion;
    }

    private localVersionsSummary(): string {
        return [...this.entries.values()]
            .sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
            .map(
                (entry) =>
                    `${entry.id}=${this.fullVersion(entry.version, entry.build)}`,
            )
            .join(",");
    }

    private async withAppHttpSlot<T>(
        appId: string,
        task: () => Promise<T>,
    ): Promise<T> {
        let state = this.#httpQueues.get(appId);
        if (!state) {
            state = { active: 0, waiters: [] };
            this.#httpQueues.set(appId, state);
        }
        // 直接槽位移交：占槽或排队由同一轮同步记账，唤醒后直接接手槽位，避免微任务空窗插队或误删新队列。
        if (state.active < 3) {
            state.active += 1;
        } else {
            await new Promise<void>((resolve) => {
                state.waiters.push(resolve);
            });
        }
        try {
            return await task();
        } finally {
            const next = state.waiters.shift();
            if (next) {
                next();
            } else {
                state.active -= 1;
                if (
                    state.active === 0 &&
                    this.#httpQueues.get(appId) === state
                ) {
                    this.#httpQueues.delete(appId);
                }
            }
        }
    }

    private broadcastGateway(payload: Data) {
        for (const actor of this.#actors.values()) {
            if (actor.entry.permissions.includes("gateway"))
                this.internal(actor, "$gateway", payload);
        }
    }

    private onGatewayEvent(event: GatewayEvent) {
        if (event.kind === "rejected") {
            if (!this.#loggingOut) {
                this.#lastUsername = undefined;
                this.#auth = this.#testSubdomain
                    ? {
                          status: "test_expired",
                          url: this.gateway.url,
                          message:
                              event.message ||
                              "测试会话已失效，请回应用中心重新打开测试版",
                      }
                    : {
                          status: "idle",
                          url: this.gateway.url,
                          message: event.message,
                      };
            }
            void this.endAccount();
            return;
        }
        if (event.kind === "offline") {
            this.broadcastGateway({
                kind: "status",
                status: "offline",
                message: event.message,
            });
            return;
        }
        if (event.kind === "online") {
            if (!this.#testScope) void this.refreshRole();
            this.broadcastGateway({ kind: "status", status: "online" });
            return;
        }
        if (event.kind === "notification") {
            const actor = this.#actors.get(event.app);
            if (actor && actor.entry.permissions.includes("gateway")) {
                this.internal(actor, "$gateway", {
                    kind: "notification",
                    app: event.app,
                    data: event.data,
                });
            }
            return;
        }
        if (event.name === "UserManagementChangedNtf") void this.refreshRole();
        if (
            event.name === "AppCenterChangedNtf" ||
            event.name === "UserManagementChangedNtf"
        ) {
            ++this.#catalogRevision;
            for (const actor of this.#actors.values()) this.publishApp(actor);
            const catalog = this.#actors.get("app-center");
            if (catalog) this.internal(catalog, "$appCatalog", {});
            this.broadcastGateway({
                kind: "notification",
                app: event.app,
                data: event.data,
            });
        }
    }

    private known() {
        return new Set(this.entries.keys());
    }
    private report(kind: string, error: unknown, appId?: string) {
        console.warn("[web-host]", kind, appId ?? "", message(error));
    }

    private summary(): AppSummary[] {
        return [...this.entries.values()]
            .sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
            .map((entry) => this.summaryOf(entry));
    }

    private summaryOf(entry: AppEntry): AppSummary {
        const actor = this.#actors.get(entry.id);
        return {
            id: entry.id,
            name: entry.name,
            version: entry.version,
            build: entry.build,
            source: entry.source ?? "builtin",
            ...(entry.distributor ? { distributor: entry.distributor } : {}),
            digest: entry.digest,
            size: entry.size,
            description: entry.description,
            ...(entry.category ? { category: entry.category } : {}),
            ...(entry.introduction ? { introduction: entry.introduction } : {}),
            ...(entry.releaseNotes ? { releaseNotes: entry.releaseNotes } : {}),
            ...(entry.icon ? { icon: entry.icon } : {}),
            ...(entry.screenshots ? { screenshots: entry.screenshots } : {}),
            networkOrigins: entry.networkOrigins,
            permissions: entry.permissions,
            actions: entry.actions,
            pid: 0,
            status: actor?.error
                ? "failed"
                : actor?.ready
                  ? "running"
                  : actor
                    ? "starting"
                    : "stopped",
            ...(actor?.error ? { error: actor.error } : {}),
        };
    }

    snapshot(): HostSnapshot {
        return {
            user: this.#account ? (this.gateway.user ?? null) : null,
            auth: this.#auth,
            testScope: this.#account ? (this.#testScope ?? null) : null,
            revision: this.#revision,
            workspace: this.#workspace,
            preferences: this.#preferences,
            apps: this.summary(),
            capabilities: this.capabilities,
        };
    }

    private publish() {
        ++this.#revision;
        this.emit("workspace", this.snapshot());
    }

    private appSnapshot(actor: Actor): AppSnapshot {
        const snapshot: AppSnapshot = {
            appId: actor.entry.id,
            generation: actor.generation,
            revision: actor.revision,
            state: actor.state as Json,
            error: actor.error,
            apps: this.summary(),
            preferences: this.#preferences,
            user: actor.entry.permissions.includes("user.identity")
                ? this.gateway.user
                : undefined,
            capabilities: this.capabilities,
        };
        if (actor.entry.id === "settings") {
            snapshot.systemRole = this.#systemRole;
            snapshot.permissionsRevision = this.#permissionsRevision;
            snapshot.about = {
                clientVersion: this.version.version,
                build: this.version.build,
                gatewayVersion: this.gateway.version ?? "",
                catalogRevision: this.#catalogRevision,
            };
        }
        return snapshot;
    }

    presentation(id: string) {
        const actor = this.#actors.get(id);
        if (!actor || actor.closing || !this.#account)
            throw new HostError("app", "应用视图已失效");
        return {
            html: actor.entry.html,
            styles: actor.entry.styles ?? "",
            source: actor.entry.source ?? "builtin",
            ...(actor.entry.assets ? { assets: actor.entry.assets } : {}),
            name: actor.entry.name,
            snapshot: this.appSnapshot(actor),
        };
    }

    private publishApp(actor: Actor) {
        this.emit("app", this.appSnapshot(actor));
    }

    async restore(testTicket?: string) {
        this.#auth = { status: "restoring" };
        this.publish();
        try {
            const trimmedTicket =
                typeof testTicket === "string" ? testTicket.trim() : "";
            const result =
                trimmedTicket && this.auth.redeemTestTicket
                    ? await this.auth.redeemTestTicket(trimmedTicket)
                    : await this.auth.resume();
            if (result.ok) {
                await this.startAccount(
                    result.username,
                    result.userId,
                    result.gatewayVersion,
                    result.testScope,
                );
                return;
            }
            if (this.#testSubdomain) {
                if (result.state === "none" || result.state === "rejected") {
                    this.#lastUsername = undefined;
                    this.#auth = {
                        status: "test_expired",
                        url: this.gateway.url,
                        message:
                            result.message ??
                            "测试会话已失效，请回应用中心重新打开测试版",
                    };
                } else {
                    this.#auth = {
                        status: "retry",
                        url: this.gateway.url,
                        username: this.#lastUsername,
                        message:
                            result.message ?? "暂时无法连接服务器，请稍后重试",
                        testSubdomain: true,
                    };
                }
                this.publish();
                return;
            }
            if (result.state === "none") {
                this.#auth = { status: "idle" };
            } else if (result.state === "rejected") {
                this.#lastUsername = undefined;
                this.#auth = {
                    status: "idle",
                    url: this.gateway.url,
                    message: result.message,
                };
            } else {
                this.#auth = {
                    status: "retry",
                    url: this.gateway.url,
                    username: this.#lastUsername,
                    message: result.message ?? "暂时无法连接服务器，请稍后重试",
                };
            }
            this.publish();
        } catch (error) {
            if (error instanceof HostError && error.kind === "rejected") {
                this.#lastUsername = undefined;
                this.#auth = this.#testSubdomain
                    ? {
                          status: "test_expired",
                          url: this.gateway.url,
                          message: message(error),
                      }
                    : {
                          status: "idle",
                          url: this.gateway.url,
                          message: message(error),
                      };
            } else {
                this.#auth = {
                    status: "retry",
                    url: this.gateway.url,
                    username: this.#lastUsername,
                    message: message(error),
                    testSubdomain: this.#testSubdomain || undefined,
                };
            }
            this.report("restore", error);
            this.publish();
        }
    }

    private async startAccount(
        username: string,
        userId: string,
        gatewayVersion: string,
        testScope?: HostTestScope,
    ) {
        await this.#accountClosing;
        await this.gateway.connect(username, userId, gatewayVersion);
        const user = this.gateway.user;
        const generation = this.gateway.generation;
        try {
            if (!user) throw new HostError("network", "登录连接已中断");
            const key =
                "accounts/" +
                (await digest(
                    new TextEncoder().encode(user.url + "\0" + user.userId),
                ));
            const saved = await this.store.read<Settings>(key + "/preferences");
            if (generation !== this.gateway.generation)
                throw new HostError("network", "登录连接已中断");
            this.#account = { key, generation };
            this.#testScope = testScope;
            this.#lastUsername = username;
            this.#auth = { status: "idle" };
            this.#preferences = saved
                ? {
                      appearance: saved.appearance,
                      wallpaper: saved.wallpaper,
                      reduceMotion: saved.reduceMotion,
                      glassIntensity: normalizeGlassIntensity(
                          saved.glassIntensity,
                      ),
                  }
                : { ...defaults };
            this.#workspace = initialWorkspace(this.known(), saved);
            this.logInfo("versions.connected", {
                host: this.fullVersion(
                    this.version.version,
                    this.version.build,
                ),
                gateway: this.gateway.version?.trim() || "unreported",
                apps: this.localVersionsSummary(),
            });
            this.publish();
            if (testScope) {
                void this.launchTestScopeApp(testScope.appId, this.#account);
            } else {
                void this.refreshRole();
            }
        } catch (error) {
            this.gateway.close();
            throw error;
        }
    }

    private async launchTestScopeApp(
        appId: string,
        account: { key: string; generation: number },
    ) {
        try {
            const { catalog } = await this.catalog();
            if (this.#account !== account) return;
            const entry = catalog.find((item) => item.app_id === appId);
            const client =
                entry && isRecord(entry.client)
                    ? (entry.client as Record<string, unknown>)
                    : null;
            if (!client || typeof client.digest !== "string") {
                throw new HostError(
                    "app",
                    "测试版应用尚未就绪，请稍后刷新重试",
                );
            }
            const pkgDigest = client.digest;
            const currentDigest = this.entries.get(appId)?.digest ?? "";
            if (currentDigest !== pkgDigest) {
                const permissions = Array.isArray(client.permissions)
                    ? client.permissions.filter(
                          (item): item is string => typeof item === "string",
                      )
                    : [];
                const networkOrigins = Array.isArray(client.network_origins)
                    ? client.network_origins.filter(
                          (item): item is string => typeof item === "string",
                      )
                    : [];
                await this.installPackageFromCatalog(
                    appId,
                    pkgDigest,
                    currentDigest,
                    permissions,
                    networkOrigins,
                );
            }
            if (this.#account !== account) return;
            await this.command("open", { appId });
        } catch (error) {
            if (this.#account !== account) return;
            this.report("test-launch", error, appId);
            this.#auth = {
                status: "test_expired",
                url: this.gateway.url,
                message: message(error),
            };
            this.gateway.close();
            void this.endAccount();
        }
    }

    private async refreshRole() {
        const account = this.#account;
        if (!account) return;
        try {
            const { system_role: role } = await this.gateway.request(
                "UserManagementSelfReq",
                {},
            );
            if (this.#account !== account) return;
            if (role === "user" || role === "admin" || role === "super_admin")
                this.#systemRole = role;
            ++this.#permissionsRevision;
            for (const actor of this.#actors.values()) this.publishApp(actor);
        } catch (error) {
            if (account === this.#account) this.report("system-role", error);
        }
    }

    private endAccount() {
        // Invalidate callbacks synchronously, then wait for already-started transactions.
        this.#account = undefined;
        this.#testScope = undefined;
        this.#catalogAssets.clear();
        this.#catalogAssetInflight.clear();
        for (const op of [...this.#operations.values()])
            op.abort(new HostError("lease", "安装请求已过期"));
        const previous = this.#accountClosing;
        const closing = [...this.#actors.values()].map((actor) =>
            this.stopActor(actor),
        );
        this.#accountClosing = Promise.allSettled([previous, ...closing]).then(
            () => {
                this.#sessionDefaults.clear();
            },
        );
        this.#systemRole = "user";
        this.#workspace = initialWorkspace(this.known());
        this.#preferences = { ...defaults };
        this.publish();
        return this.#accountClosing;
    }

    command(name: string, input: Data) {
        return this.serialize(() => this.applyCommand(name, input));
    }

    private serialize<T>(run: () => Promise<T>) {
        const result = this.#commands.then(run);
        this.#commands = result.then(
            () => {},
            () => {},
        );
        return result;
    }

    private async applyCommand(name: string, input: Data) {
        if (name === "auth.retry") {
            if (this.#account) return this.snapshot();
            await this.restore();
            return this.snapshot();
        }
        if (name === "auth.forget") {
            if (this.#account) return this.snapshot();
            await this.auth.logout();
            this.#lastUsername = undefined;
            this.#auth = this.#testSubdomain
                ? {
                      status: "test_expired",
                      url: this.gateway.url,
                      message: "测试会话已结束，请回应用中心重新打开测试版",
                  }
                : { status: "idle" };
            this.publish();
            return this.snapshot();
        }
        if (["login", "register", "registration.status"].includes(name)) {
            if (input.url !== this.gateway.url)
                throw new HostError("network", "Web 只能连接当前页面的网关");
            if (name === "registration.status") return this.auth.status();
            if (
                typeof input.username !== "string" ||
                typeof input.password !== "string"
            )
                throw new HostError("login", "请填写用户名和密码");
            if (
                input.rememberMe !== undefined &&
                typeof input.rememberMe !== "boolean"
            )
                throw new HostError("login", "rememberMe 必须是布尔值");
            const rememberMe = input.rememberMe ?? true;
            const auth =
                name === "register"
                    ? await this.auth.register(
                          input.username,
                          input.password,
                          typeof input.bootstrapKey === "string"
                              ? input.bootstrapKey
                              : "",
                          rememberMe,
                      )
                    : await this.auth.login(
                          input.username,
                          input.password,
                          rememberMe,
                      );
            if (!auth.ok)
                throw new HostError(
                    auth.state === "unavailable" ? "unavailable" : "rejected",
                    auth.message ?? "账号操作未完成",
                );
            await this.startAccount(
                auth.username,
                auth.userId,
                auth.gatewayVersion,
            );
            return this.snapshot();
        }
        const account = this.#account;
        if (!account) throw new HostError("login", "请先登录");
        if (name === "logout") {
            this.#loggingOut = true;
            this.gateway.setPaused(true);
            try {
                await this.auth.logout();
                this.#lastUsername = undefined;
                this.#auth = this.#testSubdomain
                    ? {
                          status: "test_expired",
                          url: this.gateway.url,
                          message: "测试会话已退出，请回应用中心重新打开测试版",
                      }
                    : { status: "idle" };
                this.gateway.close();
                await this.endAccount();
            } catch (error) {
                this.gateway.setPaused(false);
                if (!this.gateway.user) {
                    this.#auth = {
                        status: "retry",
                        url: this.gateway.url,
                        username: this.#lastUsername,
                        message: message(error),
                        testSubdomain: this.#testSubdomain || undefined,
                    };
                    this.publish();
                }
                throw error;
            } finally {
                this.#loggingOut = false;
            }
            return this.snapshot();
        }
        const id = typeof input.appId === "string" ? input.appId : "";
        if (name === "recover") {
            const old = this.#actors.get(id);
            if (!old?.error) return this.snapshot();
            if (old) await this.stopActor(old);
            if (this.#account !== account)
                throw new HostError("login", "会话已结束");
            this.ensureActor(id);
            return this.snapshot();
        }
        if (!(workspaceCommands as readonly string[]).includes(name))
            throw new HostError("command", "不支持的工作区操作");
        // 测试子域仅承载目标测试应用，忽略返回桌面/后台/关闭/分屏等切换命令，避免落入空载入态。
        if (this.#testScope) {
            if (
                [
                    "home",
                    "overview",
                    "close",
                    "split",
                    "resize",
                    "collapse",
                ].includes(name) ||
                ((name === "open" || name === "restore") &&
                    id !== this.#testScope.appId)
            ) {
                return this.snapshot();
            }
        }
        if (
            !this.capabilities.splitView &&
            ["split", "resize", "collapse"].includes(name)
        )
            throw new HostError("capability", "当前宿主不支持分屏");
        const next = this.workspaceEngine.apply(
            this.#workspace,
            name,
            input,
            this.known(),
        );
        if (name === "close") {
            const actor = this.#actors.get(id);
            if (actor) await this.stopActor(actor);
        }
        if (this.#account !== account)
            throw new HostError("login", "会话已结束");
        if (!layoutsEqual(next.layouts, this.#workspace.layouts)) {
            await this.store.write(account.key + "/preferences", {
                ...this.#preferences,
                layouts: next.layouts,
            });
            if (this.#account !== account)
                throw new HostError("login", "会话已结束");
        }
        this.#workspace = next;
        if (["open", "restore", "split"].includes(name)) this.ensureActor(id);
        this.publish();
        return this.snapshot();
    }

    private isCurrent(actor: Actor) {
        return (
            !actor.closing &&
            !actor.error &&
            this.#actors.get(actor.entry.id) === actor &&
            this.#account?.generation === this.gateway.generation
        );
    }

    private requireCurrent(actor: Actor) {
        if (!this.isCurrent(actor))
            throw new HostError("generation", "应用代次已结束");
    }

    private ensureActor(id: string) {
        const existing = this.#actors.get(id),
            entry = this.entries.get(id);
        if (existing) return existing;
        const account = this.#account,
            user = this.gateway.user;
        if (!account || !user || !entry || this.#actors.size >= 16)
            throw new HostError("app", "应用不可用或已达到运行上限");
        const generation = (this.#generations.get(id) ?? 0) + 1;
        this.#generations.set(id, generation);
        const actor: Actor = new Actor(
            entry,
            generation,
            this.makeRuntime(entry, (error) => this.failActor(actor, error)),
            new ResourceBroker(
                this.gateway.socketUrl,
                this.makeSocket,
                (event) => this.internal(actor, "$resource", event),
                entry.networkOrigins,
                this.hostOrigin,
            ),
            account.key + "/state/" + (entry.stateKey ?? id),
        );
        this.#actors.set(id, actor);
        this.publish();
        void this.startActor(actor, user);
        return actor;
    }

    private async startActor(
        actor: Actor,
        user: NonNullable<GatewaySession["user"]>,
    ) {
        try {
            const saved = await this.store.read<Saved>(actor.key);
            this.requireCurrent(actor);
            const ids = saved?.pendingTasks ?? [];
            // Keep interrupted ids durable until the app has committed $interrupted.
            for (const id of ids) actor.tasks.set(id, Symbol());
            actor.revision = saved?.revision ?? 0;
            const defaults = actor.entry.defaults;
            const state =
                isRecord(saved?.state) && Object.keys(defaults).length
                    ? {
                          ...saved.state,
                          ...defaults,
                          ...this.#sessionDefaults.get(actor.entry.id),
                      }
                    : (saved?.state ?? null);
            await this.transition(actor, { type: "load", state });
            if (ids.length) {
                for (const id of ids) actor.tasks.delete(id);
                await this.transition(actor, {
                    type: "command",
                    name: "$interrupted",
                    payload: { tasks: ids },
                });
            }
            await this.transition(actor, { type: "start" });
            if (actor.entry.permissions.includes("user.identity"))
                await this.transition(actor, {
                    type: "command",
                    name: "$user",
                    payload: user,
                });
            if (actor.entry.permissions.includes("gateway"))
                await this.transition(actor, {
                    type: "command",
                    name: "$gateway",
                    payload: {
                        kind: "status",
                        status: this.gateway.isOnline ? "online" : "offline",
                    },
                });
            this.requireCurrent(actor);
            actor.ready = true;
            this.publishApp(actor);
            this.publish();
            void this.pump(actor);
        } catch (error) {
            if (this.isCurrent(actor)) this.failActor(actor, error);
        }
    }

    private failActor(actor: Actor, error: unknown) {
        if (
            actor.closing ||
            this.#actors.get(actor.entry.id) !== actor ||
            actor.error
        )
            return;
        actor.error = message(error);
        actor.runtime.stop();
        actor.resources.close();
        for (const pending of actor.mailbox.splice(0))
            pending.reply.reject(error);
        this.report("app", error, actor.entry.id);
        this.publishApp(actor);
        this.publish();
    }

    private async stopActor(actor: Actor) {
        actor.closing = true;
        const error = new HostError("stopped", "应用已关闭");
        actor.runtime.stop(error);
        actor.resources.close();
        for (const pending of actor.mailbox.splice(0))
            pending.reply.reject(error);
        await actor.transaction?.catch(() => {});
        if (this.#actors.get(actor.entry.id) === actor)
            this.#actors.delete(actor.entry.id);
    }

    private enqueue(
        actor: Actor,
        input: Data,
        onCommit?: (value: Commit) => void,
    ) {
        this.requireCurrent(actor);
        if (actor.mailbox.length >= maxPending)
            throw new HostError("limit", "应用邮箱已满");
        const reply = deferred<Commit>();
        actor.mailbox.push({ input, reply, onCommit });
        void this.pump(actor);
        return reply.promise;
    }

    // Like the native mailbox, an undeliverable host event fails only that event.
    // pump() already reports failed transitions, so only enqueue failures are logged here.
    private internal(actor: Actor, name: string, payload: Data) {
        if (!this.isCurrent(actor)) return;
        try {
            void this.enqueue(actor, { type: "command", name, payload }).catch(
                () => {},
            );
        } catch (error) {
            this.report(name, error, actor.entry.id);
        }
    }

    private async pump(actor: Actor) {
        if (actor.pumping || !actor.ready) return;
        actor.pumping = true;
        try {
            while (this.isCurrent(actor) && actor.mailbox.length) {
                const job = actor.mailbox.shift()!;
                try {
                    await this.transition(actor, job.input, (value) => {
                        job.reply.resolve(value);
                        job.onCommit?.(value);
                    });
                } catch (error) {
                    if (this.isCurrent(actor))
                        this.report(
                            "transition " + String(job.input.name ?? ""),
                            error,
                            actor.entry.id,
                        );
                    job.reply.reject(error);
                }
            }
        } finally {
            actor.pumping = false;
        }
    }

    private async transition(
        actor: Actor,
        input: Data,
        reply?: (value: Commit) => void,
    ) {
        this.requireCurrent(actor);
        const maximum =
            actor.entry.permissions.includes("gateway") ||
            actor.entry.id === "agent"
                ? 1_048_576 + 4 * gatewayMaxMessageBytes
                : 1_048_576;
        const value: Transition = await actor.runtime.request(
            { state: actor.state, ...input },
            maximum,
        );
        this.requireCurrent(actor);
        if (input.type === "action") {
            const definition = this.action(actor.entry, String(input.name));
            validateSchema(value.result ?? null, object(definition.output));
        }
        const effects = value.effects ?? [];
        if (!Array.isArray(effects) || effects.length > 16)
            throw new HostError("effects", "运行时效果数无效");
        const tasks = new Map(actor.tasks);
        const queued = effects.map((raw: unknown) => {
            const effect = object(raw),
                id = effect.id,
                kind = effect.kind;
            if (
                typeof id !== "string" ||
                !id ||
                id.length > 128 ||
                tasks.has(id) ||
                typeof kind !== "string"
            )
                throw new HostError("effects", "运行时效果无效或重复");
            const token = Symbol();
            tasks.set(id, token);
            return { id, kind, input: object(effect.input), token };
        });
        if (tasks.size > maxPending)
            throw new HostError("limit", "应用任务已满");
        const stored = { ...object(value.state) };
        const page: Data = {};
        for (const key of Object.keys(actor.entry.defaults)) {
            if (Object.hasOwn(stored, key)) page[key] = stored[key];
            delete stored[key];
        }
        const next: Saved = {
            state: isRecord(value.state) ? stored : value.state,
            revision: actor.revision + 1,
            pendingTasks: [...tasks.keys()],
        };
        if (size(next) > maximum)
            throw new HostError("storage", "应用状态超过保存上限");
        const transaction = this.store.write(actor.key, next);
        actor.transaction = transaction;
        try {
            await transaction;
        } finally {
            if (actor.transaction === transaction)
                actor.transaction = undefined;
        }
        const response = {
            result: value.result ?? null,
            revision: next.revision,
        };
        // Closing after a transaction began preserves the durable result, but never starts its effects.
        if (!this.isCurrent(actor)) {
            reply?.(response);
            return;
        }
        actor.state = value.state;
        actor.revision = next.revision;
        // Completions and cancellations during the write already removed their ids.
        for (const { id, token } of queued) actor.tasks.set(id, token);
        this.#sessionDefaults.set(actor.entry.id, page);
        reply?.(response);
        this.publishApp(actor);
        for (const effect of queued) this.perform(actor, effect);
    }

    private perform(
        actor: Actor,
        effect: { id: string; kind: string; input: Data; token: symbol },
    ) {
        const { id, kind, input, token } = effect;
        // As on native, the first completion or cancellation ends the task.
        const deliver = (payload: Data) => {
            if (!this.isCurrent(actor) || actor.tasks.get(id) !== token) return;
            actor.tasks.delete(id);
            this.internal(actor, "$effect", { id, ...payload });
        };
        void (async () => {
            if (kind === "timer.wait")
                return actor.resources.request(kind, input);
            if (kind === "apps.call")
                return this.callAction(
                    actor,
                    input.target,
                    input.name,
                    input.input,
                );
            if (kind === "gateway.request") {
                if (!actor.entry.permissions.includes("gateway"))
                    throw new HostError("permission", "应用没有该宿主权限");
                if (typeof input.data !== "string" || !input.data)
                    throw new HostError("protocol", "网关请求负载无效");
                return this.gateway.sendAppRequest(actor.entry.id, input.data);
            }
            if (
                ["socket.open", "socket.send", "socket.close"].includes(kind) &&
                actor.entry.permissions.includes("network")
            )
                return actor.resources.request(kind, input);
            throw new HostError("capability", "不支持的宿主能力");
        })().then(
            (value) => deliver({ value }),
            (error) => {
                if (this.isCurrent(actor))
                    this.report(kind, error, actor.entry.id);
                deliver({ error: message(error) });
            },
        );
    }

    async appRequest(
        appId: string,
        kind: string,
        input: Data,
        reply?: Reply,
        isLeaseActive?: () => boolean,
    ) {
        const actor = this.#actors.get(appId);
        if (!actor || actor.closing || !this.#account)
            throw new HostError("app", "应用租约已失效");
        switch (kind) {
            case "snapshot":
                return this.appSnapshot(actor);
            case "action": {
                const resultOnly = ({ result }: Commit) => ({ result });
                const committed = await this.callAction(
                    actor,
                    input.target,
                    input.name,
                    input.input,
                    reply ? (value) => reply(resultOnly(value)) : undefined,
                );
                return resultOnly(committed);
            }
            case "preferences.set":
                this.permission(actor, "host.preferences");
                return this.serialize(() => this.savePreferences(actor, input));
            case "apps.install":
                this.permission(actor, "host.apps");
                return this.installCatalogApp(actor, input, isLeaseActive);
            case "apps.remove":
                this.permission(actor, "host.apps");
                return this.serialize(() =>
                    this.removeCatalogApp(actor, input),
                );
            case "apps.open":
                this.permission(actor, "host.apps");
                return this.serialize(async () => {
                    this.requireCurrent(actor);
                    await this.applyCommand("open", input);
                    return {};
                });
            case "apps.openTest": {
                this.permission(actor, "host.apps");
                const target = input.appId;
                if (typeof target !== "string" || !validAppId(target))
                    throw new HostError("app", "应用 ID 无效");
                if (
                    input.asAdmin !== undefined &&
                    typeof input.asAdmin !== "boolean"
                )
                    throw new HostError("app", "asAdmin 必须是布尔值");
                if (!isLoopbackOrigin(this.gateway.url))
                    throw new HostError(
                        "capability",
                        "外网单域名部署暂不支持在远程浏览器打开独立测试版（Agent 集群内浏览器自测仍正常可用）",
                    );
                const asAdmin = input.asAdmin ?? true;
                const res = await this.gateway.request("AppCenterOpenTestReq", {
                    app_id: target,
                    as_admin: asAdmin,
                });
                const testUrl = res.test_url;
                if (typeof testUrl !== "string" || !testUrl)
                    throw new HostError("app", "服务端未返回有效测试链接");
                let parsedUrl: URL;
                try {
                    parsedUrl = new URL(testUrl);
                } catch {
                    throw new HostError("app", "服务端返回的测试链接无效");
                }
                const hostMatch = TEST_SUBDOMAIN_HOST_RE.exec(
                    parsedUrl.hostname.toLowerCase(),
                );
                const actualPort = parsedUrl.port
                    ? Number(parsedUrl.port)
                    : parsedUrl.protocol === "https:"
                      ? 443
                      : 80;
                if (
                    (parsedUrl.protocol !== "http:" &&
                        parsedUrl.protocol !== "https:") ||
                    parsedUrl.username ||
                    parsedUrl.password ||
                    !hostMatch ||
                    Number(hostMatch[1]) !== actualPort
                ) {
                    throw new HostError("app", "服务端返回的测试链接无效");
                }
                return { __hostOpenUrl: testUrl };
            }
            case "settings.onlineVersions": {
                this.requireApp(actor, "settings");
                const online = (await this.catalog()).catalog.filter(
                    (item) => item.online === true,
                );
                const onlineSummary = [...online]
                    .sort((a, b) =>
                        String(a.app_id ?? "").localeCompare(
                            String(b.app_id ?? ""),
                        ),
                    )
                    .map(
                        (item) =>
                            `${String(item.app_id ?? "")}=${String(item.version ?? "").trim() || "unreported"}`,
                    )
                    .join(",");
                this.logInfo("versions.online", {
                    host: this.fullVersion(
                        this.version.version,
                        this.version.build,
                    ),
                    gateway: this.gateway.version?.trim() || "unreported",
                    online: onlineSummary,
                });
                return { online };
            }
            case "user-management.list":
            case "user-management.create":
            case "user-management.setPermissions":
            case "user-management.registration":
            case "user-management.setRegistration": {
                this.requireApp(actor, "settings");
                const name = kind.slice("user-management.".length);
                return this.gateway.request(
                    "UserManagement" +
                        name[0].toUpperCase() +
                        name.slice(1) +
                        "Req",
                    input,
                );
            }
            case "infrastructure.get":
            case "infrastructure.test":
            case "infrastructure.saveGitea": {
                this.requireApp(actor, "settings");
                const map: Record<string, string> = {
                    "infrastructure.get": "AppCenterInfraGetReq",
                    "infrastructure.test": "AppCenterInfraTestReq",
                    "infrastructure.saveGitea": "AppCenterInfraSaveGiteaReq",
                };
                return this.gateway.request(map[kind], input);
            }
            case "app-center.asset": {
                this.requireApp(actor, "app-center");
                const targetId =
                    typeof input.appId === "string" ? input.appId : "";
                const targetDigest =
                    typeof input.digest === "string" ? input.digest : "";
                const assetPath =
                    typeof input.path === "string" ? input.path : "";
                return this.fetchCatalogAsset(
                    targetId,
                    targetDigest,
                    assetPath,
                );
            }
            case "host.appIcon": {
                this.requireCurrent(actor);
                if (
                    (actor.entry.source ?? "builtin") !== "builtin" ||
                    (actor.entry.id !== "settings" &&
                        actor.entry.id !== "app-center")
                ) {
                    throw new HostError("permission", "应用没有该宿主权限");
                }
                const targetId =
                    typeof input.appId === "string" ? input.appId : "";
                const targetDigest =
                    typeof input.digest === "string" && input.digest
                        ? input.digest
                        : undefined;
                if (
                    !validAppId(targetId) ||
                    (targetDigest && !validDigest(targetDigest))
                ) {
                    throw new HostError("package", "应用图标参数无效");
                }
                return this.installedAppIcon(targetId, targetDigest) ?? {};
            }
            case "app-center.list":
            case "app-center.createApp":
            case "app-center.reviewCreate":
            case "app-center.reviewTestQuota":
            case "app-center.removeTest":
            case "app-center.set":
            case "app-center.review":
            case "app-center.remove":
            case "app-center.settingsSet":
            case "app-center.testSettingsSet":
            case "app-center.runAiReview": {
                this.requireApp(actor, "app-center");
                if (kind === "app-center.list") return this.catalog();
                const name = kind.slice("app-center.".length);
                return this.gateway.request(
                    "AppCenter" + name[0].toUpperCase() + name.slice(1) + "Req",
                    input,
                );
            }
            case "view.error":
                this.report(
                    "view",
                    String(input.message ?? "应用表现失败"),
                    appId,
                );
                return {};
            case "http.request": {
                this.permission(actor, "gateway");
                const method =
                    typeof input.method === "string" ? input.method : "GET";
                const path = typeof input.path === "string" ? input.path : "";
                const body =
                    typeof input.body === "string" ? input.body : undefined;
                const headers = isRecord(input.headers)
                    ? input.headers
                    : undefined;
                return this.withAppHttpSlot(appId, () =>
                    this.gateway.appHttpRequest(appId, {
                        method,
                        path,
                        body,
                        headers,
                    }),
                );
            }
            case "http.upload": {
                this.permission(actor, "gateway");
                const path = typeof input.path === "string" ? input.path : "";
                const file = input.file;
                if (!(file instanceof Blob)) {
                    throw new HostError("http", "缺少有效的上传文件");
                }
                const headers = isRecord(input.headers)
                    ? input.headers
                    : undefined;
                return this.withAppHttpSlot(appId, () =>
                    this.gateway.appHttpRequest(appId, {
                        method: "POST",
                        path,
                        body: file,
                        headers,
                    }),
                );
            }
            case "http.assetUrl": {
                this.permission(actor, "gateway");
                const path = typeof input.path === "string" ? input.path : "";
                return this.withAppHttpSlot(appId, () =>
                    this.gateway.appHttpAsset(appId, path),
                );
            }
            case "http.download": {
                this.permission(actor, "gateway");
                const path = typeof input.path === "string" ? input.path : "";
                const rawName =
                    typeof input.filename === "string" ? input.filename : "";
                const safeFilename =
                    rawName
                        .replace(/[/\\<>:"|?*\x00-\x1f\x7f]/g, "_")
                        .trim()
                        .replace(/^\.+$/, "")
                        .slice(0, 200) || "download";
                const downloadPath = this.gateway.appHttpDownloadPath(
                    appId,
                    path,
                );
                return {
                    __hostDownloadPath: downloadPath,
                    filename: safeFilename,
                };
            }
            case "command":
                if (
                    typeof input.name !== "string" ||
                    input.name.startsWith("$")
                )
                    throw new HostError("command", "不能调用宿主保留消息");
                return this.enqueue(
                    actor,
                    {
                        type: "command",
                        name: input.name,
                        payload: input.payload,
                    },
                    reply,
                );
            case "task.cancel": {
                const id = input.taskId;
                if (typeof id !== "string" || !actor.tasks.has(id))
                    throw new HostError("task", "任务已结束");
                const cancelled = this.enqueue(
                    actor,
                    {
                        type: "command",
                        name: "$effect",
                        payload: { id, error: "cancelled" },
                    },
                    reply ? () => reply({}) : undefined,
                );
                // Invalidate the token now so a late completion cannot also be delivered.
                actor.tasks.delete(id);
                await cancelled;
                return {};
            }
            default:
                throw new HostError("capability", "Web 不支持此应用请求");
        }
    }

    installedAppIcon(
        appId: string,
        expectedDigest?: string,
    ): { blob: Blob } | null {
        if (!this.#account || !validAppId(appId)) return null;
        if (expectedDigest && !validDigest(expectedDigest)) return null;
        const entry = this.entries.get(appId);
        if (
            !entry ||
            !entry.icon ||
            (expectedDigest && entry.digest !== expectedDigest)
        ) {
            return null;
        }
        const file = entry.storeFiles?.[entry.icon];
        if (!file) return null;
        return {
            blob: new Blob([file.bytes as Uint8Array<ArrayBuffer>], {
                type: file.type,
            }),
        };
    }

    private async withCatalogAssetSlot<T>(task: () => Promise<T>): Promise<T> {
        const queue = this.#catalogAssetQueue;
        if (queue.active < 4) {
            queue.active += 1;
        } else {
            await new Promise<void>((resolve) => {
                queue.waiters.push(resolve);
            });
        }
        try {
            return await task();
        } finally {
            const next = queue.waiters.shift();
            if (next) next();
            else queue.active = Math.max(0, queue.active - 1);
        }
    }

    private async fetchCatalogAsset(
        appId: string,
        pkgDigest: string,
        path: string,
    ): Promise<{ blob: Blob }> {
        const account = this.#account;
        if (!account) throw new HostError("login", "请先登录");
        if (
            !validAppId(appId) ||
            !validDigest(pkgDigest) ||
            !safeStoreAssetPath(path)
        ) {
            throw new HostError("asset", "展示素材参数无效");
        }
        const local = this.entries.get(appId);
        if (local && local.digest === pkgDigest) {
            const stored = local.storeFiles?.[path];
            if (stored) {
                return {
                    blob: new Blob([stored.bytes as Uint8Array<ArrayBuffer>], {
                        type: stored.type,
                    }),
                };
            }
            if ((local.source ?? "builtin") === "builtin") {
                throw new HostError("asset", "内置应用展示素材不存在");
            }
        }
        const cacheKey = `${appId}:${pkgDigest}:${path}`;
        const cached = this.#catalogAssets.get(cacheKey);
        if (cached) {
            this.#catalogAssets.delete(cacheKey);
            this.#catalogAssets.set(cacheKey, cached);
            return {
                blob: new Blob([cached.bytes as Uint8Array<ArrayBuffer>], {
                    type: cached.type,
                }),
            };
        }
        let inflight = this.#catalogAssetInflight.get(cacheKey);
        if (!inflight) {
            inflight = this.withCatalogAssetSlot(async () => {
                const chunks: Uint8Array[] = [];
                let expectedSize: number | undefined;
                let offset = 0;
                const maxBase64Len = Math.ceil(downloadChunkBytes / 3) * 4;
                const deadline = Date.now() + 25_000;
                for (;;) {
                    if (
                        this.#account !== account ||
                        this.gateway.generation !== account.generation
                    ) {
                        throw new HostError("lease", "账号会话已结束");
                    }
                    if (Date.now() >= deadline) {
                        throw new HostError("timeout", "加载展示素材超时");
                    }
                    const reply = await this.gateway.request(
                        "AppCenterClientPackageFileReq",
                        {
                            app_id: appId,
                            digest: pkgDigest,
                            path,
                            offset,
                            max_bytes: downloadChunkBytes,
                        },
                    );
                    const length = reply.size;
                    const encoded = reply.data;
                    if (
                        typeof length !== "number" ||
                        !Number.isInteger(length) ||
                        length < offset ||
                        length > MAX_STORE_SCREENSHOT_BYTES ||
                        (expectedSize !== undefined &&
                            length !== expectedSize) ||
                        typeof encoded !== "string" ||
                        encoded.length > maxBase64Len
                    ) {
                        throw new HostError("asset", "展示素材分块长度无效");
                    }
                    const bytes = fromBase64(encoded, downloadChunkBytes);
                    if (
                        bytes.byteLength > downloadChunkBytes ||
                        bytes.byteLength > length - offset ||
                        (bytes.byteLength === 0 && length !== offset)
                    ) {
                        throw new HostError("asset", "展示素材分块长度无效");
                    }
                    expectedSize = length;
                    if (bytes.byteLength > 0) {
                        chunks.push(bytes);
                        offset += bytes.byteLength;
                    }
                    if (offset === length) break;
                }
                const merged = new Uint8Array(offset);
                let cursor = 0;
                for (const chunk of chunks) {
                    merged.set(chunk, cursor);
                    cursor += chunk.byteLength;
                }
                const mime = detectSafeRasterMime(merged);
                if (!mime) {
                    throw new HostError("asset", "展示素材图片格式无效");
                }
                const assetValue = { type: mime, bytes: merged };
                if (this.#account === account) {
                    this.#catalogAssets.set(cacheKey, assetValue);
                    if (this.#catalogAssets.size > 64) {
                        const oldest = this.#catalogAssets.keys().next().value;
                        if (oldest !== undefined)
                            this.#catalogAssets.delete(oldest);
                    }
                }
                return assetValue;
            }).finally(() => {
                if (this.#catalogAssetInflight.get(cacheKey) === inflight) {
                    this.#catalogAssetInflight.delete(cacheKey);
                }
            });
            this.#catalogAssetInflight.set(cacheKey, inflight);
        }
        const resolved = await inflight;
        return {
            blob: new Blob([resolved.bytes as Uint8Array<ArrayBuffer>], {
                type: resolved.type,
            }),
        };
    }

    private async catalog() {
        const catalog: Record<string, unknown>[] = [];
        const services: Record<string, unknown>[] = [];
        let administrator: boolean | undefined;
        // 分页总时长短于应用侧等待，保证由宿主给出明确结论。
        const deadline = Date.now() + 45_000;
        for (let after = ""; ;) {
            if (Date.now() >= deadline)
                throw new HostError("timeout", "应用中心目录读取超时，请重试");
            const page = await this.gateway.request("AppCenterListReq", {
                after_app_id: after,
            });
            const current = page.administrator === true;
            if (administrator !== undefined && administrator !== current)
                throw new HostError("catalog", "应用中心权限已变更，请刷新");
            administrator = current;
            if (Array.isArray(page.catalog))
                catalog.push(...page.catalog.map(object));
            if (Array.isArray(page.services))
                services.push(...page.services.map(object));
            const next = page.next_app_id;
            if (typeof next !== "string" || !next)
                return { catalog, services, administrator };
            if (next <= after)
                throw new HostError("catalog", "应用中心目录游标无效");
            after = next;
        }
    }

    private requireApp(actor: Actor, id: string) {
        this.requireCurrent(actor);
        if (actor.entry.id !== id)
            throw new HostError("permission", "应用没有该宿主权限");
    }

    private permission(actor: Actor, permission: string) {
        this.requireCurrent(actor);
        if (!actor.entry.permissions.includes(permission))
            throw new HostError("permission", "应用没有该宿主权限");
    }

    private action(entry: AppEntry, name: string) {
        if (!Object.hasOwn(entry.actions, name))
            throw new HostError("action", "未知的应用动作");
        return entry.actions[name];
    }

    private async callAction(
        actor: Actor,
        target: unknown,
        name: unknown,
        input: unknown,
        reply?: (value: Commit) => void,
    ) {
        if (typeof target !== "string" || typeof name !== "string")
            throw new HostError("action", "缺少目标或动作");
        this.permission(actor, "apps.call:" + target + ":" + name);
        const entry = this.entries.get(target);
        if (!entry) throw new HostError("action", "应用不存在");
        validateSchema(input ?? null, object(this.action(entry, name).input));
        return this.enqueue(
            this.ensureActor(target),
            { type: "action", name, payload: input ?? null },
            reply,
        );
    }

    private async savePreferences(actor: Actor, input: Data) {
        this.requireCurrent(actor);
        const account = this.#account!;
        const next = { ...this.#preferences };
        for (const [key, value] of Object.entries(input)) {
            if (
                key === "appearance" &&
                (value === "system" || value === "light" || value === "dark")
            )
                next.appearance = value;
            else if (
                key === "wallpaper" &&
                (value === "coast" || value === "dusk" || value === "forest")
            )
                next.wallpaper = value;
            else if (key === "reduceMotion" && typeof value === "boolean")
                next.reduceMotion = value;
            else if (key === "glassIntensity" && isValidGlassIntensity(value))
                next.glassIntensity = Math.round(value);
            else throw new HostError("preferences", "偏好值无效");
        }
        await this.store.write(account.key + "/preferences", {
            ...next,
            layouts: this.#workspace.layouts,
        });
        if (this.#account !== account)
            throw new HostError("login", "登录已结束");
        this.#preferences = next;
        this.publish();
        for (const target of this.#actors.values()) this.publishApp(target);
        return { ...next };
    }

    private checkSource(id: string, distributor: string) {
        const existing = this.entries.get(id);
        if (existing && (existing.source ?? "builtin") === "builtin")
            throw new HostError("builtin", "不能替换内置应用");
        const installed = this.#installed[id];
        if (installed && installed.distributor !== distributor)
            throw new HostError("source", "应用来源不同，请先卸载原有应用");
        const current = Object.values(this.#installed)[0]?.distributor;
        if (current && current !== distributor)
            throw new HostError("source", "本机应用由 " + current + " 分发");
    }

    private beginInstallOperation(
        id: string,
        account: { key: string; generation: number },
    ): InstallOperation {
        if (this.#operations.has(id))
            throw new HostError("busy", "该应用正在安装或更新");
        const listeners = new Set<(error: Error) => void>();
        let totalTimer: ReturnType<typeof setTimeout> | undefined;
        let idleTimer: ReturnType<typeof setTimeout> | undefined;
        const clearTimers = () => {
            if (totalTimer !== undefined) {
                clearTimeout(totalTimer);
                totalTimer = undefined;
            }
            if (idleTimer !== undefined) {
                clearTimeout(idleTimer);
                idleTimer = undefined;
            }
        };
        const op: InstallOperation = {
            appId: id,
            account,
            aborted: null,
            abort(error: Error) {
                if (op.aborted) return;
                op.aborted = error;
                clearTimers();
                for (const listener of [...listeners]) listener(error);
                listeners.clear();
            },
            onAbort(listener) {
                if (op.aborted) {
                    listener(op.aborted);
                    return () => {};
                }
                listeners.add(listener);
                return () => listeners.delete(listener);
            },
            touch() {
                if (op.aborted) return;
                if (idleTimer !== undefined) clearTimeout(idleTimer);
                idleTimer = setTimeout(
                    () =>
                        op.abort(
                            new HostError("timeout", "应用安装长时间没有进展"),
                        ),
                    timeouts.idleMs,
                );
            },
            dispose() {
                clearTimers();
                listeners.clear();
            },
        };
        const timeouts = this.#installTimeouts;
        totalTimer = setTimeout(
            () => op.abort(new HostError("timeout", "应用安装超时")),
            timeouts.totalMs,
        );
        this.#operations.set(id, op);
        return op;
    }

    private checkInstallOperation(
        op: InstallOperation,
        actor?: Actor,
        isLeaseActive?: () => boolean,
    ) {
        if (op.aborted) throw op.aborted;
        if (
            this.#operations.get(op.appId) !== op ||
            this.#account !== op.account ||
            !this.gateway.user ||
            this.gateway.generation !== op.account.generation ||
            (actor && !this.isCurrent(actor)) ||
            (isLeaseActive && !isLeaseActive())
        ) {
            const error = new HostError("lease", "安装请求已过期");
            op.abort(error);
            throw error;
        }
    }

    private async raceInstall<T>(
        op: InstallOperation,
        actor: Actor | undefined,
        work: Promise<T>,
        isLeaseActive?: () => boolean,
    ): Promise<T> {
        this.checkInstallOperation(op, actor, isLeaseActive);
        let unsubscribe = () => {};
        const aborted = new Promise<never>((_, reject) => {
            unsubscribe = op.onAbort(reject);
        });
        try {
            const value = await Promise.race([work, aborted]);
            this.checkInstallOperation(op, actor, isLeaseActive);
            return value;
        } finally {
            unsubscribe();
        }
    }

    private async downloadPackageFile(
        op: InstallOperation,
        actor: Actor | undefined,
        id: string,
        pkgDigest: string,
        path: string,
        limit: number,
        state: { total: number },
        isLeaseActive?: () => boolean,
    ): Promise<Uint8Array> {
        if (!safePackagePath(path))
            throw new HostError("path", "客户端包文件路径无效：" + path);
        const chunks: Uint8Array[] = [];
        let expectedSize: number | undefined;
        let offset = 0;
        const maxBase64Len = Math.ceil(downloadChunkBytes / 3) * 4;
        for (;;) {
            op.touch();
            const reply = await this.raceInstall(
                op,
                actor,
                this.gateway.request("AppCenterClientPackageFileReq", {
                    app_id: id,
                    digest: pkgDigest,
                    path,
                    offset,
                    max_bytes: downloadChunkBytes,
                }),
                isLeaseActive,
            );
            const length = reply.size;
            const encoded = reply.data;
            if (
                typeof length !== "number" ||
                !Number.isInteger(length) ||
                length < offset ||
                length > limit ||
                (expectedSize !== undefined && length !== expectedSize) ||
                state.total + (length - offset) > MAX_PACKAGE_BYTES ||
                typeof encoded !== "string" ||
                encoded.length > maxBase64Len
            ) {
                throw new HostError("package", "客户端包分块长度无效");
            }
            const bytes = fromBase64(encoded, downloadChunkBytes);
            if (
                bytes.byteLength > downloadChunkBytes ||
                bytes.byteLength > length - offset ||
                (bytes.byteLength === 0 && length !== offset)
            ) {
                throw new HostError("package", "客户端包分块长度无效");
            }
            expectedSize = length;
            if (bytes.byteLength > 0) {
                chunks.push(bytes);
                state.total += bytes.byteLength;
                offset += bytes.byteLength;
            }
            op.touch();
            if (offset === length) break;
        }
        const merged = new Uint8Array(offset);
        let cursor = 0;
        for (const chunk of chunks) {
            merged.set(chunk, cursor);
            cursor += chunk.byteLength;
        }
        return merged;
    }

    private async probeRuntime(
        op: InstallOperation,
        actor: Actor | undefined,
        entry: AppEntry,
        isLeaseActive?: () => boolean,
    ) {
        let onFailure: ((error: Error) => void) | undefined;
        const failed = new Promise<never>((_, reject) => {
            onFailure = reject;
        });
        const runtime = this.makeRuntime(entry, (error) => onFailure?.(error));
        try {
            await this.raceInstall(
                op,
                actor,
                Promise.race([
                    runtime.request({ type: "load", state: null }, 1_048_576),
                    failed,
                ]),
                isLeaseActive,
            );
        } finally {
            runtime.stop();
        }
    }

    private async installCatalogApp(
        actor: Actor,
        input: Data,
        isLeaseActive?: () => boolean,
    ) {
        const id = input.appId;
        const pkgDigest = input.digest;
        const baseDigest = input.baseDigest;
        const permissions = input.permissions;
        const networkOrigins = input.networkOrigins;
        if (
            typeof id !== "string" ||
            !validAppId(id) ||
            typeof pkgDigest !== "string" ||
            !validDigest(pkgDigest) ||
            typeof baseDigest !== "string" ||
            (baseDigest !== "" && !validDigest(baseDigest)) ||
            !Array.isArray(permissions) ||
            !permissions.every((item) => typeof item === "string") ||
            !Array.isArray(networkOrigins) ||
            !networkOrigins.every((item) => typeof item === "string")
        ) {
            throw new HostError("package", "应用安装参数无效");
        }
        return this.installPackageFromCatalog(
            id,
            pkgDigest,
            baseDigest,
            permissions as string[],
            networkOrigins as string[],
            actor,
            isLeaseActive,
        );
    }

    private async installPackageFromCatalog(
        id: string,
        pkgDigest: string,
        baseDigest: string,
        permissions: string[],
        networkOrigins: string[],
        actor?: Actor,
        isLeaseActive?: () => boolean,
    ) {
        if (!this.capabilities.installApplications)
            throw new HostError(
                "capability",
                "此平台仅运行随安装包交付的内置应用",
            );
        const account = this.#account;
        const distributor = this.gateway.user?.url;
        if (
            !account ||
            !distributor ||
            !validAppId(id) ||
            !validDigest(pkgDigest) ||
            (baseDigest !== "" && !validDigest(baseDigest))
        ) {
            throw new HostError("package", "应用安装参数无效");
        }
        this.checkSource(id, distributor);
        if ((this.entries.get(id)?.digest ?? "") !== baseDigest)
            throw new HostError("stale", "已装版本发生变化，请刷新后重新确认");

        const op = this.beginInstallOperation(id, account);
        try {
            const downloadState = { total: 0 };
            const manifestBytes = await this.downloadPackageFile(
                op,
                actor,
                id,
                pkgDigest,
                "manifest.json",
                MAX_MANIFEST_BYTES,
                downloadState,
                isLeaseActive,
            );
            const manifestSha = await digest(
                manifestBytes as Uint8Array<ArrayBuffer>,
            );
            let parsedManifest: unknown;
            try {
                parsedManifest = JSON.parse(
                    new TextDecoder().decode(manifestBytes),
                );
            } catch {
                throw new HostError("manifest", "应用清单 JSON 格式无效");
            }
            const manifestObj = object(parsedManifest);
            const declaredFiles = object(manifestObj.files);
            const filePaths = Object.keys(declaredFiles).sort();
            if (
                manifestSha !== pkgDigest ||
                manifestObj.id !== id ||
                !Array.isArray(manifestObj.permissions) ||
                !manifestObj.permissions.every(
                    (item) => typeof item === "string",
                ) ||
                !sameSet(
                    manifestObj.permissions as string[],
                    permissions as string[],
                ) ||
                !Array.isArray(manifestObj.networkOrigins) ||
                !manifestObj.networkOrigins.every(
                    (item) => typeof item === "string",
                ) ||
                !sameSet(
                    manifestObj.networkOrigins as string[],
                    networkOrigins as string[],
                ) ||
                filePaths.length > MAX_PACKAGE_FILES ||
                Object.hasOwn(declaredFiles, "manifest.json") ||
                !filePaths.every(safePackagePath)
            ) {
                throw new HostError(
                    "package",
                    "客户端包与确认内容不符，请刷新后重试",
                );
            }
            const files: Record<string, Uint8Array> = {};
            for (const path of filePaths) {
                files[path] = await this.downloadPackageFile(
                    op,
                    actor,
                    id,
                    pkgDigest,
                    path,
                    MAX_FILE_BYTES,
                    downloadState,
                    isLeaseActive,
                );
            }
            const candidate = await verifyPackage(
                { manifest: manifestBytes, files },
                {
                    builtin: false,
                    expectedId: id,
                    expectedDigest: pkgDigest,
                    expectedPermissions: permissions as string[],
                    expectedOrigins: networkOrigins as string[],
                    distributor,
                },
            );
            await this.probeRuntime(op, actor, candidate, isLeaseActive);

            return await this.serialize(async () => {
                this.checkInstallOperation(op, actor, isLeaseActive);
                this.checkSource(id, distributor);
                if ((this.entries.get(id)?.digest ?? "") !== baseDigest)
                    throw new HostError(
                        "stale",
                        "已装版本发生变化，请刷新后重新确认",
                    );
                const oldDigest = this.#installed[id]?.digest;
                const record: InstalledAppRecord = {
                    digest: pkgDigest,
                    permissions: candidate.permissions,
                    networkOrigins: candidate.networkOrigins,
                    source: "catalog",
                    distributor,
                };
                const nextInstalled = { ...this.#installed, [id]: record };
                const retainedDigests = new Set(
                    Object.values(nextInstalled).map((item) => item.digest),
                );
                const deletes =
                    oldDigest && !retainedDigests.has(oldDigest)
                        ? [PACKAGE_KEY_PREFIX + oldDigest]
                        : [];
                await commitStore(
                    this.store,
                    [
                        [
                            PACKAGE_KEY_PREFIX + pkgDigest,
                            { manifest: manifestBytes, files },
                        ],
                        [INSTALLED_APPS_KEY, nextInstalled],
                    ],
                    deletes,
                );
                this.#installed = nextInstalled;
                this.entries.set(id, candidate);
                this.logInfo("versions.packageInstalled", {
                    appId: id,
                    action: oldDigest ? "update" : "install",
                    version: this.fullVersion(
                        candidate.version,
                        candidate.build,
                    ),
                    digest: pkgDigest,
                });
                const reconciled = initialWorkspace(this.known(), {
                    layouts: this.#workspace.layouts,
                });
                if (
                    !layoutsEqual(reconciled.layouts, this.#workspace.layouts)
                ) {
                    this.#workspace = {
                        ...this.#workspace,
                        layouts: reconciled.layouts,
                    };
                    await this.store.write(account.key + "/preferences", {
                        ...this.#preferences,
                        layouts: this.#workspace.layouts,
                    });
                }
                const running = this.#actors.get(id);
                if (running) {
                    await this.stopActor(running);
                    if (this.#account === account && this.gateway.user)
                        this.ensureActor(id);
                }
                this.publish();
                for (const target of this.#actors.values())
                    this.publishApp(target);
                return this.summaryOf(candidate);
            });
        } finally {
            op.dispose();
            if (this.#operations.get(id) === op) this.#operations.delete(id);
        }
    }

    private async removeCatalogApp(actor: Actor, input: Data) {
        if (!this.capabilities.installApplications)
            throw new HostError(
                "capability",
                "此平台仅运行随安装包交付的内置应用",
            );
        this.requireCurrent(actor);
        const account = this.#account!;
        const id = input.appId;
        if (typeof id !== "string" || !id)
            throw new HostError("app", "只能卸载已安装的应用");
        const existing = this.entries.get(id);
        if (!existing || (existing.source ?? "builtin") !== "catalog")
            throw new HostError("app", "只能卸载已安装的应用");
        if (this.#operations.has(id))
            throw new HostError("busy", "该应用正在安装或更新");

        const nextInstalled = { ...this.#installed };
        const oldDigest = nextInstalled[id]?.digest;
        delete nextInstalled[id];
        const retainedDigests = new Set(
            Object.values(nextInstalled).map((item) => item.digest),
        );
        const deletes =
            oldDigest && !retainedDigests.has(oldDigest)
                ? [PACKAGE_KEY_PREFIX + oldDigest]
                : [];
        await commitStore(
            this.store,
            [[INSTALLED_APPS_KEY, nextInstalled]],
            deletes,
        );
        this.#installed = nextInstalled;

        // Close open pane via the shared workspace engine before removing from known apps.
        let nextWorkspace = this.#workspace;
        if (nextWorkspace.panes.includes(id)) {
            nextWorkspace = this.workspaceEngine.apply(
                nextWorkspace,
                "close",
                { appId: id },
                this.known(),
            );
        }
        this.entries.delete(id);
        this.logInfo("versions.packageRemoved", {
            appId: id,
            version: this.fullVersion(existing.version, existing.build),
            digest: oldDigest ?? "",
        });
        const reconciled = initialWorkspace(this.known(), {
            layouts: nextWorkspace.layouts,
        });
        nextWorkspace = {
            ...nextWorkspace,
            panes: nextWorkspace.panes.filter((pane) => pane !== id),
            recent: nextWorkspace.recent.filter((item) => item !== id),
            layouts: reconciled.layouts,
        };
        if (nextWorkspace.panes.length === 0) {
            nextWorkspace = {
                ...nextWorkspace,
                mode: "desktop",
                ratio: 0.5,
            };
        }
        this.#workspace = nextWorkspace;
        this.#sessionDefaults.delete(id);
        const running = this.#actors.get(id);
        if (running) await this.stopActor(running);
        await this.store
            .write(account.key + "/preferences", {
                ...this.#preferences,
                layouts: this.#workspace.layouts,
            })
            .catch((error) => this.report("remove-preferences", error, id));
        this.publish();
        for (const target of this.#actors.values()) this.publishApp(target);
        return {};
    }
}
