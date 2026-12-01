import type { Json } from "@skynet/contracts";
import { HostError } from "./support";

const constraints: Record<string, string[]> = {
    object: ["properties", "required", "additionalProperties"],
    array: ["items", "maxItems"],
    string: ["minLength", "maxLength"],
    integer: ["minimum", "maximum"],
    number: ["minimum", "maximum"],
    boolean: [],
    null: [],
};

type Schema = Record<string, unknown>;
const dictionary = (value: unknown): value is Schema =>
    value !== null && typeof value === "object" && !Array.isArray(value);
const number = (value: unknown): value is number =>
    typeof value === "number" && Number.isFinite(value);
const invalid = () => new HostError("schema", "应用动作 schema 不受支持");

export function checkSchema(
    schema: unknown,
    level = 0,
): asserts schema is Schema {
    if (
        !dictionary(schema) ||
        level >= 16 ||
        typeof schema.type !== "string" ||
        !Object.hasOwn(constraints, schema.type)
    )
        throw invalid();
    if (
        !Object.keys(schema).every(
            (key) =>
                key === "type" ||
                key === "enum" ||
                constraints[schema.type as string].includes(key),
        )
    )
        throw invalid();
    if (schema.type === "object") {
        const properties = schema.properties ?? {};
        const required = schema.required ?? [];
        if (
            schema.additionalProperties !== false ||
            !dictionary(properties) ||
            Object.keys(properties).length > 64 ||
            !Array.isArray(required) ||
            new Set(required).size !== required.length ||
            !required.every(
                (key) =>
                    typeof key === "string" && Object.hasOwn(properties, key),
            )
        )
            throw invalid();
        for (const [key, value] of Object.entries(properties)) {
            if (!key || key.length > 128) throw invalid();
            checkSchema(value, level + 1);
        }
    }
    if (schema.type === "array") checkSchema(schema.items, level + 1);
    for (const key of ["minLength", "maxLength", "maxItems"]) {
        const raw = schema[key];
        if (
            raw !== undefined &&
            (!number(raw) ||
                !Number.isInteger(raw) ||
                raw < 0 ||
                raw > (key === "maxItems" ? 1024 : 65_536))
        )
            throw invalid();
    }
    for (const key of ["minimum", "maximum"]) {
        if (schema[key] !== undefined && !number(schema[key])) throw invalid();
    }
    if (
        limit(schema.minLength, 0) > limit(schema.maxLength, 65_536) ||
        limit(schema.minimum, -Infinity) > limit(schema.maximum, Infinity)
    )
        throw invalid();
    if (schema.enum !== undefined) {
        if (
            !Array.isArray(schema.enum) ||
            schema.enum.length === 0 ||
            schema.enum.length > 64
        )
            throw invalid();
        const { enum: choices, ...base } = schema;
        for (const choice of choices) validateSchema(choice, base, level);
    }
}

function limit(value: unknown, fallback: number) {
    return typeof value === "number" ? value : fallback;
}

function equal(left: unknown, right: unknown): boolean {
    if (left === right) return true;
    if (Array.isArray(left) && Array.isArray(right))
        return (
            left.length === right.length &&
            left.every((value, index) => equal(value, right[index]))
        );
    if (!dictionary(left) || !dictionary(right)) return false;
    const entries = Object.entries(left);
    return (
        entries.length === Object.keys(right).length &&
        entries.every(
            ([key, value]) =>
                Object.hasOwn(right, key) && equal(value, right[key]),
        )
    );
}

export function validateSchema(
    value: unknown,
    schema: Schema,
    level = 0,
): asserts value is Json {
    const wrong = () => new HostError("input", "应用动作数据不符合 schema");
    if (level >= 16) throw wrong();
    switch (schema.type) {
        case "object": {
            if (!dictionary(value)) throw wrong();
            const properties = (schema.properties ?? {}) as Schema;
            if (
                ((schema.required ?? []) as string[]).some(
                    (key) => !Object.hasOwn(value, key),
                )
            )
                throw wrong();
            for (const [key, member] of Object.entries(value)) {
                if (!Object.hasOwn(properties, key)) throw wrong();
                validateSchema(member, properties[key] as Schema, level + 1);
            }
            break;
        }
        case "array":
            if (
                !Array.isArray(value) ||
                value.length > limit(schema.maxItems, 1024)
            )
                throw wrong();
            for (const member of value)
                validateSchema(member, schema.items as Schema, level + 1);
            break;
        case "string":
            if (typeof value !== "string") throw wrong();
            if (
                [...value].length < limit(schema.minLength, 0) ||
                [...value].length > limit(schema.maxLength, 65_536)
            )
                throw wrong();
            break;
        case "integer":
        case "number":
            if (
                !number(value) ||
                (schema.type === "integer" && !Number.isInteger(value)) ||
                value < limit(schema.minimum, -Infinity) ||
                value > limit(schema.maximum, Infinity)
            )
                throw wrong();
            break;
        case "boolean":
            if (typeof value !== "boolean") throw wrong();
            break;
        case "null":
            if (value !== null) throw wrong();
            break;
        default:
            throw wrong();
    }
    if (
        Array.isArray(schema.enum) &&
        !schema.enum.some((choice) => equal(choice, value))
    )
        throw wrong();
}
