import agentArtwork from "./artwork/agent.webp";
import appCenterArtwork from "./artwork/app-center.webp";
import settingsArtwork from "./artwork/settings.webp";

const BUILTIN_ARTWORK: Record<string, string> = {
    agent: agentArtwork,
    settings: settingsArtwork,
    "app-center": appCenterArtwork,
};

export function builtinAppArtworkSrc(app: {
    id: string;
    source?: string;
}): string | undefined {
    return app.source === "builtin" ? BUILTIN_ARTWORK[app.id] : undefined;
}

export { agentArtwork, appCenterArtwork, settingsArtwork };
