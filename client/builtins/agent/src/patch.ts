import type { PatchFileDiff } from "@skynet/agent-client/types";

export interface PatchFile {
    operation: "Add" | "Delete" | "Update";
    path: string;
    moveTo?: string;
    additions: number;
    deletions: number;
    code: string;
    patch: string;
}

export function parseApplyPatch(patch: string): PatchFile[] | undefined {
    const lines = patch.split(/\r?\n/);
    if (lines.at(-1) === "") lines.pop();
    if (lines[0] !== "*** Begin Patch" || lines.at(-1) !== "*** End Patch") {
        return undefined;
    }

    const files: PatchFile[] = [];
    const end = lines.length - 1;
    const fileHeader = /^\*\*\* (Add|Delete|Update) File: (.+)$/;
    for (let index = 1; index < end;) {
        const start = index;
        const header = fileHeader.exec(lines[index++]);
        if (!header || !header[2].trim()) return undefined;
        const operation = header[1] as PatchFile["operation"];
        let moveTo: string | undefined;
        if (
            operation === "Update" &&
            lines[index].startsWith("*** Move to: ")
        ) {
            moveTo = lines[index++].slice("*** Move to: ".length);
            if (!moveTo.trim()) return undefined;
        }

        const preview: string[] = [];
        let additions = 0;
        let deletions = 0;
        while (index < end && !fileHeader.test(lines[index])) {
            if (operation === "Add") {
                const line = lines[index++];
                if (!line.startsWith("+")) return undefined;
                preview.push(line);
                additions++;
                continue;
            }
            if (operation !== "Update" || !/^@@(?: |$)/.test(lines[index])) {
                return undefined;
            }
            // Context anchors aren't file coordinates, and separate hunks
            // needn't be adjacent even when their anchors are empty.
            if (preview.length) preview.push(" …");
            const startOfHunk = ++index;
            while (index < end && /^[ +\-]/.test(lines[index])) {
                const line = lines[index++];
                if (line[0] === "+") additions++;
                if (line[0] === "-") deletions++;
                preview.push(line);
            }
            if (index === startOfHunk) return undefined;
            if (lines[index] === "*** End of File") index++;
        }

        if (operation === "Update" && !moveTo && !preview.length) {
            return undefined;
        }
        files.push({
            operation,
            path: header[2],
            moveTo,
            additions,
            deletions,
            code: preview.join("\n"),
            patch: [lines[0], ...lines.slice(start, index), lines[end]].join(
                "\n",
            ),
        });
    }
    return files.length ? files : undefined;
}

export interface AppliedDiffRow {
    kind: "context" | "add" | "delete";
    number: number;
    text: string;
}

export interface AppliedPatchFile extends PatchFileDiff {
    hunks: AppliedDiffRow[][];
    additions: number;
    deletions: number;
    copyText: string;
}

export function presentAppliedPatch(
    diffs: PatchFileDiff[] | undefined,
    source: PatchFile[] | undefined,
): AppliedPatchFile[] | undefined {
    if (!diffs?.length) return undefined;
    const files: AppliedPatchFile[] = [];
    for (const file of diffs) {
        if (typeof file.unified_diff !== "string") return undefined;
        const hunks: AppliedDiffRow[][] = [];
        let additions = 0;
        let deletions = 0;
        const lines = file.unified_diff.split("\n");
        if (lines.at(-1) === "") lines.pop();
        for (let index = 0; index < lines.length;) {
            const header = /^@@ -(\d+),(\d+) \+(\d+),(\d+) @@$/.exec(
                lines[index++],
            );
            if (!header) return undefined;
            const range = header.slice(1).map(Number);
            if (!range.every(Number.isSafeInteger)) return undefined;
            let [oldLine, oldRemaining, newLine, newRemaining] = range;
            const rows: AppliedDiffRow[] = [];
            while (index < lines.length && !lines[index].startsWith("@@")) {
                const line = lines[index++];
                if (line === "\\ No newline at end of file") continue;
                const text = line.slice(1);
                switch (line[0]) {
                    case "+":
                        rows.push({ kind: "add", number: newLine++, text });
                        additions++;
                        newRemaining--;
                        break;
                    case "-":
                        rows.push({ kind: "delete", number: oldLine++, text });
                        deletions++;
                        oldRemaining--;
                        break;
                    case " ":
                        rows.push({ kind: "context", number: newLine++, text });
                        oldLine++;
                        oldRemaining--;
                        newRemaining--;
                        break;
                    default:
                        return undefined;
                }
            }
            if (
                oldRemaining ||
                newRemaining ||
                !rows.length ||
                rows.some((row) => row.number < 1)
            ) {
                return undefined;
            }
            hunks.push(rows);
        }
        const input = source?.find((item) => item.path === file.path);
        const copyText = input?.patch ?? file.unified_diff;
        files.push({ ...file, hunks, additions, deletions, copyText });
    }
    return files;
}
