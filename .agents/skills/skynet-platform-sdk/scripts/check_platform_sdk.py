#!/usr/bin/env python3
"""Validate platform_sdk docs coverage/links and audit cross-project reuse."""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
PLATFORM_ROOT = REPO_ROOT / "server" / "platform_sdk"
README_DOC = PLATFORM_ROOT / "README.md"
DOCS_DIR = PLATFORM_ROOT / "docs"
SKILL_DOC = Path(__file__).resolve().parents[1] / "SKILL.md"
SERVER_PROJECTS = ("gateway", "app_center", "app_builder", "sandbox_manager", "agent")

LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*$")
SOCKET_BIND_RE = re.compile(r"\bsocket\.bind\b")
GETENV_RE = re.compile(r"\b(?:os|skynet)\.getenv\b")
LUA_FUNC_RE = re.compile(
    r"^\s*(?:local\s+function\s+([a-zA-Z_][a-zA-Z0-9_]*)|function\s+[a-zA-Z_][a-zA-Z0-9_]*[.:]([a-zA-Z_][a-zA-Z0-9_]*))\s*\("
)

IGNORED_FUNC_NAMES = {
    "ctor",
    "init",
    "close",
    "status",
    "handle_request",
    "drain",
    "disconnect",
    "new",
    "main",
    "run",
    "start",
    "stop",
    "open",
    "read",
    "write",
    "save",
    "load",
    "delete",
    "remove",
    "update",
    "create",
    "get",
    "set",
    "list",
    "check",
    "validate",
    "parse",
    "encode",
    "decode",
    "format",
    "failure",
    "cleanup",
    "reset",
    "send",
    "call",
    "request",
    "reply",
    "append",
    "merge",
    "copy",
    "clone",
    "trim",
    "split",
    "join",
}


def github_slug(heading: str) -> str:
    text = heading.strip().lower()
    text = re.sub(r"`([^`]*)`", r"\1", text)
    text = re.sub(r"[^\w\u4e00-\u9fff\s-]", "", text)
    text = re.sub(r"\s+", "-", text)
    return text.strip("-")


def collect_headings(md_path: Path) -> set[str]:
    slugs: set[str] = set()
    in_code = False
    for line in md_path.read_text(encoding="utf-8").splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        match = HEADING_RE.match(line)
        if match:
            slugs.add(github_slug(match.group(1)))
    return slugs


def strip_code_blocks(text: str) -> str:
    out: list[str] = []
    in_code = False
    for line in text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if not in_code:
            out.append(line)
    return "\n".join(out)


def check_trailing_newline(path: Path, errors: list[str]) -> None:
    raw = path.read_bytes()
    rel = path.relative_to(REPO_ROOT)
    if b"\r\n" in raw:
        errors.append(f"{rel}: 换行符必须为 LF")
    if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
        errors.append(f"{rel}: 文件末尾必须有且仅有一个换行符")


def check_links(md_path: Path, errors: list[str]) -> set[Path]:
    resolved_targets: set[Path] = set()
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    heading_cache: dict[Path, set[str]] = {}
    for target in LINK_RE.findall(text):
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        path_part, _, anchor = target.partition("#")
        dest = (md_path.parent / path_part).resolve() if path_part else md_path.resolve()
        if not dest.exists():
            errors.append(f"{md_path.relative_to(REPO_ROOT)}: 悬空链接 ({target})")
            continue
        resolved_targets.add(dest)
        if anchor and dest.is_file() and dest.suffix == ".md":
            if dest not in heading_cache:
                heading_cache[dest] = collect_headings(dest)
            if anchor.lower() not in heading_cache[dest]:
                # 兼容显式 <a id="..."> 锚点
                anchor_pat = re.compile(rf'<a\s+id="{re.escape(anchor)}"\s*>', re.I)
                if not anchor_pat.search(dest.read_text(encoding="utf-8")):
                    errors.append(
                        f"{md_path.relative_to(REPO_ROOT)}: 找不到锚点 #{anchor} (目标 {dest.relative_to(REPO_ROOT)})"
                    )
    return resolved_targets


def discover_platform_assets() -> tuple[list[Path], list[Path], list[Path]]:
    lua_files = sorted(PLATFORM_ROOT.joinpath("src").rglob("*.lua"))
    native_files = sorted(PLATFORM_ROOT.joinpath("native").glob("*.c"))
    testkit_files = sorted(PLATFORM_ROOT.joinpath("tests", "testkit").glob("*.lua"))
    return lua_files, native_files, testkit_files


def check_lua_redlines(errors: list[str]) -> tuple[int, int]:
    roots: list[tuple[Path, bool]] = [
        (PLATFORM_ROOT / "src", False),
        (PLATFORM_ROOT / "tests" / "testkit", False),
    ]
    for project in SERVER_PROJECTS:
        roots.append((REPO_ROOT / "server" / project / "src", True))

    scanned = 0
    scanned_getenv = 0
    for root, check_getenv in roots:
        if not root.is_dir():
            continue
        for lua_file in sorted(root.rglob("*.lua")):
            scanned += 1
            if check_getenv:
                scanned_getenv += 1
            rel_repo = lua_file.relative_to(REPO_ROOT).as_posix()
            for lineno, line in enumerate(lua_file.read_text(encoding="utf-8").splitlines(), start=1):
                code_line = line.split("--", 1)[0]
                if SOCKET_BIND_RE.search(code_line):
                    errors.append(
                        f"禁止在 Skynet 服务或测试工具中对管道使用 socket.bind (SB-004): "
                        f"{rel_repo}:{lineno}: {line.strip()}"
                    )
                if check_getenv and GETENV_RE.search(code_line):
                    errors.append(
                        f"禁止在业务节点源码中直接调用 os.getenv / skynet.getenv"
                        f"（配置应从 etc/cfg/ 经 platform.config.load 读取）: "
                        f"{rel_repo}:{lineno}: {line.strip()}"
                    )
    return scanned, scanned_getenv


