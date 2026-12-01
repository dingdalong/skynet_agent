export type Json =
    null | boolean | number | string | Json[] | { [key: string]: Json };
export type Appearance = "system" | "light" | "dark";
export type Wallpaper = "coast" | "dusk" | "forest";

export interface Preferences {
    appearance: Appearance;
    wallpaper: Wallpaper;
    reduceMotion: boolean;
}

export interface AppSummary {
    id: string;
    name: string;
    version: string;
    build?: string;
    builtin: boolean;
    permissions: string[];
    status: "stopped" | "starting" | "running" | "failed";
    error?: string;
    pid: number;
    actions: Record<string, { title: string; input: Json; output: Json }>;
}

export interface Workspace {
    mode: "desktop" | "apps" | "overview";
    panes: (string | null)[];
    ratio: number;
    recent: string[];
    dock: string[];
    desktop: string[];
}

export interface HostSnapshot {
    user?: HostUser | null;
    revision: number;
    workspace: Workspace;
    preferences: Preferences;
    apps: AppSummary[];
    capabilities: HostCapabilities;
}

export interface HostUser {
    userId: string;
    username: string;
    url: string;
}

export type PaneToolbarItem = {
    id: string;
    label: string;
    selected?: boolean;
    choices?: { id: string; label: string; selected?: boolean }[];
};

export type PaneToolbar = {
    presentationId: string;
    items: PaneToolbarItem[];
};

export interface HostCapabilities {
    platform: "macos" | "ios" | "android" | "windows" | "linux" | "web";
    splitView: boolean;
    installApplications: boolean;
    localDevelopment: boolean;
    runtimeIsolation: "process" | "in-process" | "worker" | "remote";
}

export type WorkspaceCommandName =
    | "login"
    | "register"
    | "logout"
    | "home"
    | "overview"
    | "open"
    | "restore"
    | "close"
    | "split"
    | "resize"
    | "dock"
    | "undock"
    | "collapse"
    | "restart";

export type WorkspaceRect = {
    x: number;
    y: number;
    width: number;
    height: number;
};

export type WorkspaceLayout = {
    kind: "layout";
    revision: number;
    frames: Record<string, WorkspaceRect>;
    background: string;
    chrome: readonly string[];
    lightStatus: boolean;
    overlays: (WorkspaceRect & {
        radius: number;
        capture: boolean;
        topLayer?: boolean;
    })[];
    modal: boolean;
    titlebars: WorkspaceRect[];
    buttons: WorkspaceRect[];
};

export type WorkspaceHostMessage =
    | { kind: "initial" }
    | {
          kind: "command";
          name: WorkspaceCommandName | "registration.status";
          input: Record<string, Json>;
      }
    | WorkspaceLayout
    | {
          kind: "toolbarAction";
          appId: string;
          presentationId: string;
          action: string;
      }
    | { kind: "retry"; id: string };

export type SystemRole = "user" | "admin" | "super_admin";

export interface AppSnapshot<State = Json> {
    systemRole?: SystemRole;
    permissionsRevision?: number;
    about?: {
        clientVersion: string;
        build: string;
        gatewayVersion: string;
        catalogRevision: number;
    };
    user?: HostUser | null;
    appId: string;
    generation: number;
    revision: number;
    state: State;
    preferences: Preferences;
    apps: AppSummary[];
    error: string | null;
    capabilities?: HostCapabilities;
}

export interface Effect {
    id: string;
    kind:
        | "socket.open"
        | "socket.send"
        | "socket.close"
        | "timer.wait"
        | "agent.socket.authenticate"
        | "agent.context"
        | "agent.execute"
        | "agent.directories.revoke"
        | "apps.call";
    input: Record<string, Json>;
}

export interface Transition<State> {
    state: State;
    result?: Json;
    effects?: Effect[];
}

export interface Command {
    type: string;
    payload: Json;
}

export interface AppDefinition<State> {
    initialState(): State;
    /** Runs once per business process, never when a presentation subscribes. */
    start?(state: State): Transition<State>;
    reduce(state: State, command: Command): Transition<State>;
    actions?: Record<string, (state: State, input: Json) => Transition<State>>;
}

export interface Manifest {
    schemaVersion: 1;
    minimumHostVersion: 1;
    stateVersion: 1;
    sessionDefaults?: Record<string, Json>;
    id: string;
    name: string;
    version: string;
    permissions: string[];
    networkOrigins: string[];
    actions: Record<string, { title: string; input: Json; output: Json }>;
}
