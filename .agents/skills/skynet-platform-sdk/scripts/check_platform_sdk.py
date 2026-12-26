#!/usr/bin/env python3
"""Validate platform_sdk docs/links, repo markdown hygiene, Lua redlines, and cross-project reuse."""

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

REPO_REQUIRED_DOCS = (
    "AGENTS.md",
    "README.md",
    "编码与协作规范.md",
    "隐式约定.md",
    "LESSONS.md",
    "server/AGENTS.md",
    "server/编码与协作规范.md",
    "server/隐式约定.md",
    "client/AGENTS.md",
)

LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
# 只匹配源码路径，保留 Markdown 的 #L1 / #l-051 等语义锚点。ASCII 边界允许行号紧接中文。
LINE_REF_RE = re.compile(
    r"(?:\.(?:lua|proto|py|c|h|sh|mk|config|ya?ml|ts|tsx|js|mjs|swift|json)|\b(?:makefile|dockerfile))"
    r"(?::|#L)\d+(?:C\d+)?\b",
    re.ASCII | re.IGNORECASE,
)
HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*$")
ANCHOR_RE = re.compile(r'<a\s+id="([^"]+)"\s*>', re.I)

SOCKET_BIND_RE = re.compile(r"\bsocket\.bind\b")
OS_GETENV_RE = re.compile(r"\bos\.getenv\b")
SKYNET_GETENV_RE = re.compile(r"\bskynet\.getenv\b")
OS_GETENV_ALLOWED = frozenset({"server/platform_sdk/src/lualib/helper/process_runner.lua"})
SKYNET_GETENV_ALLOWED = frozenset({"server/platform_sdk/src/lualib/platform/config.lua"})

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


def rel_repo_str(path: Path) -> str:
    try:
        return path.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        return str(path)


def collect_anchors(md_path: Path) -> set[str]:
    text = md_path.read_text(encoding="utf-8")
    anchors = {a.lower() for a in ANCHOR_RE.findall(text)}
    in_code = False
    for line in text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        match = HEADING_RE.match(line)
        if not match:
            continue
        heading = match.group(1).strip().lower()
        clean = re.sub(r"`([^`]*)`", r"\1", heading)
        slug1 = re.sub(r"[^\w\u4e00-\u9fff\s-]", "", clean)
        anchors.add(re.sub(r"\s+", "-", slug1).strip("-"))
        slug2 = re.sub(r"[`*_~()（）【】「」、，。：:；;？！?!./\\]", "", heading)
        anchors.add(re.sub(r"\s+", "-", slug2).strip("-"))
    return anchors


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
    rel = rel_repo_str(path)
    if b"\r\n" in raw:
        errors.append(f"{rel}: 换行符必须为 LF")
    if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
        errors.append(f"{rel}: 文件末尾必须有且仅有一个换行符")


def check_no_line_refs(md_path: Path, errors: list[str]) -> None:
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    rel = rel_repo_str(md_path)
    for match in LINE_REF_RE.finditer(text):
        errors.append(
            f"{rel}: 文档禁止硬编码源码行号（请改为文件、锚点或符号名）: {match.group(0)}"
        )


def check_links(
    md_path: Path,
    errors: list[str],
    anchor_cache: dict[Path, set[str]] | None = None,
) -> set[Path]:
    resolved_targets: set[Path] = set()
    cache = anchor_cache if anchor_cache is not None else {}
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    for target in LINK_RE.findall(text):
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        path_part, _, anchor = target.partition("#")
        dest = (md_path.parent / path_part).resolve() if path_part else md_path.resolve()
        if not dest.exists():
            errors.append(f"{rel_repo_str(md_path)}: 悬空链接 ({target})")
            continue
        resolved_targets.add(dest)
        if anchor and dest.is_file() and dest.suffix == ".md":
            if dest not in cache:
                cache[dest] = collect_anchors(dest)
            if anchor.lower() not in cache[dest]:
                errors.append(
                    f"{rel_repo_str(md_path)}: 找不到锚点 #{anchor} (目标 {rel_repo_str(dest)})"
                )
    return resolved_targets


def _match_long_bracket(text: str, pos: int) -> int | None:
    """If text[pos:] begins with `[=*[`, return the number of `=` signs, else None."""
    if pos >= len(text) or text[pos] != "[":
        return None
    j = pos + 1
    while j < len(text) and text[j] == "=":
        j += 1
    if j < len(text) and text[j] == "[":
        return j - pos - 1
    return None


