PROJECT_NAME := app_builder
IMAGE ?= skynet-platform-app-builder:local
DEV_IMAGE_DEPS ?= platform-images platform-dev-image

include ../platform_sdk/project.mk

.PHONY: help build

help:
	@printf '%s\n' \
		"  make build      构建 App Builder 独立无特权构建器镜像" \
		"  make dev-image  构建 App Builder 开发测试镜像" \
		"  make test       运行 App Builder 离线单元测试"

build: platform-images
	@$(MAKE) -C "$(ENV_DIR)" k8s-tools
	@k8s_tools="$$($(ENV_IMAGES) image k8s-tools)"; \
	cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load \
		--build-arg PLATFORM_ENV_K8S_TOOLS_IMAGE="$$k8s_tools" \
		-f server/app_builder/Dockerfile --target app-builder -t "$(IMAGE)" .
