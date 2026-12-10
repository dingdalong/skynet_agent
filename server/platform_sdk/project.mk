export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS \
	ENV_IMAGE_MODE ENV_IMAGE_REGISTRY ENV_IMAGE_TAG ENV_IMAGE_PULL_ALWAYS \
	OFFLINE BUILD_NETWORK BUILD_PLATFORM

PLATFORM_DIR := $(abspath ../platform_sdk)
ENV_DIR := $(abspath ../env)
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" \
	ENV_IMAGE_MODE="$(ENV_IMAGE_MODE)" ENV_IMAGE_REGISTRY="$(ENV_IMAGE_REGISTRY)" ENV_IMAGE_TAG="$(ENV_IMAGE_TAG)" ENV_IMAGE_PULL_ALWAYS="$(ENV_IMAGE_PULL_ALWAYS)" \
	OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)"
ENV_IMAGES := $(ENV_IMAGE_ENV) sh "$(ENV_DIR)/env-images.sh"
DOCKER_BUILD := sh deploy/docker-build.sh
DEV_IMAGE_DEPS ?= platform-build-image platform-dev-image
DEV_BUILD_ARGS ?=
EXTRA_TEST_PATHS := ../platform_sdk/tests/?.lua;../platform_sdk/tests/?/init.lua;

include ../skynet_base/project.mk

.PHONY: platform-images platform-build-image platform-dev-image

platform-images:
	@$(MAKE) -C "$(PLATFORM_DIR)" images

platform-build-image:
	@$(MAKE) -C "$(PLATFORM_DIR)" ENV_IMAGE_DEP=env-platform-build build-image

platform-dev-image:
	@$(MAKE) -C "$(PLATFORM_DIR)" dev-image
