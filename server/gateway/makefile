PROJECT_NAME := gateway
IMAGE ?= skynet-gateway:local

include ../server_template/project.mk

.PHONY: help build

help:
	@printf '%s\n' \
		"  make build      构建 Gateway 运行镜像" \
		"  make dev-image  构建 Gateway 开发测试镜像" \
		"  make test       运行 Gateway 离线单元测试"

build: template-images
	@cd "$(REPOSITORY)" && docker buildx build --load -f server/gateway/Dockerfile --target gateway -t "$(IMAGE)" .
