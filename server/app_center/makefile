PROJECT_NAME := app_center
IMAGE ?= skynet-app-center:local
DEV_IMAGE_DEPS := template-dev-image

include ../server_template/project.mk

.PHONY: help build

help:
	@printf '%s\n' \
		"  make build      构建 App Center 运行镜像" \
		"  make dev-image  构建 App Center 开发测试镜像" \
		"  make test       运行 App Center 离线单元测试"

build: template-images
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load -f server/app_center/Dockerfile --target app-center -t "$(IMAGE)" .
