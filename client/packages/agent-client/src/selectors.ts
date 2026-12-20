import type {
    AgentState,
    ChatMessage,
    ChatSession,
    PendingQuestion,
    SteerMessage,
} from "./types";

export const DEFAULT_MAX_MESSAGE_BYTES = 20_000;
export const MAX_PENDING_STEERS = 5;
export const MAX_QUESTION_OTHER_TEXT_BYTES = 4096;
export const MAX_CHAT_ATTACHMENTS = 6;
export const MAX_CHAT_IMAGES = 4;
export const MAX_ATTACHMENT_IMAGE_BYTES = 2 * 1024 * 1024;
export const MAX_MESSAGE_IMAGE_BYTES = 4 * 1024 * 1024;
export const MAX_UPLOAD_FILE_BYTES = 50 * 1024 * 1024;

export function resolveMaxMessageBytes(
    state: Pick<AgentState, "maxMessageLength"> | undefined,
): number {
    const raw = state?.maxMessageLength;
    return typeof raw === "number" && Number.isFinite(raw) && raw > 0
        ? Math.floor(raw)
        : DEFAULT_MAX_MESSAGE_BYTES;
}

export function messageBytesWarningThreshold(maxBytes: number): number {
    const limit =
        Number.isFinite(maxBytes) && maxBytes > 0
            ? Math.floor(maxBytes)
            : DEFAULT_MAX_MESSAGE_BYTES;
    return Math.max(1, Math.floor(limit * 0.925));
}

export function splitGraphemes(text: string): string[] {
    if (!text) return [];
    try {
        if (
            typeof Intl !== "undefined" &&
            typeof Intl.Segmenter === "function"
        ) {
            const segmenter = new Intl.Segmenter("zh-CN", {
                granularity: "grapheme",
            });
            return Array.from(segmenter.segment(text), (item) => item.segment);
        }
    } catch {
        // Sandboxed JavaScriptCore environments may fail to initialize ICU Segmenter.
    }
    return Array.from(text);
}

export function utf8ByteLength(text: string): number {
    let bytes = 0;
    for (let index = 0; index < text.length; index++) {
        const code = text.charCodeAt(index);
        if (code < 0x80) {
            bytes += 1;
        } else if (code < 0x800) {
            bytes += 2;
        } else if (
            code >= 0xd800 &&
            code <= 0xdbff &&
            index + 1 < text.length &&
            text.charCodeAt(index + 1) >= 0xdc00 &&
            text.charCodeAt(index + 1) <= 0xdfff
        ) {
            bytes += 4;
            index++;
        } else {
            bytes += 3;
        }
    }
    return bytes;
}

export function clampUtf8Bytes(
    text: string,
    maxBytes = DEFAULT_MAX_MESSAGE_BYTES,
): string {
    if (maxBytes <= 0 || !text) return "";
    if (utf8ByteLength(text) <= maxBytes) return text;
    const segments = splitGraphemes(text);
    let result = "";
    let total = 0;
    for (const segment of segments) {
        const bytes = utf8ByteLength(segment);
        if (total + bytes > maxBytes) break;
        result += segment;
        total += bytes;
    }
    return result;
}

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

export function activeCloudProjects(
    state: Pick<AgentState, "projects">,
): string[] {
    const names: string[] = [];
    for (const project of state.projects) {
        if (
            !project.removed &&
            project.cloud_project &&
            !names.includes(project.cloud_project)
        ) {
            names.push(project.cloud_project);
        }
    }
    return names;
}

export function draftProject(state: AgentState): string {
    const selected = state.projectPreferences[projectPreferenceKey(state)];
    return selected && activeCloudProjects(state).includes(selected)
        ? selected
        : "";
}

export function activeProjectId(
    state: AgentState,
    session?: ChatSession,
): string {
    const cloudName = session ? session.cloud_project : draftProject(state);
    if (!cloudName) return "";
    return (
        state.projects.find(
            (item) => !item.removed && item.cloud_project === cloudName,
        )?.id ?? ""
    );
}

export function canRetryUserMessage(message?: ChatMessage): boolean {
    if (!message || message.role !== 1) return false;
    return (
        message.content.trim().length > 0 ||
        (message.attachments?.length ?? 0) > 0
    );
}

export function creatingProject(state: AgentState): boolean {
    return Object.values(state.connection.pending).some(
        (request) => request.name === "AgentCloudProjectCreateReq",
    );
}

export function pendingQuestion(session?: ChatSession): PendingQuestion | null {
    const pending = session?.session.pending_question;
    if (!pending || !pending.call_id || !pending.questions?.length) return null;
    return pending;
}

export function pendingSteers(session?: ChatSession): SteerMessage[] {
    return session?.session.pending_steers ?? [];
}

export function isAnsweringQuestion(
    state: AgentState,
    target: string,
): boolean {
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentQuestionAnswerReq" &&
            request.target === target,
    );
}

export function isCancellingRun(state: AgentState, target: string): boolean {
    const session = state.sessions[target];
    if (session?.session.cancelling) return true;
    return Object.values(state.connection.pending).some(
        (request) =>
            request.name === "AgentMessageCancelReq" &&
            request.target === target,
    );
}
