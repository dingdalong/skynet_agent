#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
compose() { docker compose --env-file "${SKYNET_ENV_FILE:-server/.env}" "$@"; }
compose up -d --wait mongodb
./server/deploy/build-agent.sh
compose up --build -d --wait gateway
