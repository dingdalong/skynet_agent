#!/bin/sh
# 全仓真实 Gateway / K8s 测试的唯一账号真源。
# 日常回环部署按本文件预先创建固定账号；独立隔离测试复用相同用户名，并按需生成当次随机密码。
export SKYNET_TEST_ADMIN_USERNAME=skynet-test-admin
export SKYNET_TEST_ADMIN_PASSWORD=local-test-admin-password
export SKYNET_TEST_USERNAME=skynet-test-user
export SKYNET_TEST_PASSWORD=local-test-user-password
