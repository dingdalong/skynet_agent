#!/usr/bin/env python3
"""Unit tests for check_platform_sdk.py."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import check_platform_sdk
from check_platform_sdk import (
    check_links,
    check_lua_redlines,
    check_lua_source_redlines,
    check_no_line_refs,
    check_trailing_newline,
    strip_lua_comments,
)


class LuaCommentStrippingAndRedlinesTests(unittest.TestCase):
    def test_string_containing_double_dash_does_not_mask_redlines(self):
        cases = (
            'local sep = "a--b"; local v = os.getenv("SECRET")\n',
            "local sep = 'a--b'; local v = skynet.getenv('SECRET')\n",
            'local escaped = "foo\\"--bar"; local ok = socket.bind(fd)\n',
            'local raw = [[prefix--suffix]]; local v = os.getenv("X")\n',
            'local raw2 = [=[prefix--suffix]=]; local v = socket.bind(fd)\n',
        )
        for code in cases:
            with self.subTest(code=code):
                errors: list[str] = []
                check_lua_source_redlines("server/gateway/src/service/demo/init.lua", code, errors)
                self.assertEqual(len(errors), 1)

    def test_block_comments_do_not_trigger_false_positives_and_preserve_line_numbers(self):
        code = (
            "-- 单行注释里的 os.getenv('A') 和 socket.bind(1)\n"
            "--[[\n"
            "local a = os.getenv('B')\n"
            "local b = skynet.getenv('C')\n"
            "socket.bind(fd)\n"
            "]]\n"
            "--[=[\n"
            "nested [[ ]] os.getenv('D')\n"
            "]=]\n"
            'local real_bad = os.getenv("REAL")\n'
        )
        stripped = strip_lua_comments(code)
        self.assertEqual(len(stripped.splitlines()), len(code.splitlines()))

        errors: list[str] = []
        check_lua_source_redlines("server/gateway/src/service/demo/init.lua", code, errors)
        self.assertEqual(len(errors), 1)
        self.assertIn(":10:", errors[0])
        self.assertIn('os.getenv("REAL")', errors[0])

    def test_block_comment_only_has_zero_errors(self):
        code = "--[[\nos.getenv('X')\nskynet.getenv('Y')\nsocket.bind(fd)\n]]\nlocal x = 1\n"
        errors: list[str] = []
        check_lua_source_redlines("server/agent/src/service/agent/init.lua", code, errors)
        self.assertEqual(errors, [])


class GetenvAllowlistTests(unittest.TestCase):
    def test_allowlisted_platform_files_only_permit_their_exact_getenv(self):
        ok_config: list[str] = []
        check_lua_source_redlines(
            "server/platform_sdk/src/lualib/platform/config.lua",
            'local root = skynet.getenv("common_root")\n',
            ok_config,
        )
        self.assertEqual(ok_config, [])

        bad_config: list[str] = []
        check_lua_source_redlines(
            "server/platform_sdk/src/lualib/platform/config.lua",
            'local path = os.getenv("PATH")\n',
            bad_config,
        )
        self.assertEqual(len(bad_config), 1)
        self.assertIn("os.getenv", bad_config[0])

        ok_runner: list[str] = []
        check_lua_source_redlines(
            "server/platform_sdk/src/lualib/helper/process_runner.lua",
            'local path = os.getenv("PATH")\n',
            ok_runner,
        )
        self.assertEqual(ok_runner, [])

        bad_runner: list[str] = []
        check_lua_source_redlines(
            "server/platform_sdk/src/lualib/helper/process_runner.lua",
            'local root = skynet.getenv("common_root")\n',
            bad_runner,
        )
        self.assertEqual(len(bad_runner), 1)
        self.assertIn("skynet.getenv", bad_runner[0])

    def test_non_allowlisted_platform_src_rejects_getenv_while_testkit_allows_it(self):
        with TemporaryDirectory() as tmp_dir:
            repo = Path(tmp_dir)
            platform_root = repo / "server" / "platform_sdk"

            (platform_root / "src" / "lualib" / "platform").mkdir(parents=True)
            (platform_root / "src" / "lualib" / "helper").mkdir(parents=True)
            (platform_root / "tests" / "testkit").mkdir(parents=True)

            (platform_root / "src" / "lualib" / "platform" / "config.lua").write_text(
                'local x = skynet.getenv("common_root")\n',
                encoding="utf-8",
            )
            (platform_root / "src" / "lualib" / "helper" / "process_runner.lua").write_text(
                'local x = os.getenv("PATH")\n',
                encoding="utf-8",
            )
            (platform_root / "src" / "lualib" / "platform" / "other.lua").write_text(
                'local a = os.getenv("BAD1")\nlocal b = skynet.getenv("BAD2")\n',
                encoding="utf-8",
            )
            (platform_root / "tests" / "testkit" / "support.lua").write_text(
                'local r = skynet.getenv("base_root")\nsocket.bind(fd)\n',
                encoding="utf-8",
            )

            errors: list[str] = []
            with (
                mock.patch.object(check_platform_sdk, "REPO_ROOT", repo),
                mock.patch.object(check_platform_sdk, "PLATFORM_ROOT", platform_root),
            ):
                scanned, scanned_getenv = check_lua_redlines(errors)

            self.assertEqual(scanned, 4)
            self.assertEqual(scanned_getenv, 3)
            self.assertEqual(len(errors), 3)
            joined = "\n".join(errors)
            self.assertIn("other.lua:1:", joined)
            self.assertIn("other.lua:2:", joined)
            self.assertIn("support.lua:2:", joined)


class LineReferenceTests(unittest.TestCase):
    def check_text(self, text: str) -> list[str]:
        with TemporaryDirectory() as directory:
            doc = Path(directory) / "guide.md"
            doc.write_text(text, encoding="utf-8")
            errors: list[str] = []
            check_no_line_refs(doc, errors)
            return errors

    def test_reject_source_line_numbers(self):
        for text in (
            "见 foo.lua:123处",
            "见 foo.lua#L123的说明",
            "`foo.lua:123`",
            "[协议](../proto/schema.proto#L12-L18)",
            "[源码](https://example.org/src/main.c#L42)",
            "main.h#L22C4",
            "run.sh:20，见下文",
            "check.py:10:2",
            "server/makefile#L12",
            "Dockerfile:20",
            "client/app.ts:15",
            "WireLimits.swift#L8",
            "wire.json:3",
        ):
            with self.subTest(text=text):
                self.assertEqual(len(self.check_text(text)), 1)

    def test_allow_semantic_anchors_placeholders_and_code_blocks(self):
        for text in (
            "[L-051](docs/lessons/workspace.md#l-051)",
            '[分级](#L1)\n<a id="L1"></a>',
            "[分级](guide.md#L1)",
            "[登录](auth.lua)",
            "[符号](auth.lua#sign)",
            "占位符 `文件.lua:<行号>`、`文件.lua#L<行号>`",
            "localhost:19100",
            "```text\nfoo.lua:123\nDockerfile:20\n```",
        ):
            with self.subTest(text=text):
                self.assertEqual(self.check_text(text), [])


class DocValidationTests(unittest.TestCase):
    def test_links_and_anchors(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "target.md"
            target.write_text(
                '# 标题 `Code`\n\n<a id="custom-anchor"></a>\n\n## 协作、方案评审（通用）\n',
                encoding="utf-8",
            )
            doc = root / "index.md"
            doc.write_text(
                "[ok1](target.md#标题-code)\n"
                "[ok2](target.md#custom-anchor)\n"
                "[ok3](target.md#协作方案评审通用)\n"
                "[ext](https://example.com/a#b)\n"
                "[missing-file](nope.md)\n"
                "[missing-anchor](target.md#not-exists)\n",
                encoding="utf-8",
            )
            errors: list[str] = []
            check_links(doc, errors)
            self.assertEqual(len(errors), 2)
            self.assertIn("悬空链接 (nope.md)", errors[0])
            self.assertIn("找不到锚点 #not-exists", errors[1])

    def test_trailing_newline_and_lf(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            good = root / "good.md"
            good.write_bytes(b"ok\n")
            no_nl = root / "no_nl.md"
            no_nl.write_bytes(b"ok")
            extra_nl = root / "extra_nl.md"
            extra_nl.write_bytes(b"ok\n\n")
            crlf = root / "crlf.md"
            crlf.write_bytes(b"ok\r\n")

            good_errs: list[str] = []
            check_trailing_newline(good, good_errs)
            self.assertEqual(good_errs, [])

            for path, expected in (
                (no_nl, "有且仅有一个换行符"),
                (extra_nl, "有且仅有一个换行符"),
                (crlf, "换行符必须为 LF"),
            ):
                with self.subTest(path=path.name):
                    errs: list[str] = []
                    check_trailing_newline(path, errs)
                    self.assertEqual(len(errs), 1)
                    self.assertIn(expected, errs[0])


if __name__ == "__main__":
    unittest.main()