def run_check() -> list[str]:
    errors: list[str] = []
    for doc in (README_DOC, SKILL_DOC):
        if not doc.is_file():
            errors.append(f"缺少必要文档: {doc.relative_to(REPO_ROOT)}")
            return errors
        check_trailing_newline(doc, errors)

    doc_targets = check_links(README_DOC, errors)
    check_links(SKILL_DOC, errors)

    if DOCS_DIR.is_dir():
        for topic in sorted(DOCS_DIR.glob("*.md")):
            check_trailing_newline(topic, errors)
            doc_targets |= check_links(topic, errors)

    lua_files, native_files, testkit_files = discover_platform_assets()
    for path in lua_files + native_files + testkit_files:
        if path.resolve() not in doc_targets:
            errors.append(
                f"platform_sdk 文档未登记模块: {path.relative_to(PLATFORM_ROOT)}"
            )

    scanned_lua, scanned_getenv = check_lua_redlines(errors)

    if not errors:
        print(
            f"平台 SDK 自检通过：已覆盖 {len(lua_files)} 个 Lua 模块、{len(native_files)} 个原生 C 模块、"
            f"{len(testkit_files)} 个测试工具模块，扫描 {scanned_lua} 个平台及业务源码文件（其中 {scanned_getenv} 个业务节点源码同时检查 getenv）"
            f"无 socket.bind 与 getenv 红线违规，全部链接有效。"
        )
    return errors


def run_audit() -> None:
    print("\n=== 定期跨节点整合巡检线索（只读） ===")

    lualib_by_rel: dict[str, list[str]] = defaultdict(list)
    funcs_by_name: dict[str, set[str]] = defaultdict(set)
    func_locations: dict[str, list[str]] = defaultdict(list)
    smells: list[str] = []

    for project in SERVER_PROJECTS:
        src_root = REPO_ROOT / "server" / project / "src"
        if not src_root.is_dir():
            continue
        lualib_root = src_root / "lualib"
        if lualib_root.is_dir():
            for lua_file in sorted(lualib_root.rglob("*.lua")):
                rel = lua_file.relative_to(lualib_root).as_posix()
                lualib_by_rel[rel].append(project)

        for lua_file in sorted(src_root.rglob("*.lua")):
            rel_repo = lua_file.relative_to(REPO_ROOT).as_posix()
            lines = lua_file.read_text(encoding="utf-8").splitlines()
            for lineno, line in enumerate(lines, start=1):
                code_line = line.split("--", 1)[0]
                match = LUA_FUNC_RE.match(code_line)
                if match:
                    name = match.group(1) or match.group(2)
                    if name and not name.startswith("_") and name not in IGNORED_FUNC_NAMES:
                        funcs_by_name[name].add(project)
                        func_locations[name].append(f"{rel_repo}:{lineno}")
                if re.search(r"\bio\.popen\s*\(", code_line):
                    smells.append(f"[阻塞 io.popen] {rel_repo}:{lineno}: {line.strip()}")
                if re.search(r"local\s+function\s+(?:deep_)?copy_?table\b", code_line):
                    smells.append(f"[疑似重造 table.copy] {rel_repo}:{lineno}: {line.strip()}")

    print("\n1. 各业务项目 src/lualib 模块分布：")
    for rel, projects in sorted(lualib_by_rel.items()):
        tag = "  <-- 跨项目同名候选" if len(projects) >= 2 else ""
        print(f"  - {rel}: {', '.join(projects)}{tag}")

    shared_funcs = {
        name: sorted(projects)
        for name, projects in funcs_by_name.items()
        if len(projects) >= 2
    }
    print(f"\n2. 跨 ≥ 2 个项目的同名函数候选（共 {len(shared_funcs)} 项，人工核对是否值得上提）：")
    if not shared_funcs:
        print("  （无）")
    else:
        for name, projects in sorted(shared_funcs.items()):
            locs = ", ".join(func_locations[name][:6])
            more = " ..." if len(func_locations[name]) > 6 else ""
            print(f"  - {name} ({', '.join(projects)}): {locs}{more}")

    print(f"\n3. 红线与疑似重造轮子扫描（共 {len(smells)} 项）：")
    if not smells:
        print("  （无）")
    else:
        for item in smells:
            print(f"  - {item}")


def main() -> int:
    parser = argparse.ArgumentParser(description="校验 platform_sdk 文档覆盖与链接并辅助跨项目整合巡检")
    parser.add_argument(
        "--audit",
        action="store_true",
        help="额外扫描 gateway/app_center/app_builder/sandbox_manager/agent 源码输出跨项目复用与红线巡检线索",
    )
    args = parser.parse_args()

    errors = run_check()
    if errors:
        print(f"平台 SDK 自检失败（共 {len(errors)} 项）：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    if args.audit:
        run_audit()
    return 0


if __name__ == "__main__":
    sys.exit(main())
