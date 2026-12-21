import { describe, expect, it } from "vitest";
import {
    installNativeInteraction,
    isSelectableContentTarget,
    isTextEditableTarget,
} from "../packages/tokens/native-interaction";

type Listener = (event: unknown) => void;

type FakeElementOptions = {
    tag: string;
    attrs?: Record<string, string>;
    classes?: string[];
    parent?: FakeElement;
    contentEditable?: boolean;
};

class FakeElement {
    readonly tagName: string;
    readonly attrs: Record<string, string>;
    readonly classes: Set<string>;
    readonly parentElement: FakeElement | null;
    readonly isContentEditable: boolean;

    constructor(options: FakeElementOptions) {
        this.tagName = options.tag.toUpperCase();
        this.attrs = options.attrs ?? {};
        this.classes = new Set(options.classes ?? []);
        this.parentElement = options.parent ?? null;
        this.isContentEditable = options.contentEditable ?? false;
    }

    getAttribute(name: string): string | null {
        return name in this.attrs ? this.attrs[name] : null;
    }

    matches(selector: string): boolean {
        return selector
            .split(",")
            .map((part) => part.trim())
            .some((part) => {
                if (part === '[data-selectable="true"]') {
                    return this.attrs["data-selectable"] === "true";
                }
                if (part === '[data-allow-drag="true"]') {
                    return this.attrs["data-allow-drag"] === "true";
                }
                if (part === '[data-drop-zone="true"]') {
                    return this.attrs["data-drop-zone"] === "true";
                }
                if (
                    part === '[contenteditable]:not([contenteditable="false"])'
                ) {
                    return (
                        "contenteditable" in this.attrs &&
                        this.attrs.contenteditable !== "false"
                    );
                }
                if (part === '[role="button"]') {
                    return this.attrs.role === "button";
                }
                if (part === '[role="menuitem"]') {
                    return this.attrs.role === "menuitem";
                }
                if (part === '[role="tab"]') {
                    return this.attrs.role === "tab";
                }
                if (part.startsWith(".")) {
                    return this.classes.has(part.slice(1));
                }
                return this.tagName.toLowerCase() === part.toLowerCase();
            });
    }

    closest(selector: string): FakeElement | null {
        let current: FakeElement | null = this;
        while (current) {
            if (current.matches(selector)) return current;
            current = current.parentElement;
        }
        return null;
    }
}

function createFakeDocument(options?: {
    selectionText?: string;
    selectionCollapsed?: boolean;
    activeElement?: FakeElement | null;
}) {
    const listeners = new Map<string, Set<Listener>>();
    const state = {
        selectionText: options?.selectionText ?? "",
        selectionCollapsed: options?.selectionCollapsed ?? true,
        activeElement: options?.activeElement ?? null,
    };

    const doc = {
        get activeElement() {
            return state.activeElement;
        },
        defaultView: {
            getSelection: () => ({
                isCollapsed: state.selectionCollapsed,
                toString: () => state.selectionText,
            }),
        },
        addEventListener(type: string, listener: Listener) {
            let bucket = listeners.get(type);
            if (!bucket) {
                bucket = new Set();
                listeners.set(type, bucket);
            }
            bucket.add(listener);
        },
        removeEventListener(type: string, listener: Listener) {
            listeners.get(type)?.delete(listener);
        },
        dispatch(type: string, event: Record<string, unknown>) {
            let defaultPrevented = false;
            const payload = {
                ...event,
                get defaultPrevented() {
                    return defaultPrevented;
                },
                preventDefault() {
                    defaultPrevented = true;
                },
            };
            for (const listener of listeners.get(type) ?? []) {
                listener(payload);
            }
            return payload;
        },
    };

    return { doc: doc as unknown as Document, dispatch: doc.dispatch, state };
}

