SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS \
	ENV_IMAGE_MODE ENV_IMAGE_REGISTRY ENV_IMAGE_TAG ENV_IMAGE_PULL_ALWAYS \
	OFFLINE BUILD_NETWORK BUILD_PLATFORM EXPORT_PLATFORM

REPOSITORY := $(abspath ..)
GIT_COMMON_DIR := $(shell dir="$$(git -C "$(REPOSITORY)" rev-parse --git-common-dir 2>/dev/null || true)"; if [ -n "$$dir" ]; then cd "$(REPOSITORY)" && cd "$$dir" 2>/dev/null && pwd -P; fi)
EXTRA_GIT_MOUNT := $(if $(GIT_COMMON_DIR),$(if $(filter $(REPOSITORY) $(REPOSITORY)/%,$(GIT_COMMON_DIR)),,--mount "type=bind,src=$(GIT_COMMON_DIR),dst=$(GIT_COMMON_DIR),readonly"))
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" \
	ENV_IMAGE_MODE="$(ENV_IMAGE_MODE)" ENV_IMAGE_REGISTRY="$(ENV_IMAGE_REGISTRY)" ENV_IMAGE_TAG="$(ENV_IMAGE_TAG)" ENV_IMAGE_PULL_ALWAYS="$(ENV_IMAGE_PULL_ALWAYS)" \
	OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)" EXPORT_PLATFORM="$(EXPORT_PLATFORM)"
