#!/bin/sh
set -eu

# 从注入容器的环境读取原值。jq 只导出白名单字段，@sh 保留引号和换行。
exec docker compose -p skynet-test-accounts --env-file "${1:?需要环境文件}" -f - run --rm -T accounts <<'MODEL'
services:
  accounts:
    image: skynet-agent-server-dev:local
    network_mode: none
    environment:
      - SKYNET_TEST_ADMIN_USERNAME
      - SKYNET_TEST_ADMIN_PASSWORD
      - SKYNET_TEST_USERNAME
      - SKYNET_TEST_PASSWORD
    command:
      - jq
      - -rn
      - >-
        env | to_entries[]
        | select(.key | test("^SKYNET_TEST_(ADMIN_)?(USERNAME|PASSWORD)$$"))
        | select(.value != "")
        | "export \(.key)=\(.value | @sh)"
MODEL
