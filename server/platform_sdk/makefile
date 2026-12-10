SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS \
	ENV_IMAGE_MODE ENV_IMAGE_REGISTRY ENV_IMAGE_TAG ENV_IMAGE_PULL_ALWAYS \
	OFFLINE BUILD_NETWORK BUILD_PLATFORM

REPOSITORY := $(abspath ../..)
ENV_DIR := $(abspath ../env)
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" \
	ENV_IMAGE_MODE="$(ENV_IMAGE_MODE)" ENV_IMAGE_REGISTRY="$(ENV_IMAGE_REGISTRY)" ENV_IMAGE_TAG="$(ENV_IMAGE_TAG)" ENV_IMAGE_PULL_ALWAYS="$(ENV_IMAGE_PULL_ALWAYS)" \
	OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)"
ENV_IMAGES := $(ENV_IMAGE_ENV) sh "$(ENV_DIR)/env-images.sh"
PLATFORM_ENV_BUILD_IMAGE := $(shell $(ENV_IMAGES) image platform-build)
PLATFORM_ENV_RUNTIME_IMAGE := $(shell $(ENV_IMAGES) image platform-runtime)
PLATFORM_ENV_DEV_IMAGE := $(shell $(ENV_IMAGES) image platform-dev)
BUILD_IMAGE := skynet-platform-sdk-build:local
RUNTIME_IMAGE := skynet-platform-sdk-runtime:local
APP_IMAGE := skynet-platform-sdk-app:local
DEV_IMAGE := skynet-platform-sdk-dev:local
ECHO_IMAGE ?= skynet-echo:local
DEV_RUN := docker run --rm --init
DOCKER_BUILD := BUILD_NETWORK=none sh deploy/docker-build.sh --load -f server/platform_sdk/Dockerfile
ENV_BUILD_ARGS := --build-arg PLATFORM_ENV_BUILD_IMAGE="$(PLATFORM_ENV_BUILD_IMAGE)" --build-arg PLATFORM_ENV_RUNTIME_IMAGE="$(PLATFORM_ENV_RUNTIME_IMAGE)"
ENV_DEV_ARGS := --build-arg PLATFORM_ENV_BUILD_IMAGE="$(PLATFORM_ENV_BUILD_IMAGE)" --build-arg PLATFORM_ENV_DEV_IMAGE="$(PLATFORM_ENV_DEV_IMAGE)"
ENV_IMAGE_DEP ?= env-platform-images
ENV_DEV_DEP ?= env-platform-build env-platform-dev

.NOTPARALLEL:
.PHONY: help env-platform-images env-platform-build env-platform-dev build-image runtime-image app-image echo-fixture images dev-image \
	test test-native test-probe-support test-three-layer-hotfix test-integration

help:
	@printf '%s\n' \
		"  make images           构建平台层 build / runtime / app 叠加镜像（零联网）" \
		"  make echo-fixture     构建内置 echo-fixture 示例应用镜像（ECHO_IMAGE 可覆盖）" \
		"  make dev-image        构建平台层开发测试镜像（零联网）" \
		"  make test             运行平台层 C 核心与离线 Busted 单元测试" \
		"  make test-integration 运行平台层探针与三层热修集成测试"

env-platform-images:
	@$(MAKE) -C "$(ENV_DIR)" platform-build platform-runtime

env-platform-build:
	@$(MAKE) -C "$(ENV_DIR)" platform-build

env-platform-dev:
	@$(MAKE) -C "$(ENV_DIR)" platform-dev

build-image: $(ENV_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --build-arg PLATFORM_ENV_BUILD_IMAGE="$(PLATFORM_ENV_BUILD_IMAGE)" --target build -t "$(BUILD_IMAGE)" .

runtime-image: $(ENV_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) $(ENV_BUILD_ARGS) --target runtime -t "$(RUNTIME_IMAGE)" .

app-image: $(ENV_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) $(ENV_BUILD_ARGS) --target app -t "$(APP_IMAGE)" .

echo-fixture: $(ENV_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --provenance=false $(ENV_BUILD_ARGS) --target echo-fixture -t "$(ECHO_IMAGE)" .

images: env-platform-images
	@$(MAKE) ENV_IMAGE_DEP= build-image runtime-image app-image

dev-image: $(ENV_DEV_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) $(ENV_DEV_ARGS) --target dev -t "$(DEV_IMAGE)" .

DEV_IMAGE_DEP ?= dev-image

test-native: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" make -f toolchain.mk test-native

test: test-native
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config.path lua_path);./tests/?.lua;./tests/?/init.lua;../skynet_base/tests/?.lua;../skynet_base/tests/?/init.lua"; \
		cpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config.path lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=../skynet_base/src/lualib/base/preload.lua tests/unit \
	'

test-probe-support: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/probe_support_smoke.sh

test-three-layer-hotfix: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/three_layer_hotfix_smoke.sh

test-integration: $(DEV_IMAGE_DEP)
	@$(MAKE) DEV_IMAGE_DEP= test-probe-support test-three-layer-hotfix
