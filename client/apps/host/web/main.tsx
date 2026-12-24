import { createRoot } from "react-dom/client";
import { ShellFrame, WorkspaceShell, type HostPost } from "../src/Shell";
import type { AppSnapshot, HostSnapshot } from "@skynet/contracts";
import { HostChannel } from "./host-channel";
import { HostUnavailable } from "./HostUnavailable";
import { WorkspaceHost } from "./workspace-host";

function consumeTestTicketFromHash(): string | undefined {
    const hash = location.hash;
    if (!hash || !hash.startsWith("#")) return undefined;
    const match = /^#test-ticket=([0-9a-f]{64})$/i.exec(hash);
    if (!match) return undefined;
    try {
        history.replaceState(null, "", location.pathname + location.search);
    } catch {
        // Ignore history restriction errors.
    }
    return match[1];
}

function run() {
    const initialTestTicket = consumeTestTicketFromHash();
    const root = createRoot(document.getElementById("root")!);
    const gateway = {
        url: location.origin,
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
        (location.protocol === "http:" || location.protocol === "https:");
    if (!supported) {
        root.render(<HostUnavailable state="unsupported" retry={reload} />);
        return;
    }
    window.addEventListener("pagehide", () => stop());
    window.addEventListener("pageshow", (event) => {
        if (event.persisted) reload();
    });

    function obtain() {
        if (active) return;
        active = true;
        root.render(<ShellFrame standalone />);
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
                            initialTestTicket
                                ? { testTicket: initialTestTicket }
                                : {},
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
                                case "initial":
                                    return channel
                                        .call(message.kind, message)
                                        .then((result) => {
                                            workspace.emitCurrentIcons();
                                            return result;
                                        });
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
