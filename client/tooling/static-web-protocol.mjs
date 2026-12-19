import { readFile } from "node:fs/promises";
import path from "node:path";
import protobuf from "protobufjs/light.js";

function generate(schema) {
    const root = protobuf.Root.fromJSON(schema).resolveAll();
    const code = [];
    function visit(namespace) {
        for (const entry of namespace.nestedArray) {
            if (entry instanceof protobuf.Type) {
                // Match protobufjs Type.setup, but compile these functions as part of the bundle.
                code.push(`{
                    const type = root.lookupType(${JSON.stringify(entry.fullName)});
                    const types = type.fieldsArray.map(field => field.resolve().resolvedType);
                    type.ctor = ${protobuf.Type.generateConstructor(entry).toString()};
                    const C = type.ctor;
                    type.encode = ${protobuf.encoder(entry).toString()};
                    type.decode = ${protobuf.decoder(entry).toString()};
                    type.verify = ${protobuf.verifier(entry).toString()};
                    type.fromObject = ${protobuf.converter.fromObject(entry).toString()};
                    type.toObject = ${protobuf.converter.toObject(entry).toString()};
                }`);
            }
            if (entry instanceof protobuf.Namespace) visit(entry);
        }
    }
    visit(root);
    return code.join("\n");
}

// Each descriptor file maps to its own generated codecs. Codecs are selected by
// the descriptor object itself, so an unknown schema fails instead of borrowing another.
const schemas = {
    agentSchema: "packages/agent-client/src/schema.json",
    platformSchema: "packages/app-sdk/src/platform.json",
};

export async function staticAppProtocol(schemaFile) {
    const resolved = path.resolve(schemaFile);
    const code = generate(JSON.parse(await readFile(resolved, "utf8")));
    return {
        name: "skynet-app-static-protocol",
        setup(build) {
            build.onLoad(
                { filter: /\/app-sdk\/src\/static-protocol\.ts$/ },
                (file) => ({
                    resolveDir: path.dirname(file.path),
                    loader: "js",
                    contents: `import protobuf from "protobufjs/light.js";
                import appSchema from ${JSON.stringify(resolved)};
                const {Reader,Writer,util} = protobuf;
                export function prepareStaticProtocol(root,schema) {
                    root.resolveAll();
                    if (schema === appSchema) { ${code} return; }
                    throw Error("独立应用构建缺少该协议的静态编解码器");
                }`,
                }),
            );
        },
    };
}

export async function staticWebProtocol(root) {
    const entries = await Promise.all(
        Object.entries(schemas).map(async ([name, file]) => {
            const source = path.join(root, file);
            const code = generate(JSON.parse(await readFile(source, "utf8")));
            return { name, source, code };
        }),
    );
    const imports = entries
        .map(
            ({ name, source }) =>
                `import ${name} from ${JSON.stringify(source)};`,
        )
        .join("\n");
    const branches = entries
        .map(({ name, code }) => `if (schema === ${name}) { ${code} return; }`)
        .join("\n");
    return {
        name: "skynet-web-static-protocol",
        setup(build) {
            build.onLoad(
                { filter: /\/app-sdk\/src\/static-protocol\.ts$/ },
                (file) => ({
                    resolveDir: path.dirname(file.path),
                    loader: "js",
                    contents: `import protobuf from "protobufjs/light.js";
                ${imports}
                const {Reader,Writer,util} = protobuf;
                export function prepareStaticProtocol(root,schema) {
                    root.resolveAll();
                    ${branches}
                    throw Error("Web 构建缺少该协议的静态编解码器");
                }`,
                }),
            );
        },
    };
}
