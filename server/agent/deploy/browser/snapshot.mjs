const MAX_ELEMENTS_DEFAULT = 80;
const MAX_ELEMENTS_LIMIT = 200;
const MAX_FRAME_TEXT = 1800;
const MAX_TOTAL_TEXT = 6000;

export async function describeFrame(frame, index) {
    let title = "";
    let name = frame.name() || "";
    if (index > 0) {
        try {
            const element = await frame.frameElement();
            title = (await element.getAttribute("title")) || "";
            if (!name) name = (await element.getAttribute("name")) || "";
            if (!title) title = (await element.getAttribute("aria-label")) || "";
        } catch {
            // Frame may have detached or been replaced while inspecting.
        }
    }
    return {
        index,
        main: index === 0,
        name,
        title,
        url: frame.url(),
    };
}

export async function resolveFrame(page, selector) {
    const frames = page.frames();
    if (selector === undefined || selector === null || selector === "" || selector === "main" || selector === "0") {
        return page.mainFrame();
    }
    const raw = String(selector).trim();
    if (/^\d+$/.test(raw)) {
        const index = Number(raw);
        if (index >= 0 && index < frames.length) return frames[index];
        throw new Error(`找不到 iframe 索引: ${raw}`);
    }
    const lower = raw.toLowerCase();
    for (let index = 0; index < frames.length; index++) {
        const meta = await describeFrame(frames[index], index);
        if (
            meta.title.toLowerCase() === lower ||
            meta.name.toLowerCase() === lower ||
            meta.title.toLowerCase().includes(lower) ||
            meta.name.toLowerCase().includes(lower) ||
            meta.url.toLowerCase().includes(lower)
        ) {
            return frames[index];
        }
    }
    throw new Error(`找不到匹配的 iframe: ${raw}`);
}

