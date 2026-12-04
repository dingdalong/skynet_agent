#!/bin/sh
set -eu

tests_root=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
cd "$tests_root"
export AGENT_TEST_PROBE=${1:?请指定 Lua 测试探针}
export AGENT_TEST_MODE=${2:-test}
exec ../server_template/3rd/skynet/skynet integration/probe.config
