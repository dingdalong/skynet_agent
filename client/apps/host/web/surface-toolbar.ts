import type { PaneToolbarItem } from "@skynet/contracts";

const closed = (value: Record<string, unknown>, allowed: string[]) =>
    Object.keys(value).every((key) => allowed.includes(key));
const label = (value: unknown): value is string =>
    typeof value === "string" && value.length > 0 && value.length <= 128;

function item(raw: unknown, allowChoices: boolean): PaneToolbarItem {
    if (!raw || typeof raw !== "object" || Array.isArray(raw))
        throw Error("工具栏操作无效");
    const value = raw as Record<string, unknown>;
    if (
        !closed(
            value,
            allowChoices
                ? ["id", "label", "selected", "choices"]
                : ["id", "label", "selected"],
        ) ||
        !label(value.id) ||
        !label(value.label) ||
        (value.selected !== undefined && typeof value.selected !== "boolean")
    )
        throw Error("工具栏操作无效");
    if (
        value.choices !== undefined &&
        (!Array.isArray(value.choices) ||
            value.choices.length > 16 ||
            !allowChoices)
    )
        throw Error("工具栏选项无效");
    return {
        id: value.id,
        label: value.label,
        ...(value.selected !== undefined ? { selected: value.selected } : {}),
        ...(Array.isArray(value.choices)
            ? { choices: value.choices.map((choice) => item(choice, false)) }
            : {}),
    };
}

export function toolbarItems(appId: string, raw: unknown) {
    if (
        !["agent", "settings", "app-center"].includes(appId) ||
        !Array.isArray(raw) ||
        raw.length > 16
    )
        throw Error("工具栏声明无效");
    const items = raw.map((value) => item(value, true));
    const ids = items.flatMap((it) => [
        it.id,
        ...(it.choices ?? []).map((choice) => choice.id),
    ]);
    if (new Set(ids).size !== ids.length) throw Error("工具栏操作重复");
    return items;
}
