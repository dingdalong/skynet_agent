PROJECT_NAME := sandbox_manager
IMAGE ?= skynet-sandbox-manager:local
DEV_IMAGE_DEPS := template-dev-image

include ../server_template/project.mk

.PHONY: help build

help:
	@printf '%s\n' \
		"  make build      构建 Sandbox Manager 运行镜像" \
		"  make dev-image  构建 Sandbox Manager 开发测试镜像" \
		"  make test       运行 Sandbox Manager 离线单元测试"

build: template-images
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f server/sandbox_manager/Dockerfile --target sandbox-manager -t "$(IMAGE)" .
