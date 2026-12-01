import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

export const clientWorkspace =
    process.env.SKYNET_CLIENT_WORKSPACE ??
    fileURLToPath(new URL("../", import.meta.url));

export async function saveGenerated(file, content) {
    const current = await readFile(file, "utf8").catch((error) => {
        if (error.code !== "ENOENT") throw error;
    });
    if (current === content) return;
    if (process.argv.includes("--check"))
        throw new Error(
            `生成文件已过期：${file}。请在仓库根目录运行 make format。`,
        );
    await writeFile(file, content);
}
