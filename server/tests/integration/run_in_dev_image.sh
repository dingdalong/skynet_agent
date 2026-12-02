#!/bin/sh
set -eu

# 配置探针通过标准输入接收模型服务配置。
exec docker run -i --rm --init --network host \
    -e AGENT_WS_URL -e AGENT_TEST_IMAGE -e AGENT_RUNNING_IMAGE \
    -e AGENT_TEST_REQUEST_ID -e AGENT_TEST_BOOTSTRAP_KEY -e AGENT_LIVE_PROMPT \
    -e SKYNET_TEST_ADMIN_USERNAME -e SKYNET_TEST_ADMIN_PASSWORD \
    -e SKYNET_TEST_USERNAME -e SKYNET_TEST_PASSWORD \
    skynet-agent-server-dev:local "$@"
