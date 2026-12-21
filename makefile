SHELL := /bin/sh
.DEFAULT_GOAL := help

PROJECT_ROOT := $(CURDIR)
SERVER_DIR := $(PROJECT_ROOT)/server
CLIENT_DIR := $(PROJECT_ROOT)/client
PNPM ?= pnpm
SCOPE ?= changed
SCENARIO ?= server
XCODE_DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
HOST_OS := $(shell uname -s)
PLATFORM_ORIGIN := $(origin PLATFORM)
PLATFORM_CHECK := sh client/tooling/platforms/preflight.sh
PLATFORM_ARGS = "$(HOST_OS)" "$(PLATFORM)" "$(PLATFORM_ORIGIN)"
CLIENT_PLATFORM := XCODE_DEVELOPER_DIR="$(XCODE_DEVELOPER_DIR)" PNPM="$(PNPM)" sh client/tooling/platforms/run.sh
SWIFT_FORMAT := DEVELOPER_DIR="$(XCODE_DEVELOPER_DIR)" node client/tooling/format-native.mjs
CLIENT_ASSETS := sh client/tooling/export-assets.sh
CLIENT_DEV_IMAGE := skynet-agent-client-dev:local
CLIENT_RUN := docker run --rm --init --network none
CLIENT_TOOLING := /opt/skynet/client/tooling
CLIENT_FORMAT_RUN = $(CLIENT_RUN) --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e "GIT_CONFIG_VALUE_0=$(PROJECT_ROOT)" \
	-e "SKYNET_CLIENT_WORKSPACE=$(CLIENT_DIR)" \
	--mount "type=bind,src=$(PROJECT_ROOT),dst=$(PROJECT_ROOT)" "$(CLIENT_DEV_IMAGE)"

.NOTPARALLEL:
.PHONY: help install dev build format check check-full check-workspace-format client-dev-image client-check client-build client-archive client-test macos-test-app client-core-test client-platforms client-doctor client-preflight client-e2e test-live live-smoke test-clean

help:
	@printf '%s\n' \
		"Skynet Agent" \
		"" \
		"  make install        准备开发镜像和所选平台依赖（苹果原生或 Web 测试镜像）" \
		"  make dev            按 PLATFORM 构建并启动客户端（服务端单独启动）" \
		"  make build          构建服务端和客户端；Linux 默认 Web" \
		"  make format         格式化本次改动的共享源码，更新协议和令牌生成文件" \
		"  make format SCOPE=all 格式化全部共享源码" \
		"  make check          两端基础回归，Mac 默认含原生集成，Linux 默认含 Chromium 夹具" \
		"  make check-full     基础回归、服务端集成及 K8s 跨应用验收" \
		"  make client-check   客户端共享检查及所选平台的集成测试" \
		"  make client-test    所选平台的原生运行时和生命周期集成测试" \
		"  make macos-test-app 构建固定的 skynet agent test 客户端，供本机界面验收" \
		"  make client-build   构建客户端；PLATFORM=ios 生成通用模拟器 App" \
		"  make client-archive PLATFORM=ios 生成 iPhone/iPad 真机归档" \
		"  make client-platforms 查看真实平台支持状态" \
		"  make client-doctor  查看平台状态与锁定依赖版本" \
		"  make client-core-test 独立验证共享 C++ 核心" \
		"  make dev PLATFORM=web 启动回环 Chromium Web 客户端" \
		"  make client-test PLATFORM=web 运行隔离的 Chromium 集成测试" \
		"  make client-e2e     K8s 跨应用与强安全隔离验收" \
		"  make test-live      核对日常 Agent，按平台构建测试 App 或验证 Web" \
		"  make live-smoke     独立部署验收（SCENARIO=server 或 web）" \
		"  make test-clean     列出测试项目；指定 PROJECT=<项目> 回收" \
		"" \
		"服务管理：./server/start.sh，./server/control.sh status|stop|force-stop" \
		"应用管理：在应用中心启停已登记的容器" \
		"验收流程：docs/ACCEPTANCE.md"

