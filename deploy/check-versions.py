#!/usr/bin/env python3
"""按 Git 改动路径提醒核对组件发布号（零手写映射表，默认对比上游分支，仅提醒不阻塞）。"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
IGNORED_PREFIXES = (".plan/", ".github/", ".agents/", "docs/", "deploy/", "server/tests/", "client/tooling/")
IGNORED_FILES = {"server/TODO", "makefile", "Makefile"}


def run_git(args: list[str], cwd: Path = ROOT) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-c", "core.quotepath=false", *args], cwd=cwd, capture_output=True, text=True, check=False)


def is_version_file(rel: str) -> bool:
    parts = PurePosixPath(rel).parts
    return (
        (len(parts) == 3 and parts[0] == "server" and parts[2] == "VERSION")
        or (len(parts) == 4 and parts[:2] == ("client", "builtins") and parts[3] == "manifest.json")
        or rel == "client/apps/host/package.json"
    )


def is_ignored(rel: str) -> bool:
    if is_version_file(rel):
        return False
    if rel in IGNORED_FILES or rel.startswith(IGNORED_PREFIXES):
        return True
    if "/tests/" in f"/{rel}" or rel.endswith((".test.ts", ".test.tsx", ".test.mjs", ".spec.ts", "_spec.lua", "_test.mjs")):
        return True
    # 路径里含 /src/ 的 Markdown 属于运行期打包资产，不忽略。
    if rel.endswith(".md") and "/src/" not in f"/{rel}":
        return True
    parts = PurePosixPath(rel).parts
    if len(parts) == 1:
        return True
    if parts[0] == "server" and len(parts) == 2 and parts[1] != "skynet_base":
        return True
    return False


def find_owner_version_file(rel: str) -> str | None:
    if is_version_file(rel):
        return rel
    cur = PurePosixPath(rel).parent
    while cur != PurePosixPath("."):
        for name in ("VERSION", "manifest.json", "package.json"):
            cand = (cur / name).as_posix()
            if is_version_file(cand) and (ROOT / cand).is_file():
                return cand
        cur = cur.parent
    return None


def shared_group(rel: str) -> str:
    parts = PurePosixPath(rel).parts
    return "/".join(parts[:2]) if len(parts) >= 2 else rel


def parse_version(content: str, rel: str) -> str:
    if rel.endswith(".json"):
        try:
            return str(json.loads(content).get("version", "")).strip() or "?"
        except (ValueError, TypeError):
            return "?"
    return content.strip() or "?"


def read_version(rel: str, rev: str | None) -> str | None:
    if rev is None:
        path = ROOT / rel
        return parse_version(path.read_text(encoding="utf-8"), rel) if path.is_file() else None
    proc = run_git(["show", f"{rev}:{rel}"])
    return parse_version(proc.stdout, rel) if proc.returncode == 0 else None


def collect_changes(base: str | None, commit_range: str | None) -> tuple[list[str], str | None, str | None, str]:
    if commit_range:
        proc = run_git(["diff", "--name-only", commit_range])
        if proc.returncode != 0:
            raise RuntimeError(proc.stderr.strip() or f"git diff {commit_range} 失败")
        sep = "..." if "..." in commit_range else ".."
        old_rev, new_rev = (commit_range.split(sep, 1) if sep in commit_range else ("", "HEAD"))
        return sorted({p for p in proc.stdout.splitlines() if p}), (old_rev or None), (new_rev or "HEAD"), commit_range

    target = base
    label = base or ""
    if not target:
        up = run_git(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"])
        if up.returncode == 0 and up.stdout.strip():
            target = up.stdout.strip()
            label = target
        else:
            target = "HEAD"
            label = "工作区未提交改动"

    compare_rev = target
    if target != "HEAD":
        mb = run_git(["merge-base", target, "HEAD"])
        if mb.returncode == 0 and mb.stdout.strip():
            compare_rev = mb.stdout.strip()

    diff = run_git(["diff", "--name-only", compare_rev])
    if diff.returncode != 0:
        raise RuntimeError(diff.stderr.strip() or f"git diff {compare_rev} 失败")
    untracked = run_git(["ls-files", "--others", "--exclude-standard"])
    paths = {p for p in diff.stdout.splitlines() + untracked.stdout.splitlines() if p}
    return sorted(paths), compare_rev, None, label


def main() -> int:
    parser = argparse.ArgumentParser(description="按 Git 改动路径提醒核对组件发布号（仅提醒不阻塞）")
    parser.add_argument("--base", help="对比基线 ref（默认当前分支的上游分支，无上游时回退为未提交改动）")
    parser.add_argument("--range", dest="commit_range", help="仅统计指定提交区间（例如 origin/main..HEAD）")
    args = parser.parse_args()

    try:
        changed, old_rev, new_rev, label = collect_changes(args.base, args.commit_range)
    except (RuntimeError, OSError) as exc:
        print(f"组件版本核对：跳过（{exc}）", file=sys.stderr)
        return 0

    touched_versions = {p for p in changed if is_version_file(p)}
    direct: dict[str, list[str]] = {}
    shared: set[str] = set()

    for rel in changed:
        if is_ignored(rel) or rel in touched_versions:
            continue
        owner = find_owner_version_file(rel)
        if owner:
            direct.setdefault(owner, []).append(rel)
        else:
            shared.add(shared_group(rel))

    version_files = sorted(touched_versions | set(direct))
    if not version_files and not shared:
        print(f"组件版本核对（对比 {label}）：未涉及组件运行期代码或共享层。")
        return 0

    print(f"组件版本核对（对比 {label}，详见 隐式约定.md#组件版本）：")
    missing = 0
    for vf in version_files:
        old_ver = read_version(vf, old_rev) if old_rev else None
        cur_ver = read_version(vf, new_rev) or "?"
        bumped = vf in touched_versions and (old_ver is None or old_ver != cur_ver)
        if bumped:
            ver_text = f"{old_ver} -> {cur_ver}" if old_ver else cur_ver
            print(f"  [已更新] {vf} ({ver_text})")
        elif vf in direct:
            missing += 1
            samples = ", ".join(direct[vf][:3])
            more = f" 等 {len(direct[vf])} 处" if len(direct[vf]) > 3 else ""
            print(f"  [直接改动·未升版] {vf} (当前 {cur_ver}) <- {samples}{more}")
        else:
            print(f"  [版本文件已动·版本号未变] {vf} ({cur_ver})")

    for group in sorted(shared):
        print(f"  [共享层/未归属·请核对下游] 改了 {group}，请核对受影响的下游组件发布号")

    if missing:
        print(f"提醒：有 {missing} 个直接改动组件尚未递增发布号，若属功能/缺陷修复请同步递增。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