export async function captureSnapshot(page, options = {}) {
    const generation = options.generation ?? Date.now();
    const maxElements = Math.max(
        1,
        Math.min(MAX_ELEMENTS_LIMIT, Number(options.maxElements) || MAX_ELEMENTS_DEFAULT),
    );
    const frameFilter = options.frame;
    const allFrames = page.frames();
    const targetFrames = [];

    if (frameFilter && frameFilter !== "all") {
        const matched = await resolveFrame(page, frameFilter);
        const index = allFrames.indexOf(matched);
        targetFrames.push({ frame: matched, index: index >= 0 ? index : 0 });
    } else {
        for (let index = 0; index < allFrames.length; index++) {
            targetFrames.push({ frame: allFrames[index], index });
        }
    }

    const refs = new Map();
    const frameSummaries = [];
    const lines = [];
    let collected = 0;
    let nextRefId = Number.isInteger(options.startRefId) && options.startRefId > 0 ? options.startRefId : 1;
    let remainingText = MAX_TOTAL_TEXT;

    for (const { frame, index } of targetFrames) {
        if (frame.isDetached()) continue;
        const meta = await describeFrame(frame, index);
        const remainingElements = maxElements - collected;
        let extracted;
        try {
            extracted = await frame.evaluate(
                ({ gen, limit, textLimit }) => {
                    const interactiveSelector = [
                        "a[href]",
                        "button",
                        "input",
                        "textarea",
                        "select",
                        "summary",
                        '[contenteditable="true"]',
                        '[contenteditable=""]',
                        '[role="button"]',
                        '[role="link"]',
                        '[role="textbox"]',
                        '[role="searchbox"]',
                        '[role="combobox"]',
                        '[role="checkbox"]',
                        '[role="radio"]',
                        '[role="switch"]',
                        '[role="tab"]',
                        '[role="menuitem"]',
                        '[role="option"]',
                        '[role="slider"]',
                        '[tabindex]:not([tabindex="-1"])',
                    ].join(",");

                    const clean = (value, maxLen = 100) => {
                        const s = String(value ?? "").replace(/\s+/g, " ").trim();
                        return s.length > maxLen ? `${s.slice(0, maxLen)}…` : s;
                    };

                    const isVisible = (el) => {
                        const style = window.getComputedStyle(el);
                        if (!style || style.display === "none" || style.visibility === "hidden") return false;
                        if (Number(style.opacity) === 0) return false;
                        const rect = el.getBoundingClientRect();
                        return rect.width > 0 && rect.height > 0;
                    };

                    const labelFor = (el) => {
                        const aria = el.getAttribute("aria-label");
                        if (aria && aria.trim()) return clean(aria);
                        const labelledBy = el.getAttribute("aria-labelledby");
                        if (labelledBy) {
                            const texts = labelledBy
                                .split(/\s+/)
                                .map((id) => document.getElementById(id)?.innerText || "")
                                .filter(Boolean);
                            if (texts.length) return clean(texts.join(" "));
                        }
                        if (el.id) {
                            const explicit = document.querySelector(`label[for="${CSS.escape(el.id)}"]`);
                            if (explicit?.innerText) return clean(explicit.innerText);
                        }
                        const wrappingLabel = el.closest("label");
                        if (wrappingLabel && wrappingLabel !== el) {
                            const text = clean(wrappingLabel.innerText);
                            if (text) return text;
                        }
                        if (el.getAttribute("placeholder")) return clean(el.getAttribute("placeholder"));
                        if (el.getAttribute("title")) return clean(el.getAttribute("title"));
                        if (el.getAttribute("alt")) return clean(el.getAttribute("alt"));
                        if (el.tagName === "INPUT" && ["button", "submit", "reset"].includes(el.type)) {
                            return clean(el.value);
                        }
                        return clean(el.innerText || el.textContent || "");
                    };

                    const roleOf = (el) => {
                        const explicit = el.getAttribute("role");
                        if (explicit) return explicit;
                        const tag = el.tagName.toLowerCase();
                        if (tag === "a") return "link";
                        if (tag === "button" || tag === "summary") return "button";
                        if (tag === "textarea") return "textbox";
                        if (tag === "select") return "combobox";
                        if (el.isContentEditable) return "textbox";
                        if (tag === "input") {
                            const type = (el.type || "text").toLowerCase();
                            if (type === "checkbox") return "checkbox";
                            if (type === "radio") return "radio";
                            if (type === "submit" || type === "button" || type === "reset") return "button";
                            return type === "password" ? "password" : "textbox";
                        }
                        return tag;
                    };

                    for (const stale of document.querySelectorAll("[data-skynet-ref]")) {
                        stale.removeAttribute("data-skynet-ref");
                    }

                    const items = [];
                    const seen = new Set();
                    const candidates = limit > 0 ? document.querySelectorAll(interactiveSelector) : [];
                    for (const el of candidates) {
                        if (items.length >= limit) break;
                        if (seen.has(el) || !isVisible(el)) continue;
                        seen.add(el);
                        const localId = `${gen}:${items.length + 1}`;
                        el.setAttribute("data-skynet-ref", localId);
                        const tag = el.tagName.toLowerCase();
                        const role = roleOf(el);
                        const name = labelFor(el);
                        let value;
                        if (tag === "input") {
                            const type = (el.type || "text").toLowerCase();
                            if (type === "password") {
                                value = el.value ? "***" : "";
                            } else if (type !== "checkbox" && type !== "radio" && type !== "button" && type !== "submit") {
                                value = clean(el.value, 80);
                            }
                        } else if (tag === "textarea") {
                            value = clean(el.value, 80);
                        } else if (tag === "select") {
                            value = clean(el.options?.[el.selectedIndex]?.text || el.value, 80);
                        } else if (el.isContentEditable) {
                            value = clean(el.innerText, 80);
                        }
                        items.push({
                            localId,
                            role,
                            name,
                            value: value || undefined,
                            disabled: Boolean(el.disabled || el.getAttribute("aria-disabled") === "true"),
                            checked:
                                typeof el.checked === "boolean" && (el.type === "checkbox" || el.type === "radio")
                                    ? el.checked
                                    : el.getAttribute("aria-checked") === "true"
                                      ? true
                                      : undefined,
                            selected: el.getAttribute("aria-selected") === "true" ? true : undefined,
                            expanded:
                                el.getAttribute("aria-expanded") !== null
                                    ? el.getAttribute("aria-expanded") === "true"
                                    : undefined,
                        });
                    }

                    const rawText = document.body?.innerText || "";
                    const compactText = rawText
                        .split(/\r?\n/)
                        .map((line) => line.replace(/\s+/g, " ").trim())
                        .filter(Boolean)
                        .join("\n");
                    const text =
                        textLimit > 0
                            ? compactText.length > textLimit
                                ? `${compactText.slice(0, textLimit)}\n…`
                                : compactText
                            : "";
                    return { title: document.title || "", items, text };
                },
                {
                    gen: generation,
                    limit: Math.max(0, remainingElements),
                    textLimit: Math.min(MAX_FRAME_TEXT, Math.max(0, remainingText)),
                },
            );
        } catch (error) {
            if (page.isClosed()) throw error;
            continue;
        }

        const headerParts = [`frame ${index}`];
        if (meta.main) headerParts.push("main");
        if (meta.title) headerParts.push(`title=${JSON.stringify(meta.title)}`);
        else if (meta.name) headerParts.push(`name=${JSON.stringify(meta.name)}`);
        if (meta.url && meta.url !== "about:srcdoc") headerParts.push(meta.url);
        else if (meta.url === "about:srcdoc") headerParts.push("srcdoc");

        frameSummaries.push({
            index: meta.index,
            main: meta.main,
            title: meta.title || undefined,
            name: meta.name || undefined,
            url: meta.url,
            elements: extracted.items.length,
        });

        lines.push(`[${headerParts.join(" · ")}]`);
        for (const item of extracted.items) {
            collected += 1;
            const ref = `e${nextRefId}`;
            nextRefId += 1;
            refs.set(ref, { frame, localId: item.localId, role: item.role, name: item.name });
            const flags = [];
            if (item.value !== undefined) flags.push(`value=${JSON.stringify(item.value)}`);
            if (item.checked !== undefined) flags.push(item.checked ? "checked" : "unchecked");
            if (item.selected) flags.push("selected");
            if (item.expanded !== undefined) flags.push(item.expanded ? "expanded" : "collapsed");
            if (item.disabled) flags.push("disabled");
            const suffix = flags.length ? ` (${flags.join(", ")})` : "";
            const label = item.name ? ` ${JSON.stringify(item.name)}` : "";
            lines.push(`- @${ref} ${item.role}${label}${suffix}`);
        }
        if (extracted.text) {
            remainingText = Math.max(0, remainingText - extracted.text.length);
            lines.push("文本摘要:");
            lines.push(extracted.text);
        }
    }

    return {
        refs,
        nextRefId,
        frames: frameSummaries,
        snapshot: lines.join("\n"),
    };
}
