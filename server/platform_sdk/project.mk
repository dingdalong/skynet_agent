PLATFORM_DIR := $(abspath ../platform_sdk)
DOCKER_BUILD := sh deploy/docker-build.sh
DEV_IMAGE_DEPS ?= platform-build-image platform-dev-image
EXTRA_TEST_PATHS := ../platform_sdk/tests/?.lua;../platform_sdk/tests/?/init.lua;

include ../skynet_base/project.mk

.PHONY: platform-images platform-build-image platform-dev-image

platform-images:
	@$(MAKE) -C "$(PLATFORM_DIR)" images

platform-build-image:
	@$(MAKE) -C "$(PLATFORM_DIR)" build-image

platform-dev-image:
	@$(MAKE) -C "$(PLATFORM_DIR)" dev-image
