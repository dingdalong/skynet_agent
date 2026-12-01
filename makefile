SHELL := /bin/sh
.DEFAULT_GOAL := help

PROJECT_ROOT := $(CURDIR)
SERVER_DIR := $(PROJECT_ROOT)/server
CLIENT_DIR := $(PROJECT_ROOT)/client
PNPM ?= pnpm
SCOPE ?= changed
XCODE_DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
HOST_OS := $(shell uname -s)
PLATFORM_ORIGIN := $(origin PLATFORM)
PLATFORM_CHECK := sh client/tooling/platforms/preflight.sh
PLATFORM_ARGS = "$(HOST_OS)" "$(PLATFORM)" "$(PLATFORM_ORIGIN)"
NATIVE_BUILD := DEVELOPER_DIR="$(XCODE_DEVELOPER_DIR)" node client/tooling/build.mjs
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
.PHONY: help install dev build format check check-full check-workspace-format client-dev-image client-check client-build client-archive client-test macos-test-app client-core-test client-platforms client-doctor client-preflight client-e2e

help:
	@printf '%s\n' \
		"Skynet Agent" \
		"" \
		"  make install        准备开发镜像和所选苹果平台依赖" \
		"  make dev            按 PLATFORM 构建并启动客户端（服务端单独启动）" \
		"  make build          构建服务端和客户端；Linux 只打包共享客户端资源" \
		"  make format         格式化本次改动的共享源码，更新协议和令牌生成文件" \
		"  make format SCOPE=all 格式化全部共享源码" \
		"  make check          格式化本次改动，再运行基础回归；不更新生成文件" \
		"  make check-full     基础回归、服务端集成及 Docker 跨应用验收（Mac 另做原生集成）" \
		"  make client-check   格式、类型、令牌、边界、逻辑和原生集成测试" \
		"  make client-test    所选平台的原生运行时和生命周期集成测试" \
		"  make macos-test-app 构建固定的 skynet agent test 客户端，供本机界面验收" \
		"  make client-build   构建客户端；PLATFORM=ios 生成通用模拟器 App" \
		"  make client-archive PLATFORM=ios 生成 iPhone/iPad 真机归档" \
		"  make client-platforms 查看真实平台支持状态" \
		"  make client-doctor  查看平台状态与锁定依赖版本" \
		"  make client-core-test 独立验证共享 C++ 核心" \
		"" \
		"服务管理：./server/start.sh，./server/control.sh status|stop|force-stop" \
		"应用管理：在应用中心启停已登记的容器"

install: client-preflight client-dev-image
	@$(MAKE) -C "$(SERVER_DIR)" dev-image formatter-image
	@platform=$$($(PLATFORM_CHECK) install $(PLATFORM_ARGS)) && \
		if [ -n "$$platform" ]; then \
			(cd "$(CLIENT_DIR)" && "$(PNPM)" install --frozen-lockfile) && \
			$(NATIVE_BUILD) install --platform "$$platform"; \
		else \
			printf '%s\n' 'Linux 跳过苹果原生依赖；共享开发镜像已就绪。'; \
		fi

dev:
	@platform=$$($(PLATFORM_CHECK) dev $(PLATFORM_ARGS)) && \
		$(CLIENT_ASSETS) && $(NATIVE_BUILD) dev --platform "$$platform"

macos-test-app:
	@$(PLATFORM_CHECK) test-app $(PLATFORM_ARGS) >/dev/null && \
		$(CLIENT_ASSETS) && \
		DEVELOPER_DIR="$(XCODE_DEVELOPER_DIR)" node client/tooling/macos.mjs test-app

build: client-preflight
	@$(MAKE) -C "$(SERVER_DIR)" build
	@$(MAKE) client-build

client-dev-image:
	@docker buildx build --load -f client/Dockerfile --target check -t "$(CLIENT_DEV_IMAGE)" .

format: client-preflight client-dev-image
	@$(MAKE) -C "$(SERVER_DIR)" format SCOPE="$(SCOPE)"
	@$(CLIENT_FORMAT_RUN) sh -ec 'node $(CLIENT_TOOLING)/format-shared.mjs "$$1"; node $(CLIENT_TOOLING)/generate-protocol.mjs; node $(CLIENT_TOOLING)/generate-tokens.mjs' sh "$(SCOPE)"
	@platform=$$($(PLATFORM_CHECK) build $(PLATFORM_ARGS)) && \
		if [ -n "$$platform" ]; then $(SWIFT_FORMAT); \
		else printf '%s\n' 'Linux 跳过 Swift 排版，请在 Mac 上处理。'; fi

check: check-workspace-format
	@$(MAKE) client-check

check-workspace-format: client-preflight client-dev-image
	@$(MAKE) -C "$(SERVER_DIR)" check-basic
	@$(CLIENT_FORMAT_RUN) node "$(CLIENT_TOOLING)/format-shared.mjs" changed
	@platform=$$($(PLATFORM_CHECK) build $(PLATFORM_ARGS)) && \
		if [ -n "$$platform" ]; then $(SWIFT_FORMAT); fi

check-full: check
	@$(MAKE) -C "$(SERVER_DIR)" test-integration
	@$(MAKE) client-e2e

client-e2e: client-dev-image
	@sh client/tooling/run-docker-e2e.sh "$(CLIENT_DEV_IMAGE)"

client-check: client-preflight client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" pnpm run check
	@platform=$$($(PLATFORM_CHECK) build $(PLATFORM_ARGS)) && \
		if [ -n "$$platform" ]; then \
			$(SWIFT_FORMAT) --check && $(CLIENT_ASSETS) && $(NATIVE_BUILD) test --platform "$$platform"; \
		else \
			printf '%s\n' 'Linux 跳过 Swift 检查和苹果原生测试。'; \
		fi

client-test:
	@platform=$$($(PLATFORM_CHECK) test $(PLATFORM_ARGS)) && \
		$(CLIENT_ASSETS) && $(NATIVE_BUILD) test --platform "$$platform"

client-build:
	@platform=$$($(PLATFORM_CHECK) build $(PLATFORM_ARGS)) && $(CLIENT_ASSETS) && \
		if [ -n "$$platform" ]; then \
			$(NATIVE_BUILD) build --platform "$$platform"; \
		else \
			printf '%s\n' 'Linux 宿主未接入，跳过原生客户端；共享资源已打包。'; \
		fi

client-archive:
	@platform=$$($(PLATFORM_CHECK) archive $(PLATFORM_ARGS)) && \
		$(CLIENT_ASSETS) && $(NATIVE_BUILD) archive --platform "$$platform"

client-preflight:
	@$(PLATFORM_CHECK) build $(PLATFORM_ARGS) >/dev/null

client-platforms: client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" node tooling/build.mjs list --host-os "$(HOST_OS)"

client-doctor: client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" node tooling/build.mjs doctor --host-os "$(HOST_OS)"

client-core-test: client-dev-image
	@$(CLIENT_RUN) "$(CLIENT_DEV_IMAGE)" node tooling/test-core.mjs
