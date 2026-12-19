PROJECT_NAME := agent
APP_PROJECT ?= $(or $(SKYNET_PROJECT),skynet-agent)
AGENT_IMAGE ?= skynet-agent-app:local
AGENT_WORKSPACE_IMAGE ?= $(APP_PROJECT)-agent-workspace:local
AGENT_BROWSER_IMAGE ?= $(APP_PROJECT)-agent-browser:local
CLIENT_APP_TOOLCHAIN_IMAGE ?= skynet-client-app-toolchain:local
CLIENT_APP_TOOLCHAIN_DEP ?= client-app-toolchain
DEV_IMAGE_DEPS := platform-build-image platform-dev-image
POST_TEST_CMD = @$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c 'node --test tests/unit/*_test.mjs'

include ../platform_sdk/project.mk

.PHONY: help client-app-toolchain build-agent build-agent-workspace build-agent-browser build test-tool-process

help:
	@printf '%s\n' \
		"  make build                    构建 Agent 及工作区、浏览器沙盒镜像" \
		"  make build-agent              仅构建 Agent 应用镜像" \
		"  make build-agent-workspace    仅构建项目工作区沙盒镜像" \
		"  make build-agent-browser      仅构建隔离浏览器沙盒镜像" \
		"  make dev-image                构建 Agent 开发测试镜像" \
		"  make test                     运行 Agent 离线单元测试（Lua + 浏览器 Node）" \
		"  make test-tool-process        运行 Agent 工具执行集成测试"

client-app-toolchain:
	@cd "$(REPOSITORY)" && sh deploy/docker-build.sh --load --provenance=false \
		-f client/Dockerfile --target app-toolchain -t "$(CLIENT_APP_TOOLCHAIN_IMAGE)" .

build-agent: platform-images
	@cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load --provenance=false \
		--build-arg AGENT_WORKSPACE_IMAGE="$(AGENT_WORKSPACE_IMAGE)" \
		--build-arg AGENT_BROWSER_IMAGE="$(AGENT_BROWSER_IMAGE)" \
		-f server/agent/Dockerfile --target agent -t "$(AGENT_IMAGE)" .

build-agent-workspace: platform-images platform-dev-image $(CLIENT_APP_TOOLCHAIN_DEP)
	@$(MAKE) -C "$(ENV_DIR)" agent-workspace-base
	@ws_env="$$($(ENV_IMAGES) image agent-workspace-base)"; \
	cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load --provenance=false \
		--build-arg AGENT_ENV_WORKSPACE_IMAGE="$$ws_env" \
		--build-arg CLIENT_APP_TOOLCHAIN_IMAGE="$(CLIENT_APP_TOOLCHAIN_IMAGE)" \
		-f server/agent/Dockerfile --target agent-workspace -t "$(AGENT_WORKSPACE_IMAGE)" .

build-agent-browser:
	@$(MAKE) -C "$(ENV_DIR)" agent-browser-base
	@br_env="$$($(ENV_IMAGES) image agent-browser-base)"; \
	cd "$(REPOSITORY)" && BUILD_NETWORK=none sh deploy/docker-build.sh --load --provenance=false \
		--build-arg AGENT_ENV_BROWSER_IMAGE="$$br_env" \
		-f server/agent/Dockerfile --target agent-browser -t "$(AGENT_BROWSER_IMAGE)" .

build: build-agent build-agent-workspace build-agent-browser

test-tool-process: $(TEST_DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" \
		../skynet_base/3rd/skynet/skynet tests/integration/tool_process.config
