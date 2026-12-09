SHELL := /bin/sh
.DEFAULT_GOAL := help

REPOSITORY := $(abspath ../..)
BASE_DIR := $(abspath ../server_template)
BUILD_IMAGE := skynet-platform-sdk-build:local
RUNTIME_IMAGE := skynet-platform-sdk-runtime:local
APP_IMAGE := skynet-platform-sdk-app:local
DEV_IMAGE := skynet-platform-sdk-dev:local
DEV_RUN := docker run --rm --init
DOCKER_BUILD := sh deploy/docker-build.sh --load -f server/platform_sdk/Dockerfile
BASE_IMAGE_DEP ?= base-images
BASE_DEV_DEP ?= base-build-image base-dev-image

.NOTPARALLEL:
.PHONY: help base-images base-build-image base-dev-image build-image runtime-image app-image images dev-image \
	test test-native test-probe-support test-three-layer-hotfix test-integration

help:
	@printf '%s\n' \
		"  make images           构建平台层 build / runtime / app 叠加镜像" \
		"  make dev-image        构建平台层开发测试镜像" \
		"  make test             运行平台层 C 核心与离线 Busted 单元测试" \
		"  make test-integration 运行平台层探针与三层热修集成测试"

base-images:
	@$(MAKE) -C "$(BASE_DIR)" images

base-build-image:
	@$(MAKE) -C "$(BASE_DIR)" build-image

base-dev-image:
	@$(MAKE) -C "$(BASE_DIR)" dev-image

build-image: $(BASE_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target build -t "$(BUILD_IMAGE)" .

runtime-image: $(BASE_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target runtime -t "$(RUNTIME_IMAGE)" .

app-image: $(BASE_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target app -t "$(APP_IMAGE)" .

images: base-images
	@$(MAKE) BASE_IMAGE_DEP= build-image runtime-image app-image

dev-image: $(BASE_DEV_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --target dev -t "$(DEV_IMAGE)" .

DEV_IMAGE_DEP ?= dev-image

test-native: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" make -f toolchain.mk test-native

test: test-native
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(../server_template/bin/lua ../server_template/etc/export_path.lua etc/config.path lua_path);./tests/?.lua;./tests/?/init.lua;../server_template/tests/?.lua;../server_template/tests/?/init.lua"; \
		cpath="$$(../server_template/bin/lua ../server_template/etc/export_path.lua etc/config.path lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=../server_template/src/lualib/base/preload.lua tests/unit \
	'

test-probe-support: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/probe_support_smoke.sh

test-three-layer-hotfix: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh tests/integration/three_layer_hotfix_smoke.sh

test-integration: $(DEV_IMAGE_DEP)
	@$(MAKE) DEV_IMAGE_DEP= test-probe-support test-three-layer-hotfix
