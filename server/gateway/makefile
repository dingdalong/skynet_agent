PROJECT_NAME := gateway
IMAGE ?= skynet-gateway:local
DEV_IMAGE_DEPS := platform-dev-image

include ../platform_sdk/project.mk

.PHONY: help build bench-gateway

help:
	@printf '%s\n' \
		"  make build          构建 Gateway 运行镜像" \
		"  make dev-image      构建 Gateway 开发测试镜像" \
		"  make test           运行 Gateway 离线单元测试" \
		"  make bench-gateway  运行单实例 .gateway 容量基线压测"

build: platform-images
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load -f server/gateway/Dockerfile --target gateway -t "$(IMAGE)" .

bench-gateway: dev-image
	@$(DEV_RUN) --network none \
		-e SKYNET_CFG_OVERRIDE=./tests/bench/override.lua \
		-e CLUSTER_KEY_FILE=/tmp/bench.key \
		-e APP_CENTER_PORT=19982 \
		-e GATEWAY_CLUSTER_PORT=19982 \
		"$(DEV_IMAGE)" \
		sh -ec 'umask 077; mkdir -p /tmp/mongo-config; printf "127.0.0.1\n" >/tmp/mongo-config/host; printf "27017\n" >/tmp/mongo-config/port; printf "root\n" >/tmp/mongo-config/username; printf "admin\n" >/tmp/mongo-config/authdb; printf "bench-secret-password\n" >/tmp/mongo-config/password; export MONGO_CONFIG_DIR=/tmp/mongo-config; echo "ENV: $$(uname -s) $$(uname -m), nproc=$$(nproc)"; ../skynet_base/3rd/skynet/skynet ./tests/bench/router.config'
