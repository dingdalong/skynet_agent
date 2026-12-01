import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import protobuf from "protobufjs";

const defaultDirectory = fileURLToPath(
    new URL("../../common/proto/", import.meta.url),
);

export async function loadProtocol(
    entry = "schema.proto",
    directory = defaultDirectory,
) {
    const root = new protobuf.Root();
    root.resolvePath = (_origin, target) => resolve(directory, target);
    await root.load(entry, { keepCase: true });
    return root.resolveAll();
}
