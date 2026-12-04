#!/bin/sh
set -eu

tests_root=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)

exec "$tests_root/integration/run_with_fake_gateway.sh" \
    agent_gateway_probe
