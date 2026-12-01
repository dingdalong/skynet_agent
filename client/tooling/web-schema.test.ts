import { describe, expect, it } from "vitest";
import { checkSchema, validateSchema } from "../packages/web-host/src/schema";

const action = {
    type: "object",
    additionalProperties: false,
    required: ["target", "tags"],
    properties: {
        target: { type: "string", minLength: 1, maxLength: 4 },
        tags: {
            type: "array",
            maxItems: 2,
            items: { type: "string", enum: ["a", "b"] },
        },
        count: { type: "integer", minimum: 0, maximum: 3 },
        ratio: { type: "number", minimum: 0.5 },
        enabled: { type: "boolean" },
        empty: { type: "null" },
        mode: {
            type: "object",
            additionalProperties: false,
            properties: { kind: { type: "string" } },
            enum: [{ kind: "fast" }],
        },
    },
};

describe("browser action schema", () => {
    it("accepts the closed subset and values within every bound", () => {
        expect(() => checkSchema(action)).not.toThrow();
        expect(() =>
            validateSchema(
                {
                    target: "😀abc",
                    tags: ["a", "b"],
                    count: 3,
                    ratio: 0.5,
                    enabled: false,
                    empty: null,
                    mode: { kind: "fast" },
                },
                action,
            ),
        ).not.toThrow();
        expect(() =>
            validateSchema({ target: "a", tags: [] }, action),
        ).not.toThrow();
    });

    it.each([
        ["missing type", {}],
        ["unknown type", { type: "date" }],
        ["unknown keyword", { type: "string", format: "uri" }],
        ["keyword for another type", { type: "string", maximum: 1 }],
        ["open object", { type: "object" }],
        [
            "required without property",
            { type: "object", additionalProperties: false, required: ["x"] },
        ],
        [
            "duplicate required",
            {
                type: "object",
                additionalProperties: false,
                required: ["x", "x"],
                properties: { x: { type: "null" } },
            },
        ],
        [
            "empty property name",
            {
                type: "object",
                additionalProperties: false,
                properties: { "": { type: "null" } },
            },
        ],
        ["array without items", { type: "array" }],
        ["fractional length", { type: "string", maxLength: 1.5 }],
        ["oversized length", { type: "string", maxLength: 65_537 }],
        [
            "oversized maxItems",
            { type: "array", items: { type: "null" }, maxItems: 1025 },
        ],
        ["reversed length", { type: "string", minLength: 3, maxLength: 2 }],
        ["reversed range", { type: "number", minimum: 3, maximum: 2 }],
        ["infinite bound", { type: "number", maximum: Infinity }],
        ["empty enum", { type: "string", enum: [] }],
    ])("rejects an unsupported schema: %s", (_name, schema) => {
        expect(() => checkSchema(schema)).toThrow("schema 不受支持");
    });

    it("rejects enum choices that do not match their own type", () => {
        expect(() => checkSchema({ type: "string", enum: [1] })).toThrow(
            "不符合 schema",
        );
    });

    it("accepts sixteen schema levels and rejects a seventeenth", () => {
        const nested = (depth: number) => {
            let schema: Record<string, unknown> = { type: "null" };
            for (let level = 1; level < depth; level++)
                schema = { type: "array", items: schema };
            return schema;
        };
        expect(() => checkSchema(nested(16))).not.toThrow();
        expect(() => checkSchema(nested(17))).toThrow("schema 不受支持");
    });

    it.each([
        ["non-object", []],
        ["missing required", { target: "a" }],
        ["unknown field", { target: "a", tags: [], extra: 1 }],
        ["short string", { target: "", tags: [] }],
        ["long string", { target: "abcde", tags: [] }],
        ["too many items", { target: "a", tags: ["a", "b", "a"] }],
        ["enum mismatch", { target: "a", tags: ["c"] }],
        ["fractional integer", { target: "a", tags: [], count: 1.5 }],
        ["out of range", { target: "a", tags: [], count: 4 }],
        ["below minimum", { target: "a", tags: [], ratio: 0.25 }],
        ["non-finite number", { target: "a", tags: [], ratio: Infinity }],
        ["boolean as number", { target: "a", tags: [], count: true }],
        ["number as boolean", { target: "a", tags: [], enabled: 0 }],
        [
            "object enum mismatch",
            { target: "a", tags: [], mode: { kind: "slow" } },
        ],
        ["missing null", { target: "a", tags: [], empty: undefined }],
    ])("rejects invalid action data: %s", (_name, value) => {
        expect(() => validateSchema(value, action)).toThrow("不符合 schema");
    });
});
