import { createRoot } from "react-dom/client";
import { ShellFrame, WorkspaceShell, type HostPost } from "../src/Shell";
import type { AppSnapshot, HostSnapshot } from "@skynet/contracts";
import { HostChannel } from "./host-channel";
import { HostUnavailable } from "./HostUnavailable";
import { WorkspaceHost } from "./workspace-host";

function run() {
    const root = createRoot(document.getElementById("root")!);
    const tokenKey = "skynet-host.resume";
    const gateway = {
        url: new URL("/agent", location.href).href.replace(/^http:/, "ws:"),
        isFixed: true,
    };
    let active = false;
    let stop = () => {};
    const reload = () => location.reload();
    const supported =
        window.isSecureContext &&
        typeof navigator.locks?.request === "function" &&
        typeof Worker === "function" &&
        "indexedDB" in globalThis &&
        !!crypto.subtle &&
        typeof WebAssembly === "object" &&
        location.protocol === "http:";
    if (!supported) {
        root.render(<HostUnavailable state="unsupported" retry={reload} />);
        return;
    }
    window.addEventListener("pagehide", () => stop());
    window.addEventListener("pageshow", (event) => {
        if (event.persisted) reload();
    });

    function session(value: unknown, kind: string) {
        try {
            if (kind === "session.saved")
                sessionStorage.setItem(tokenKey, JSON.stringify(value));
            else if (kind === "session.cleared")
                sessionStorage.removeItem(tokenKey);
        } catch {
            console.warn("[web-host] session storage unavailable");
        }
    }

    function obtain() {
        if (active) return;
        active = true;
        root.render(<ShellFrame />);
        void navigator.locks
            .request(
                "skynet-agent-host",
                { ifAvailable: true },
                async (lock) => {
                    if (!lock) {
                        root.render(
                            <HostUnavailable state="occupied" retry={obtain} />,
                        );
                        return;
                    }
                    void navigator.storage?.persist?.().then(
                        (granted) =>
                            console.info(
                                "[web-host] persistent storage",
                                granted,
                            ),
                        () =>
                            console.info(
                                "[web-host] persistent storage unavailable",
                            ),
                    );
                    let resume: unknown;
                    try {
                        resume = JSON.parse(
                            sessionStorage.getItem(tokenKey) ?? "null",
                        );
                    } catch {
                        console.warn(
                            "[web-host] session restore data unavailable",
                        );
                    }
                    let release!: () => void;
                    const held = new Promise<void>((resolve) => {
                        release = resolve;
                    });
                    const channel = new HostChannel(
                        new Worker("/host-worker.js"),
                        (kind, value) => {
                            if (kind === "workspace")
                                workspace.workspace(value as HostSnapshot);
                            else if (kind === "app")
                                workspace.app(value as AppSnapshot);
                            else session(value, kind);
                        },
                        (error) => {
                            console.error("[web-host]", error.message);
                            stop();
                            root.render(
                                <HostUnavailable
                                    state="failed"
                                    retry={reload}
                                />,
                            );
                        },
                    );
                    const workspace = new WorkspaceHost(channel);
                    stop = () => {
                        workspace.dispose();
                        channel.stop();
                        release();
                    };
                    try {
                        const first = await channel.call<HostSnapshot>(
                            "start",
                            { resume },
                        );
                        workspace.workspace(first);
                        const post: HostPost = (message) => {
                            switch (message.kind) {
                                case "layout":
                                    workspace.layout(message);
                                    return Promise.resolve();
                                case "toolbarAction":
                                    workspace.toolbarAction(
                                        message.appId,
                                        message.presentationId,
                                        message.action,
                                    );
                                    return Promise.resolve();
                                case "retry":
                                    return workspace.retry(message.id);
                                case "command":
                                    if (
                                        message.name === "overview" ||
                                        message.name === "home"
                                    ) {
                                        return workspace
                                            .captureVisiblePreviews()
                                            .then(() =>
                                                channel.call(
                                                    message.kind,
                                                    message,
                                                ),
                                            );
                                    }
                                    return channel.call(message.kind, message);
                                default:
                                    return channel.call(message.kind, message);
                            }
                        };
                        root.render(
                            <WorkspaceShell post={post} gateway={gateway} />,
                        );
                        await held;
                    } catch (error) {
                        console.error(
                            "[web-host] initialization failed",
                            String(error),
                        );
                        stop();
                        root.render(
                            <HostUnavailable state="failed" retry={reload} />,
                        );
                    }
                },
            )
            .catch((error) => {
                console.error("[web-host] lock failed", String(error));
                root.render(<HostUnavailable state="failed" retry={reload} />);
            })
            .finally(() => {
                active = false;
            });
    }
    obtain();
}
run();
