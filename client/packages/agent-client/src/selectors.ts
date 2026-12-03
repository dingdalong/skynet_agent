import type { AgentState, ChatMessage, ChatSession } from "./types";

export function isSending(state: AgentState, target: string): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentChatReq" && request.target === target,
    );
}

export function latestAssistant(
    session?: ChatSession,
): ChatMessage | undefined {
    return session?.session.messages
        .slice()
        .reverse()
        .find((message) => message.role === 2);
}

export function projectPreferenceKey(state: AgentState): string {
    return JSON.stringify([
        state.configuration.url,
        state.configuration.userId,
    ]);
}

export function draftProject(state: AgentState): string {
    const selected = state.projectPreferences[projectPreferenceKey(state)];
    return selected && state.cloudProjects.includes(selected) ? selected : "";
}

export function creatingProject(state: AgentState): boolean {
    return Object.values(state.connection.pending).some(
        (request) => request.name === "AgentCloudProjectCreateReq",
    );
}
