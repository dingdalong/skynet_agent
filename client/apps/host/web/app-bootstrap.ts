{
    const element = document.getElementById("skynet-bootstrap-data");
    if (!element?.textContent) throw Error("缺少应用文档身份");
    const { presentationId, snapshot, hostOrigin } = JSON.parse(
        element.textContent,
    );
    element.remove();
    const send = (value: Record<string, unknown>) =>
        parent.postMessage(
            { ...value, channel: "skynet-view", presentationId },
            hostOrigin,
        );
    Object.defineProperties(window, {
        __skynetInitialSnapshot: { value: snapshot },
        __skynetPresentationId: { value: presentationId },
        __skynetTransport: { value: Object.freeze({ postMessage: send }) },
    });
    const root = document.documentElement;
    const media = matchMedia("(prefers-color-scheme: dark)");
    let preferences = snapshot.preferences;
    const applyTheme = () => {
        const { appearance, reduceMotion } = preferences;
        root.dataset.astryxTheme = "neutral";
        root.dataset.theme =
            appearance === "system"
                ? media.matches
                    ? "dark"
                    : "light"
                : appearance;
        root.dataset.reduceMotion = String(reduceMotion);
    };
    applyTheme();
    media.addEventListener("change", applyTheme);
    window.addEventListener("message", (event) => {
        const message = event.data;
        if (
            event.source !== parent ||
            event.origin !== hostOrigin ||
            message?.channel !== "skynet-host" ||
            message.presentationId !== presentationId
        )
            return;
        if (
            message.value?.kind === "snapshot" &&
            message.value.value?.preferences
        ) {
            preferences = message.value.value.preferences;
            applyTheme();
        }
        window.dispatchEvent(
            new CustomEvent(
                message.kind === "toolbar"
                    ? "skynet:toolbar"
                    : "skynet:message",
                { detail: message.value },
            ),
        );
    });
    window.addEventListener("pagehide", () =>
        send({ kind: "document.unload" }),
    );
    document.addEventListener(
        "pointerdown",
        () => send({ kind: "document.activate" }),
        { capture: true },
    );
    document.addEventListener("keydown", (event) => {
        if (
            (event.ctrlKey || event.metaKey) &&
            !event.altKey &&
            !event.shiftKey &&
            !event.repeat &&
            event.key.toLowerCase() === "k"
        ) {
            event.preventDefault();
            send({ kind: "document.palette" });
        }
    });
    send({ kind: "document.attached" });
}
