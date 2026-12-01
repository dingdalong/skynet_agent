import { createRoot } from "react-dom/client";
import { WorkspaceShell, type HostPost } from "./Shell";

declare global {
    interface Window {
        webkit: {
            messageHandlers: {
                workspace: {
                    postMessage(value: unknown): Promise<unknown>;
                };
            };
        };
    }
}

const post: HostPost = (value) =>
    window.webkit.messageHandlers.workspace.postMessage(value);

createRoot(document.getElementById("root")!).render(
    <WorkspaceShell
        post={post}
        gateway={{ url: "ws://127.0.0.1:18787/agent", isFixed: false }}
    />,
);
