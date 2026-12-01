import { resolve } from "node:path";
import { clientWorkspace, saveGenerated } from "./generated-file.mjs";
import { format } from "prettier";
import { loadProtocol } from "./load-protocol.mjs";

const canonical = (value) =>
    Array.isArray(value)
        ? value.map(canonical)
        : value && typeof value === "object"
          ? Object.fromEntries(
                Object.keys(value)
                    .sort()
                    .map((key) => [key, canonical(value[key])]),
            )
          : value;
for (const [entry, file] of [
    ["agent/schema.proto", "agent-client/src/schema"],
    ["platform.proto", "app-sdk/src/platform"],
]) {
    const output = resolve(clientWorkspace, `packages/${file}.json`);
    const root = await loadProtocol(
        entry,
        resolve(clientWorkspace, "../common/proto"),
    );
    const content = await format(JSON.stringify(canonical(root.toJSON())), {
        parser: "json",
        tabWidth: 2,
    });
    await saveGenerated(output, content);
}
