SHELL := /bin/sh
.DEFAULT_GOAL := help

REPOSITORY := $(abspath ..)
DEV_IMAGE := skynet-agent-server-dev:local
FORMAT_IMAGE := skynet-agent-server-formatter:local
DEV_RUN := docker run --rm --init
DEV_MAKE := make MALLOC_STATICLIB= SKYNET_DEFINES=-DNOUSE_JEMALLOC
SCOPE ?= changed
FORMAT_READONLY :=
FORMAT_RUN = $(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e "GIT_CONFIG_VALUE_0=$(REPOSITORY)" \
	--mount "type=bind,src=$(REPOSITORY),dst=$(REPOSITORY)$(FORMAT_READONLY)" --workdir "$(REPOSITORY)/server" "$(FORMAT_IMAGE)"
# 只有以内核沙盒执行业务命令的测试需要嵌套用户命名空间和重新挂载 /proc。
SANDBOX_TEST_OPTIONS := --security-opt seccomp=unconfined --security-opt systempaths=unconfined --security-opt apparmor=unconfined
MONGO_TESTS := test-agent-gateway test-hotfix-watch test-service-control
CONTAINER_TESTS := test test-native test-protobuf-shared test-probe-support test-hotfix-runtime test-service-runtime
NATIVE_TARGETS := linux macosx freebsd mingw cjson protobuf lfs process filesystem user-credentials native mingw-cjson mingw-protobuf mingw-lfs mingw-tls clean cleanall
FORMAT_TARGETS := format format-changed check-format

.NOTPARALLEL:
.PHONY: help build dev-image formatter-image check check-basic test-live test-integration test-tool-process $(CONTAINER_TESTS) $(MONGO_TESTS) $(NATIVE_TARGETS) $(FORMAT_TARGETS)

help:
	@printf '%s\n' \
		'  make build              构建服务端 Docker 镜像' \
		'  make check-basic        格式检查和容器内单元测试' \
		'  make check              基础检查和容器内集成测试' \
		'  make test-integration   容器内集成测试' \
		'  make test-live          核对日常 Agent 版本并验证登录和历史分页' \
		'  make format             格式化自有 Lua 和 proto 文件' \
		'  make -f toolchain.mk build   使用本机工具链构建服务端' \
		'  make clean / cleanall   清理本机原生编译产物'

build:
	@cd "$(REPOSITORY)" && sh server/deploy/check-submodules.sh && \
		env_file="$${SKYNET_ENV_FILE:-server/.env}" && \
		if [ -z "$${SKYNET_ENV_FILE:-}" ] && [ ! -f "$$env_file" ]; then env_file=/dev/null; fi && \
		SKYNET_ENV_FILE="$$env_file" ./server/deploy/build-agent.sh && \
		docker compose --env-file "$$env_file" build

dev-image:
	@cd "$(REPOSITORY)" && sh server/deploy/check-submodules.sh && \
		docker buildx build --load -f server/Dockerfile --target dev -t "$(DEV_IMAGE)" .

formatter-image:
	@cd "$(REPOSITORY)" && sh server/deploy/check-submodules.sh && \
		docker buildx build --load -f server/Dockerfile --target formatter -t "$(FORMAT_IMAGE)" .

$(CONTAINER_TESTS): dev-image
	@$(DEV_RUN) "$(DEV_IMAGE)" $(DEV_MAKE) $@

test-tool-process: dev-image
	@$(DEV_RUN) $(SANDBOX_TEST_OPTIONS) "$(DEV_IMAGE)" $(DEV_MAKE) $@

test-agent-gateway: MONGO_TEST_OPTIONS := $(SANDBOX_TEST_OPTIONS)
$(MONGO_TESTS): dev-image
	@sh tests/integration/with_test_mongo.sh \
		$(DEV_RUN) --network host $(MONGO_TEST_OPTIONS) \
		-e MONGO_HOST -e MONGO_PORT -e MONGO_ROOT_PASSWORD "$(DEV_IMAGE)" $(DEV_MAKE) $@

test-integration: test-tool-process test-protobuf-shared test-probe-support test-agent-gateway test-hotfix-watch test-hotfix-runtime test-service-runtime test-service-control

check-basic: format-changed check-format test
check: check-basic test-integration

test-live:
	@sh tests/integration/local_agent_smoke.sh

format: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --scope "$(SCOPE)"

format-changed: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --scope changed

check-format: FORMAT_READONLY := ,readonly
check-format: formatter-image
	@$(FORMAT_RUN) bash tools/check_format.sh

$(NATIVE_TARGETS):
	@$(MAKE) -f toolchain.mk $@
