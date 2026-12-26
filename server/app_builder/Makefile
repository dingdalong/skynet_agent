PROJECT_NAME := app_builder
IMAGE ?= skynet-platform-app-builder:local
CLIENT_APP_TOOLCHAIN_IMAGE ?= skynet-client-app-toolchain:local
CLIENT_APP_TOOLCHAIN_DEP ?= client-app-toolchain
DEV_IMAGE_DEPS ?= platform-images platform-dev-image $(CLIENT_APP_TOOLCHAIN_DEP)

include ../platform_sdk/project.mk

.PHONY: help client-app-toolchain build

help:
	@printf '%s\n' \
		"  make build      构建 App Builder 独立无特权封闭构建器镜像" \
		"  make dev-image  构建 App Builder 开发测试镜像" \
		"  make test       运行 App Builder 离线单元测试"

client-app-toolchain:
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load --provenance=false \
		-f client/Dockerfile --target app-toolchain -t "$(CLIENT_APP_TOOLCHAIN_IMAGE)" .

build: platform-images $(CLIENT_APP_TOOLCHAIN_DEP)
	@$(MAKE) -C "$(ENV_DIR)" k8s-tools
	@k8s_tools="$$($(ENV_IMAGES) image k8s-tools)"; \
	cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load \
		--build-arg PLATFORM_ENV_K8S_TOOLS_IMAGE="$$k8s_tools" \
		--build-arg CLIENT_APP_TOOLCHAIN_IMAGE="$(CLIENT_APP_TOOLCHAIN_IMAGE)" \
		-f server/app_builder/Dockerfile --target app-builder -t "$(IMAGE)" .
