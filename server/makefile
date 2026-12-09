SHELL := /bin/sh
.DEFAULT_GOAL := help

REPOSITORY := $(abspath ..)
GIT_COMMON_DIR := $(shell dir="$$(git -C "$(REPOSITORY)" rev-parse --git-common-dir 2>/dev/null || true)"; if [ -n "$$dir" ]; then cd "$(REPOSITORY)" && cd "$$dir" 2>/dev/null && pwd -P; fi)
EXTRA_GIT_MOUNT := $(if $(GIT_COMMON_DIR),$(if $(filter $(REPOSITORY) $(REPOSITORY)/%,$(GIT_COMMON_DIR)),,--mount "type=bind,src=$(GIT_COMMON_DIR),dst=$(GIT_COMMON_DIR),readonly"))
DEV_IMAGE := skynet-agent-server-dev:local
FORMAT_IMAGE := skynet-base-formatter:local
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
.PHONY: help base-images platform-images build dev-image formatter-image \
	test test-native test-protobuf-shared test-probe-support test-three-layer-hotfix test-hotfix-runtime test-service-runtime \
	test-shutdown-runtime test-hotfix-watch test-cluster-auth test-tool-process test-agent-gateway test-service-control \
	test-integration check-basic check test-live $(FORMAT_TARGETS)

help:
	@printf '%s\n' \
		'  make build              构建底座、平台层及全部服务端运行镜像' \
		'  make check-basic        格式检查、底座与平台 SDK 自检及各项目容器内单元测试' \
		'  make check              基础检查和容器内集成测试' \
		'  make test-integration   容器内底座、平台层、项目与跨节点集成测试' \
		'  make test-live          核对日常 Agent 版本并验证登录和历史分页' \
		'  make format             格式化自有 Lua 和 proto 文件'

base-images:
	@$(MAKE) -C skynet_base images

platform-images: base-images
	@$(MAKE) -C platform_sdk BASE_IMAGE_DEP= images

build: platform-images
	@project="$$(sh deploy/project-name.sh)" && $(MAKE) -C agent APP_PROJECT="$$project" build
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f server/gateway/Dockerfile --target gateway -t skynet-platform-gateway:local .
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f server/app_center/Dockerfile --target app-center -t skynet-platform-app-center:local .
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f server/sandbox_manager/Dockerfile --target sandbox-manager -t skynet-platform-sandbox-manager:local .

dev-image:
	@$(MAKE) -C skynet_base build-image
	@$(MAKE) -C skynet_base dev-image
	@$(MAKE) -C platform_sdk BASE_IMAGE_DEP= build-image
	@$(MAKE) -C platform_sdk BASE_DEV_DEP= dev-image
	@sh tests/run_parallel.sh \
		"gateway:dev-image=$(MAKE) -C gateway DEV_IMAGE_DEPS= dev-image" \
		"app_center:dev-image=$(MAKE) -C app_center DEV_IMAGE_DEPS= dev-image" \
		"sandbox_manager:dev-image=$(MAKE) -C sandbox_manager DEV_IMAGE_DEPS= dev-image" \
		"agent:dev-image=$(MAKE) -C agent DEV_IMAGE_DEPS= dev-image"
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f server/tests/Dockerfile -t "$(DEV_IMAGE)" .

formatter-image:
	@$(MAKE) -C skynet_base formatter-image

test-native:
	@$(MAKE) -C platform_sdk test-native

test: dev-image
	@sh tests/run_parallel.sh \
		"skynet_base=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test" \
		"platform_sdk=$(MAKE) -C platform_sdk DEV_IMAGE_DEP= test" \
		"gateway=$(MAKE) -C gateway TEST_DEV_IMAGE_DEP= test" \
		"app_center=$(MAKE) -C app_center TEST_DEV_IMAGE_DEP= test" \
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

test-tool-process:
	@$(MAKE) -C agent test-tool-process

DEV_IMAGE_DEP ?= dev-image

test-agent-gateway: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh \
		"$(DEV_IMAGE)" sh integration/agent_gateway_smoke.sh

test-service-control: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh \
		"$(DEV_IMAGE)" sh integration/run_with_fake_gateway.sh service_control_probe

test-integration: dev-image
	@sh tests/run_parallel.sh \
		"agent:tool-process=$(MAKE) -C agent TEST_DEV_IMAGE_DEP= test-tool-process" \
		"skynet_base:protobuf-shared=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-protobuf-shared" \
		"skynet_base:hotfix-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-hotfix-runtime" \
		"skynet_base:service-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-service-runtime" \
		"skynet_base:shutdown-runtime=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-shutdown-runtime" \
		"skynet_base:hotfix-watch=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-hotfix-watch" \
		"skynet_base:cluster-auth=$(MAKE) -C skynet_base DEV_IMAGE_DEP= test-cluster-auth" \
		"platform_sdk:probe-support=$(MAKE) -C platform_sdk DEV_IMAGE_DEP= test-probe-support" \
		"platform_sdk:three-layer-hotfix=$(MAKE) -C platform_sdk DEV_IMAGE_DEP= test-three-layer-hotfix" \
		"agent-gateway=$(MAKE) DEV_IMAGE_DEP= test-agent-gateway" \
		"service-control=$(MAKE) DEV_IMAGE_DEP= test-service-control"

check-basic: format-changed check-format
	@python3 "$(REPOSITORY)/server/skynet_base/.agents/skills/skynet-base/scripts/check_base_sdk.py"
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