def strip_lua_comments(text: str) -> str:
    """Strip Lua line and block comments while preserving line count and string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in ("'", '"'):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(text[i])
                    i += 1
                elif c == quote:
                    break
            continue

        if ch == "[":
            eq = _match_long_bracket(text, i)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + eq + 2)
                if end == -1:
                    out.append(text[i:])
                    break
                out.append(text[i : end + len(close_seq)])
                i = end + len(close_seq)
                continue

        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            eq = _match_long_bracket(text, i + 2)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + 2 + eq + 2)
                if end == -1:
                    comment_slice = text[i:]
                    out.append("\n" * comment_slice.count("\n"))
                    break
                comment_slice = text[i : end + len(close_seq)]
                out.append("\n" * comment_slice.count("\n"))
                i = end + len(close_seq)
                continue
            end = text.find("\n", i + 2)
            if end == -1:
                break
            i = end
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def discover_platform_assets() -> tuple[list[Path], list[Path], list[Path]]:
    lua_files = sorted(PLATFORM_ROOT.joinpath("src").rglob("*.lua"))
    native_files = sorted(PLATFORM_ROOT.joinpath("native").glob("*.c"))
    testkit_files = sorted(PLATFORM_ROOT.joinpath("tests", "testkit").glob("*.lua"))
    return lua_files, native_files, testkit_files


def check_lua_source_redlines(
    rel_repo: str,
    raw_text: str,
    errors: list[str],
    *,
    check_getenv: bool = True,
) -> None:
    raw_lines = raw_text.splitlines()
    code_lines = strip_lua_comments(raw_text).splitlines()
    for lineno, code_line in enumerate(code_lines, start=1):
        raw_line = raw_lines[lineno - 1].strip() if lineno - 1 < len(raw_lines) else code_line.strip()
        if SOCKET_BIND_RE.search(code_line):
            errors.append(
                f"禁止在 Skynet 服务或测试工具中对管道使用 socket.bind (SB-004): "
                f"{rel_repo}:{lineno}: {raw_line}"
            )
        if check_getenv:
            if rel_repo not in OS_GETENV_ALLOWED and OS_GETENV_RE.search(code_line):
                errors.append(
                    f"禁止在平台层（白名单外）或业务节点源码中直接调用 os.getenv"
                    f"（配置应从 etc/cfg/ 经 platform.config.load 读取）: "
                    f"{rel_repo}:{lineno}: {raw_line}"
                )
            if rel_repo not in SKYNET_GETENV_ALLOWED and SKYNET_GETENV_RE.search(code_line):
                errors.append(
                    f"禁止在平台层（白名单外）或业务节点源码中直接调用 skynet.getenv"
                    f"（配置应从 etc/cfg/ 经 platform.config.load 读取）: "
                    f"{rel_repo}:{lineno}: {raw_line}"
                )


def check_lua_redlines(errors: list[str]) -> tuple[int, int]:
    roots: list[tuple[Path, bool]] = [
        (PLATFORM_ROOT / "src", True),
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
            rel_repo = rel_repo_str(lua_file)
            check_lua_source_redlines(
                rel_repo,
                lua_file.read_text(encoding="utf-8"),
                errors,
                check_getenv=check_getenv,
            )
    return scanned, scanned_getenv


def collect_repo_markdown_docs(errors: list[str]) -> list[Path]:
    docs: list[Path] = []
    seen: set[Path] = set()
    for rel in REPO_REQUIRED_DOCS:
        doc = REPO_ROOT / rel
        if not doc.is_file():
            errors.append(f"缺少必要文档: {rel}")
            continue
        resolved = doc.resolve()
        if resolved not in seen:
            seen.add(resolved)
            docs.append(doc)

    docs_root = REPO_ROOT / "docs"
    if docs_root.is_dir():
        for doc in sorted(docs_root.rglob("*.md")):
            resolved = doc.resolve()
            if resolved not in seen:
                seen.add(resolved)
                docs.append(doc)
    return docs


def run_check() -> list[str]:
    errors: list[str] = []
    anchor_cache: dict[Path, set[str]] = {}
    checked_docs = 0

    for doc in (README_DOC, SKILL_DOC):
        if not doc.is_file():
            errors.append(f"缺少必要文档: {rel_repo_str(doc)}")
            return errors
        check_trailing_newline(doc, errors)
        check_no_line_refs(doc, errors)
        checked_docs += 1

    doc_targets = check_links(README_DOC, errors, anchor_cache)
    check_links(SKILL_DOC, errors, anchor_cache)

    if DOCS_DIR.is_dir():
        for topic in sorted(DOCS_DIR.glob("*.md")):
            check_trailing_newline(topic, errors)
            check_no_line_refs(topic, errors)
            doc_targets |= check_links(topic, errors, anchor_cache)
            checked_docs += 1

    for repo_doc in collect_repo_markdown_docs(errors):
        check_trailing_newline(repo_doc, errors)
        check_no_line_refs(repo_doc, errors)
        check_links(repo_doc, errors, anchor_cache)
        checked_docs += 1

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
            f"{len(testkit_files)} 个测试工具模块，校验 {checked_docs} 份仓内文档（换行、链接、锚点与禁源码行号），"
            f"扫描 {scanned_lua} 个平台及业务源码文件（其中 {scanned_getenv} 个源码文件同时检查精确白名单 getenv）"
            f"无 socket.bind 与 getenv 红线违规。"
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
            rel_repo = rel_repo_str(lua_file)
            raw_text = lua_file.read_text(encoding="utf-8")
            raw_lines = raw_text.splitlines()
            code_lines = strip_lua_comments(raw_text).splitlines()
            for lineno, code_line in enumerate(code_lines, start=1):
                raw_line = raw_lines[lineno - 1].strip() if lineno - 1 < len(raw_lines) else code_line.strip()
                match = LUA_FUNC_RE.match(code_line)
                if match:
                    name = match.group(1) or match.group(2)
                    if name and not name.startswith("_") and name not in IGNORED_FUNC_NAMES:
                        funcs_by_name[name].add(project)
                        func_locations[name].append(f"{rel_repo}:{lineno}")
                if re.search(r"\bio\.popen\s*\(", code_line):
                    smells.append(f"[阻塞 io.popen] {rel_repo}:{lineno}: {raw_line}")
                if re.search(r"local\s+function\s+(?:deep_)?copy_?table\b", code_line):
                    smells.append(f"[疑似重造 table.copy] {rel_repo}:{lineno}: {raw_line}")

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
    parser = argparse.ArgumentParser(description="校验 platform_sdk 文档覆盖、仓内文档与红线并辅助跨项目整合巡检")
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
