#!/bin/sh
set -eu

# 只转发验收探针所需的变量，服务端模型密钥仍由 Compose 管理。
exec docker run --rm --init --network host \
    -e AGENT_WS_URL -e AGENT_TEST_IMAGE -e AGENT_RUNNING_IMAGE \
    -e AGENT_TEST_REQUEST_ID -e AGENT_TEST_BOOTSTRAP_KEY -e AGENT_LIVE_PROMPT \
    -e SKYNET_TEST_ADMIN_USERNAME -e SKYNET_TEST_ADMIN_PASSWORD \
    -e SKYNET_TEST_USERNAME -e SKYNET_TEST_PASSWORD \
    skynet-agent-server-dev:local "$@"
