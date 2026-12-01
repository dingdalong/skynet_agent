import { createHash } from "node:crypto";
import { readdir, readFile } from "node:fs/promises";
import path from "node:path";

// Stable relative paths make identical inputs produce the same build number on every checkout.
export async function fileHashes(folder, ignore = () => false) {
    const hashes = {};
    async function walk(relative) {
        const entries = await readdir(path.join(folder, relative), {
            withFileTypes: true,
        });
        for (const entry of entries.sort((a, b) =>
            a.name < b.name ? -1 : a.name > b.name ? 1 : 0,
        )) {
            if (ignore(entry.name)) continue;
            const file = path.join(relative, entry.name);
            if (entry.isDirectory()) await walk(file);
            else if (entry.isFile())
                hashes[file] = createHash("sha256")
                    .update(await readFile(path.join(folder, file)))
                    .digest("hex");
        }
    }
    await walk("");
    return hashes;
}