install: client-preflight client-dev-image
	@$(MAKE) -C "$(SERVER_DIR)" dev-image formatter-image
	@platform=$$($(PLATFORM_CHECK) install $(PLATFORM_ARGS)) && \
		$(CLIENT_PLATFORM) install "$$platform"

dev:
	@platform=$$($(PLATFORM_CHECK) dev $(PLATFORM_ARGS)) && \
		$(CLIENT_PLATFORM) dev "$$platform"

macos-test-app:
	@$(PLATFORM_CHECK) test-app $(PLATFORM_ARGS) >/dev/null && \
		$(CLIENT_ASSETS) && \
		DEVELOPER_DIR="$(XCODE_DEVELOPER_DIR)" node client/tooling/macos.mjs test-app

build: client-preflight
	@$(MAKE) -C "$(SERVER_DIR)" build
	@$(MAKE) client-build

client-dev-image:
	@sh deploy/docker-build.sh --load -f client/Dockerfile --target check -t "$(CLIENT_DEV_IMAGE)" .

format: client-preflight client-dev-image
	@$(MAKE) -C "$(SERVER_DIR)" format SCOPE="$(SCOPE)"
	@$(CLIENT_FORMAT_RUN) sh -ec 'node $(CLIENT_TOOLING)/format-shared.mjs "$$1"; node $(CLIENT_TOOLING)/generate-protocol.mjs; node $(CLIENT_TOOLING)/generate-tokens.mjs' sh "$(SCOPE)"
	@if [ "$(HOST_OS)" = Darwin ]; then $(SWIFT_FORMAT); fi

check: check-workspace-format
	@$(MAKE) client-check
	@python3 deploy/check-versions.py

check-workspace-format: client-preflight client-dev-image
	@$(MAKE) -C "$(SERVER_DIR)" check-basic
	@$(CLIENT_FORMAT_RUN) node "$(CLIENT_TOOLING)/format-shared.mjs" changed
	@if [ "$(HOST_OS)" = Darwin ]; then $(SWIFT_FORMAT); fi

check-full: check
	@$(MAKE) -C "$(SERVER_DIR)" test-integration
	@$(MAKE) client-e2e

client-e2e: client-dev-image
	@sh client/tooling/run-k8s-e2e.sh "$(CLIENT_DEV_IMAGE)"

client-check: client-preflight client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" pnpm run check
	@if [ "$(HOST_OS)" = Darwin ]; then $(SWIFT_FORMAT) --check; fi
	@platform=$$($(PLATFORM_CHECK) build $(PLATFORM_ARGS)) && \
		$(CLIENT_PLATFORM) check "$$platform"

client-test:
	@platform=$$($(PLATFORM_CHECK) test $(PLATFORM_ARGS)) && \
		$(CLIENT_PLATFORM) test "$$platform"

client-build:
	@platform=$$($(PLATFORM_CHECK) build $(PLATFORM_ARGS)) && \
		$(CLIENT_PLATFORM) build "$$platform"

client-archive:
	@platform=$$($(PLATFORM_CHECK) archive $(PLATFORM_ARGS)) && \
		$(CLIENT_PLATFORM) archive "$$platform"

test-live:
	@platform=$$($(PLATFORM_CHECK) live $(PLATFORM_ARGS)) && \
		$(MAKE) -C "$(SERVER_DIR)" test-live && \
		case "$$platform" in \
			macos) $(MAKE) macos-test-app ;; \
			web) sh client/tooling/web.sh test-live ;; \
		esac

live-smoke:
	@sh server/tests/integration/live_smoke.sh "$(SCENARIO)"

test-clean:
ifeq ($(origin PROJECT),command line)
	@sh server/tests/integration/clean_test_projects.sh "$$PROJECT"
else
	@sh server/tests/integration/clean_test_projects.sh
endif

client-preflight:
	@$(PLATFORM_CHECK) build $(PLATFORM_ARGS) >/dev/null

client-platforms: client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" node tooling/build.mjs list --host-os "$(HOST_OS)"

client-doctor: client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" node tooling/build.mjs doctor --host-os "$(HOST_OS)"

client-core-test: client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" node tooling/test-core.mjs
