PROJECT_NAME := app_center
IMAGE ?= skynet-app-center:local
DEV_IMAGE_DEPS := platform-dev-image

include ../platform_sdk/project.mk

.PHONY: help build

help:
	@printf '%s\n' \
		"  make build      构建 App Center 运行镜像" \
		"  make dev-image  构建 App Center 开发测试镜像" \
		"  make test       运行 App Center 离线单元测试"

build: platform-images
	@$(MAKE) -C "$(ENV_DIR)" k8s-tools
	@k8s_tools="$$($(ENV_IMAGES) image k8s-tools)"; \
	cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load \
		--build-arg PLATFORM_ENV_K8S_TOOLS_IMAGE="$$k8s_tools" \
		-f server/app_center/Dockerfile --target app-center -t "$(IMAGE)" .