describe("native interaction guard", () => {
    it("recognizes editable inputs and excludes non-text inputs", () => {
        const textInput = new FakeElement({
            tag: "input",
            attrs: { type: "text" },
        });
        const defaultInput = new FakeElement({ tag: "input" });
        const textarea = new FakeElement({ tag: "textarea" });
        const editable = new FakeElement({
            tag: "div",
            attrs: { contenteditable: "true" },
            contentEditable: true,
        });
        const checkbox = new FakeElement({
            tag: "input",
            attrs: { type: "checkbox" },
        });
        const range = new FakeElement({
            tag: "input",
            attrs: { type: "range" },
        });

        expect(isTextEditableTarget(textInput as unknown as EventTarget)).toBe(
            true,
        );
        expect(
            isTextEditableTarget(defaultInput as unknown as EventTarget),
        ).toBe(true);
        expect(isTextEditableTarget(textarea as unknown as EventTarget)).toBe(
            true,
        );
        expect(isTextEditableTarget(editable as unknown as EventTarget)).toBe(
            true,
        );
        expect(isTextEditableTarget(checkbox as unknown as EventTarget)).toBe(
            false,
        );
        expect(isTextEditableTarget(range as unknown as EventTarget)).toBe(
            false,
        );
        expect(isTextEditableTarget(null)).toBe(false);
    });

    it("recognizes selectable content while excluding nested controls and media", () => {
        const bubble = new FakeElement({
            tag: "div",
            attrs: { "data-selectable": "true" },
        });
        const paragraph = new FakeElement({ tag: "p", parent: bubble });
        const textNode = { parentElement: paragraph };
        const copyButton = new FakeElement({ tag: "button", parent: bubble });
        const cover = new FakeElement({ tag: "img", parent: bubble });
        const gutter = new FakeElement({
            tag: "span",
            classes: ["agent-diff-gutter"],
            parent: bubble,
        });
        const code = new FakeElement({ tag: "code" });
        const chromeLabel = new FakeElement({ tag: "span" });

        expect(
            isSelectableContentTarget(paragraph as unknown as EventTarget),
        ).toBe(true);
        expect(
            isSelectableContentTarget(textNode as unknown as EventTarget),
        ).toBe(true);
        expect(isSelectableContentTarget(code as unknown as EventTarget)).toBe(
            true,
        );
        expect(
            isSelectableContentTarget(copyButton as unknown as EventTarget),
        ).toBe(false);
        expect(isSelectableContentTarget(cover as unknown as EventTarget)).toBe(
            false,
        );
        expect(
            isSelectableContentTarget(gutter as unknown as EventTarget),
        ).toBe(false);
        expect(
            isSelectableContentTarget(chromeLabel as unknown as EventTarget),
        ).toBe(false);
    });

    it("blocks contextmenu on chrome and images, allows editable inputs and selected content", () => {
        const { doc, dispatch, state } = createFakeDocument();
        const uninstall = installNativeInteraction(doc);

        const desktopLabel = new FakeElement({ tag: "span" });
        const coverImage = new FakeElement({ tag: "img" });
        const input = new FakeElement({
            tag: "input",
            attrs: { type: "search" },
        });
        const bubble = new FakeElement({
            tag: "div",
            attrs: { "data-selectable": "true" },
        });
        const messageText = new FakeElement({ tag: "p", parent: bubble });
        const bubbleButton = new FakeElement({ tag: "button", parent: bubble });

        expect(
            dispatch("contextmenu", { target: desktopLabel }).defaultPrevented,
        ).toBe(true);
        expect(
            dispatch("contextmenu", { target: coverImage }).defaultPrevented,
        ).toBe(true);
        expect(
            dispatch("contextmenu", { target: input }).defaultPrevented,
        ).toBe(false);
        // Selectable area with no active selection still blocks default webpage context menu.
        expect(
            dispatch("contextmenu", { target: messageText }).defaultPrevented,
        ).toBe(true);

        state.selectionCollapsed = false;
        state.selectionText = "可复制内容";
        expect(
            dispatch("contextmenu", { target: messageText }).defaultPrevented,
        ).toBe(false);
        expect(
            dispatch("contextmenu", { target: bubbleButton }).defaultPrevented,
        ).toBe(true);
        expect(
            dispatch("contextmenu", { target: desktopLabel }).defaultPrevented,
        ).toBe(true);

        uninstall();
        expect(
            dispatch("contextmenu", { target: desktopLabel }).defaultPrevented,
        ).toBe(false);
    });

    it("blocks dragging images, links, and non-editable chrome unless opted in", () => {
        const { doc, dispatch } = createFakeDocument();
        const uninstall = installNativeInteraction(doc);

        const coverImage = new FakeElement({ tag: "img" });
        const iconSvg = new FakeElement({ tag: "svg" });
        const link = new FakeElement({ tag: "a" });
        const allowedDrag = new FakeElement({
            tag: "img",
            attrs: { "data-allow-drag": "true" },
        });
        const textarea = new FakeElement({ tag: "textarea" });
        const desktopCard = new FakeElement({ tag: "div" });

        expect(
            dispatch("dragstart", { target: coverImage }).defaultPrevented,
        ).toBe(true);
        expect(
            dispatch("dragstart", { target: iconSvg }).defaultPrevented,
        ).toBe(true);
        expect(dispatch("dragstart", { target: link }).defaultPrevented).toBe(
            true,
        );
        expect(
            dispatch("dragstart", { target: desktopCard }).defaultPrevented,
        ).toBe(true);
        expect(
            dispatch("dragstart", { target: allowedDrag }).defaultPrevented,
        ).toBe(false);
        expect(
            dispatch("dragstart", { target: textarea }).defaultPrevented,
        ).toBe(false);

        const dataTransfer = { dropEffect: "copy" };
        expect(
            dispatch("dragover", { target: desktopCard, dataTransfer })
                .defaultPrevented,
        ).toBe(true);
        expect(dataTransfer.dropEffect).toBe("none");
        expect(dispatch("drop", { target: desktopCard }).defaultPrevented).toBe(
            true,
        );

        const dropZone = new FakeElement({
            tag: "div",
            attrs: { "data-drop-zone": "true" },
        });
        expect(
            dispatch("dragover", { target: dropZone }).defaultPrevented,
        ).toBe(false);
        expect(dispatch("drop", { target: dropZone }).defaultPrevented).toBe(
            false,
        );

        uninstall();
    });

    it("blocks browser save/print/source shortcuts and non-editable select-all", () => {
        const desktop = new FakeElement({ tag: "div" });
        const input = new FakeElement({
            tag: "input",
            attrs: { type: "text" },
        });
        const { doc, dispatch, state } = createFakeDocument({
            activeElement: desktop,
        });
        const uninstall = installNativeInteraction(doc);

        for (const key of ["s", "p", "u"]) {
            expect(
                dispatch("keydown", {
                    key,
                    metaKey: true,
                    ctrlKey: false,
                    altKey: false,
                    shiftKey: false,
                    target: desktop,
                }).defaultPrevented,
            ).toBe(true);
        }

        // Cmd/Ctrl+A outside editable inputs is blocked.
        expect(
            dispatch("keydown", {
                key: "a",
                metaKey: true,
                ctrlKey: false,
                altKey: false,
                shiftKey: false,
                target: desktop,
            }).defaultPrevented,
        ).toBe(true);

        // Cmd/Ctrl+A inside an editable input is preserved.
        state.activeElement = input;
        expect(
            dispatch("keydown", {
                key: "a",
                metaKey: true,
                ctrlKey: false,
                altKey: false,
                shiftKey: false,
                target: input,
            }).defaultPrevented,
        ).toBe(false);

        // App shortcuts like Cmd/Ctrl+K and Cmd+Shift+R remain untouched.
        expect(
            dispatch("keydown", {
                key: "k",
                metaKey: true,
                ctrlKey: false,
                altKey: false,
                shiftKey: false,
                target: desktop,
            }).defaultPrevented,
        ).toBe(false);
        expect(
            dispatch("keydown", {
                key: "r",
                metaKey: true,
                ctrlKey: false,
                altKey: false,
                shiftKey: true,
                target: desktop,
            }).defaultPrevented,
        ).toBe(false);

        uninstall();
    });

    it("blocks sub-12px typography sizes and 12px monospace code in check-boundaries", async () => {
        const { transform } = await import("esbuild");
        const boundariesModuleUrl = new URL(
            "./check-boundaries.mjs",
            import.meta.url,
        ).href;
        const { auditCssTypography, auditJsxTypography } = (await import(
            boundariesModuleUrl
        )) as {
            auditCssTypography: (css: string, relative: string) => string[];
            auditJsxTypography: (code: string, relative: string) => string[];
        };
        const compile = async (tsx: string) =>
            (
                await transform(tsx, {
                    loader: "tsx",
                    jsx: "transform",
                    jsxFactory: "auditElement",
                })
            ).code;

        expect(
            auditJsxTypography(
                await compile(`<Text size="xsm">细字</Text>`),
                "a.tsx",
            ),
        ).toHaveLength(1);
        expect(
            auditJsxTypography(
                await compile(`<Text {...rest} size="2xs">极小</Text>`),
                "a.tsx",
            ),
        ).toHaveLength(1);
        expect(
            auditJsxTypography(
                await compile(`<Text type="code" size="sm">id</Text>`),
                "a.tsx",
            ),
        ).toHaveLength(1);
        expect(
            auditJsxTypography(
                await compile(`
                    // size="xsm" in comment must be ignored
                    <>
                        <Text type="supporting">正常辅助文案</Text>
                        <Text type="code">14px-code</Text>
                        <Text size="sm" color="secondary">12px-status</Text>
                    </>
                `),
                "a.tsx",
            ),
        ).toEqual([]);

        expect(
            auditCssTypography(
                "p { font-size: var(--font-size-xs); }",
                "a.css",
            ),
        ).toHaveLength(1);
        expect(
            auditCssTypography(
                "/* --font-size-xs */ p { font-size: var(--font-size-sm); }",
                "a.css",
            ),
        ).toEqual([]);
    });

    it("blocks custom theme/locale providers in subapps and validates both createAppScaffold templates", async () => {
        const { mkdtemp, readFile, rm } = await import("node:fs/promises");
        const { tmpdir } = await import("node:os");
        const path = await import("node:path");
        const { transform } = await import("esbuild");
        const boundariesModuleUrl = new URL(
            "./check-boundaries.mjs",
            import.meta.url,
        ).href;
        const scaffoldModuleUrl = new URL("./create-app.mjs", import.meta.url)
            .href;
        const { auditJsxTypography, auditSubappThemeAndLocale } = (await import(
            boundariesModuleUrl
        )) as {
            auditJsxTypography: (code: string, relative: string) => string[];
            auditSubappThemeAndLocale: (
                source: string,
                code: string,
                relative: string,
            ) => string[];
        };
        const { createAppScaffold } = (await import(scaffoldModuleUrl)) as {
            createAppScaffold: (opts: {
                id: string;
                name: string;
                destination: string;
                withProtocol?: boolean;
            }) => Promise<unknown>;
        };
        const compile = async (tsx: string) =>
            (
                await transform(tsx, {
                    loader: "tsx",
                    jsx: "transform",
                    jsxFactory: "auditElement",
                })
            ).code;

        const badThemeSource = `
            import { Theme } from "@astryxdesign/core";
            import { neutralTheme } from "@astryxdesign/theme-neutral/built";
            export function Bad() { return <Theme theme={neutralTheme}>hi</Theme>; }
        `;
        expect(
            auditSubappThemeAndLocale(
                badThemeSource,
                await compile(badThemeSource),
                "bad.tsx",
            ).length,
        ).toBeGreaterThanOrEqual(2);

        const badDefineTheme = `
            import { defineTheme } from "@astryxdesign/core";
            const custom = defineTheme({ name: "custom" });
            export default custom;
        `;
        expect(
            auditSubappThemeAndLocale(badDefineTheme, "", "custom.ts"),
        ).toHaveLength(1);

        const okAppSource = `
            // <Theme> in comment must be ignored
            import { AppBoundary } from "@skynet/app-sdk/react";
            import { Heading } from "@astryxdesign/core";
            export function Ok() { return <AppBoundary><Heading level={1}>标题</Heading></AppBoundary>; }
        `;
        expect(
            auditSubappThemeAndLocale(
                okAppSource,
                await compile(okAppSource),
                "ok.tsx",
            ),
        ).toEqual([]);

        const tempRoot = await mkdtemp(
            path.join(tmpdir(), "skynet-scaffold-test-"),
        );
        try {
            const sampleNames = [
                {
                    slug: "long-zh",
                    name: "这是一个用于验收换行与排版的超长中文独立应用名称",
                },
                {
                    slug: "braces",
                    name: "数学笔记 {x}",
                },
                {
                    slug: "angle",
                    name: "研发 < 内测版 & 测试>",
                },
            ];
            for (const withProtocol of [false, true]) {
                for (const sample of sampleNames) {
                    const dir = path.join(
                        tempRoot,
                        `${withProtocol ? "proto" : "plain"}-${sample.slug}`,
                    );
                    await createAppScaffold({
                        id: `${withProtocol ? "demo-proto" : "demo-plain"}-${sample.slug}`,
                        name: sample.name,
                        destination: dir,
                        withProtocol,
                    });
                    const view = await readFile(
                        path.join(dir, "src/view.tsx"),
                        "utf8",
                    );
                    const html = await readFile(
                        path.join(dir, "index.html"),
                        "utf8",
                    );
                    const code = await compile(view);
                    const nativeTags = [
                        ...code.matchAll(/\bauditElement\(\s*"([^"]+)"/g),
                    ].map((m) => m[1]);
                    expect(nativeTags).toEqual([]);
                    expect(auditJsxTypography(code, "src/view.tsx")).toEqual(
                        [],
                    );
                    expect(
                        auditSubappThemeAndLocale(view, code, "src/view.tsx"),
                    ).toEqual([]);
                    expect(view).toContain(
                        `const APP_NAME = ${JSON.stringify(sample.name)};`,
                    );
                    expect(view).toContain("AppBoundary");
                    expect(view).toContain("EmptyState");
                    expect(view).toContain("Heading");
                    expect(view).toContain("Banner");
                    if (sample.name.includes("<")) {
                        expect(html).toContain("&lt;");
                        expect(html).toContain("&amp;");
                        expect(html).not.toContain(
                            `<title>${sample.name}</title>`,
                        );
                    }
                }
            }
        } finally {
            await rm(tempRoot, { recursive: true, force: true });
        }
    });
});