BASE_ENV_IMAGES := $(ENV_IMAGE_ENV) sh skynet_base/deploy/env-images.sh
SERVER_ENV_IMAGES := $(ENV_IMAGE_ENV) sh env/env-images.sh
BASE_TAG := $(shell $(BASE_ENV_IMAGES) tag)
ENV_HASH := $(shell $(SERVER_ENV_IMAGES) hash)
FORMAT_IMAGE := $(shell $(BASE_ENV_IMAGES) image formatter)
K8S_TOOLS_IMAGE := $(shell $(SERVER_ENV_IMAGES) image k8s-tools)
DEV_IMAGE := skynet-agent-server-dev:local
ENV_ARCHIVE ?= $(REPOSITORY)/build/skynet-agent-env-$(BASE_TAG)-$(ENV_HASH).tar.gz
MONGO_TEST_IMAGE ?= mongo:8.0
GITEA_IMAGE ?= gitea/gitea:28.5.0-rootless
DEV_RUN := docker run --rm --init
SCOPE ?= changed
FORMAT_READONLY :=
FORMAT_RUN = $(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e 'GIT_CONFIG_VALUE_0=*' \
	--mount "type=bind,src=$(REPOSITORY),dst=$(REPOSITORY)$(FORMAT_READONLY)" \
	$(EXTRA_GIT_MOUNT) \
	--workdir "$(REPOSITORY)/server/skynet_base" "$(FORMAT_IMAGE)"
FORMAT_TARGETS := format format-changed check-format

.NOTPARALLEL:
.PHONY: help base-images env-images platform-images build dev-image formatter-image \
	export-env import-env dev-shell \
	test test-native test-protobuf-shared test-probe-support test-three-layer-hotfix test-hotfix-runtime test-service-runtime \
	test-shutdown-runtime test-hotfix-watch test-cluster-auth test-http-metrics test-console-runtime test-dns \
	test-tool-process test-agent-gateway test-service-control test-http-stream \
	test-integration check-basic check test-live $(FORMAT_TARGETS)

help:
	@printf '%s\n' \
		'  make env-images         准备底座与服务端第 2 层领域预制环境镜像' \
		'  make build              构建底座、领域环境、平台层及全部服务端运行镜像（业务层零联网）' \
		'  make check-basic        格式检查、底座与平台 SDK 自检及各项目容器内单元测试' \
		'  make check              基础检查和容器内集成测试' \
		'  make test-integration   容器内底座、平台层、项目与跨节点集成测试' \
		'  make export-env         导出底座 + 领域环境 + mongo:8.0 + gitea:28.5.0-rootless 离线包（供无网内网开发）' \
		'  make import-env         在无网内网导入离线环境包' \
		'  make dev-shell          以离线 dev 容器打开交互式开发终端' \
		'  make test-live          核对日常 Agent 版本并验证登录和历史分页' \
		'  make format             格式化自有 Lua 和 proto 文件'

base-images:
	@$(MAKE) -C skynet_base images

env-images:
	@$(MAKE) -C env images

platform-images:
	@$(MAKE) -C platform_sdk images

build: env-images
	@$(MAKE) -C platform_sdk ENV_IMAGE_DEP= images
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load --provenance=false -f client/Dockerfile --target app-toolchain -t skynet-client-app-toolchain:local .
	@project="$$(sh deploy/project-name.sh)" && $(MAKE) -C agent APP_PROJECT="$$project" CLIENT_APP_TOOLCHAIN_DEP= build
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load -f server/gateway/Dockerfile --target gateway -t skynet-platform-gateway:local .
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load --build-arg PLATFORM_ENV_K8S_TOOLS_IMAGE="$(K8S_TOOLS_IMAGE)" -f server/app_center/Dockerfile --target app-center -t skynet-platform-app-center:local .
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load --build-arg PLATFORM_ENV_K8S_TOOLS_IMAGE="$(K8S_TOOLS_IMAGE)" --build-arg CLIENT_APP_TOOLCHAIN_IMAGE=skynet-client-app-toolchain:local -f server/app_builder/Dockerfile --target app-builder -t skynet-platform-app-builder:local .
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load --build-arg PLATFORM_ENV_K8S_TOOLS_IMAGE="$(K8S_TOOLS_IMAGE)" -f server/sandbox_manager/Dockerfile --target sandbox-manager -t skynet-platform-sandbox-manager:local .

dev-image:
	@$(MAKE) -C skynet_base dev-image
	@$(MAKE) -C env platform-build platform-runtime platform-dev
	@$(MAKE) -C platform_sdk ENV_IMAGE_DEP= ENV_DEV_DEP= images dev-image
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load --provenance=false -f client/Dockerfile --target app-toolchain -t skynet-client-app-toolchain:local .
	@sh tests/run_parallel.sh \
		"gateway:dev-image=$(MAKE) -C gateway DEV_IMAGE_DEPS= dev-image" \
		"app_center:dev-image=$(MAKE) -C app_center DEV_IMAGE_DEPS= dev-image" \
		"app_builder:dev-image=$(MAKE) -C app_builder DEV_IMAGE_DEPS= dev-image" \
		"sandbox_manager:dev-image=$(MAKE) -C sandbox_manager DEV_IMAGE_DEPS= dev-image" \
		"agent:dev-image=$(MAKE) -C agent DEV_IMAGE_DEPS= dev-image"
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load -f server/tests/Dockerfile -t "$(DEV_IMAGE)" .

formatter-image:
	@$(MAKE) -C skynet_base formatter-image

export-env:
	@if [ -n "$(EXPORT_PLATFORM)" ]; then \
		BUILD_PLATFORM="$(EXPORT_PLATFORM)" $(MAKE) -C env images; \
	else \
		$(MAKE) -C env images; \
	fi
	@extra="$$($(SERVER_ENV_IMAGES) all-images)"; \
	ENV_INCLUDE_MONITORING=0 $(BASE_ENV_IMAGES) export "$(ENV_ARCHIVE)" $$extra "$(MONGO_TEST_IMAGE)" "$(GITEA_IMAGE)"

import-env:
	@$(BASE_ENV_IMAGES) import "$(ENV_ARCHIVE)"

dev-shell:
	@$(MAKE) -C platform_sdk dev-image
	@tty_flags="-i"; if [ -t 0 ] && [ -t 1 ]; then tty_flags="-it"; fi; \
	$(DEV_RUN) $$tty_flags --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
		--mount "type=bind,src=$(REPOSITORY),dst=$(REPOSITORY)" \
		$(EXTRA_GIT_MOUNT) \
		--workdir "$(REPOSITORY)/server" skynet-platform-sdk-dev:local /bin/bash

test-native:
	@$(MAKE) -C platform_sdk test-native

test: dev-image
	@sh tests/run_parallel.sh \
		"skynet_base=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test" \
		"platform_sdk=$(MAKE) -C platform_sdk DEV_IMAGE_DEP= test" \
		"gateway=$(MAKE) -C gateway TEST_DEV_IMAGE_DEP= test" \
		"app_center=$(MAKE) -C app_center TEST_DEV_IMAGE_DEP= test" \
		"app_builder=$(MAKE) -C app_builder TEST_DEV_IMAGE_DEP= test" \
		"sandbox_manager=$(MAKE) -C sandbox_manager TEST_DEV_IMAGE_DEP= test" \
		"agent=$(MAKE) -C agent TEST_DEV_IMAGE_DEP= test"

test-protobuf-shared:
	@$(MAKE) -C skynet_base test-protobuf-shared

test-probe-support:
	@$(MAKE) -C platform_sdk test-probe-support

test-three-layer-hotfix:
	@$(MAKE) -C platform_sdk test-three-layer-hotfix

test-hotfix-runtime:
	@$(MAKE) -C skynet_base test-hotfix-runtime

test-service-runtime:
	@$(MAKE) -C skynet_base test-service-runtime

test-shutdown-runtime:
	@$(MAKE) -C skynet_base test-shutdown-runtime

test-hotfix-watch:
	@$(MAKE) -C skynet_base test-hotfix-watch

test-cluster-auth:
	@$(MAKE) -C skynet_base test-cluster-auth

test-http-metrics:
	@$(MAKE) -C skynet_base test-http-metrics

test-console-runtime:
	@$(MAKE) -C skynet_base test-console-runtime

test-dns:
	@$(MAKE) -C skynet_base test-dns

test-tool-process:
	@$(MAKE) -C agent test-tool-process

DEV_IMAGE_DEP ?= dev-image

test-agent-gateway: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh \
		"$(DEV_IMAGE)" sh integration/agent_gateway_smoke.sh

test-service-control: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh \
		"$(DEV_IMAGE)" sh integration/run_with_fake_gateway.sh service_control_probe

test-http-stream: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh \
		"$(DEV_IMAGE)" sh integration/run_with_fake_gateway.sh http_stream_probe

test-integration: dev-image
	@sh tests/run_parallel.sh \
		"agent:tool-process=$(MAKE) -C agent TEST_DEV_IMAGE_DEP= test-tool-process" \
		"skynet_base:protobuf-shared=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-protobuf-shared" \
		"skynet_base:hotfix-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-hotfix-runtime" \
		"skynet_base:service-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-service-runtime" \
		"skynet_base:shutdown-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-shutdown-runtime" \
		"skynet_base:hotfix-watch=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-hotfix-watch" \
		"skynet_base:cluster-auth=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-cluster-auth" \
		"skynet_base:http-metrics=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-http-metrics" \
		"skynet_base:console-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-console-runtime" \
		"skynet_base:dns=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-dns" \
		"platform_sdk:probe-support=$(MAKE) -C platform_sdk DEV_IMAGE_DEP= test-probe-support" \
		"platform_sdk:three-layer-hotfix=$(MAKE) -C platform_sdk DEV_IMAGE_DEP= test-three-layer-hotfix" \
		"agent-gateway=$(MAKE) DEV_IMAGE_DEP= test-agent-gateway" \
		"service-control=$(MAKE) DEV_IMAGE_DEP= test-service-control" \
		"http-stream=$(MAKE) DEV_IMAGE_DEP= test-http-stream"

check-basic: format-changed check-format
	@python3 "$(REPOSITORY)/server/skynet_base/.agents/skills/skynet-base/scripts/check_base_sdk.py"
	@python3 -B "$(REPOSITORY)/.agents/skills/skynet-platform-sdk/scripts/test_check_platform_sdk.py"
	@python3 "$(REPOSITORY)/.agents/skills/skynet-platform-sdk/scripts/check_platform_sdk.py"
	@$(MAKE) test
check: check-basic test-integration

test-live:
	@sh tests/integration/local_agent_smoke.sh

format: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)" --scope "$(SCOPE)"
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)/server/skynet_base" --scope "$(SCOPE)"

format-changed: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)" --scope changed
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)/server/skynet_base" --scope changed

check-format: FORMAT_READONLY := ,readonly
check-format: formatter-image
	@$(FORMAT_RUN) bash tools/check_format.sh --root "$(REPOSITORY)/server" --git-root "$(REPOSITORY)" \
		--exclude-dir "$(REPOSITORY)/server/skynet_base" --extra-dir "$(REPOSITORY)/common/proto"
	@$(FORMAT_RUN) bash tools/check_format.sh --root "$(REPOSITORY)/server/skynet_base"
