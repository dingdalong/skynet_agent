PROJECT_NAME := agent
APP_PROJECT ?= $(or $(COMPOSE_PROJECT_NAME),skynet-agent)
AGENT_IMAGE ?= skynet-agent-app:local
DEV_IMAGE_DEPS := template-build-image template-dev-image
POST_TEST_CMD = @$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c 'node --test tests/unit/*_test.mjs'

include ../server_template/project.mk

.PHONY: help build-agent build-agent-workspace build-project-executor build-agent-browser build test-tool-process

help:
	@printf '%s\n' \
		"  make build                    构建 Agent 及工作区、执行器、浏览器伴随镜像" \
		"  make build-agent              仅构建 Agent 应用镜像" \
		"  make build-agent-workspace    仅构建项目工作区镜像" \
		"  make build-project-executor   仅构建项目执行器镜像" \
		"  make build-agent-browser      仅构建隔离浏览器镜像" \
		"  make dev-image                构建 Agent 开发测试镜像" \
		"  make test                     运行 Agent 离线单元测试（Lua + 浏览器 Node）" \
		"  make test-tool-process        运行 Agent 工具执行集成测试"

build-agent: template-images
	@cd "$(REPOSITORY)" && docker buildx build --load --provenance=false \
		-f server/agent/Dockerfile --target agent -t "$(AGENT_IMAGE)" .

build-agent-workspace: template-images
	@cd "$(REPOSITORY)" && docker buildx build --load \
		-f server/agent/Dockerfile --target agent-workspace -t "$(APP_PROJECT)-agent-workspace:local" .

build-project-executor: template-images
	@cd "$(REPOSITORY)" && docker buildx build --load \
		-f server/agent/Dockerfile --target project-executor -t "$(APP_PROJECT)-project-executor:local" .

build-agent-browser:
	@cd "$(REPOSITORY)" && docker buildx build --load \
		-f server/agent/Dockerfile --target agent-browser -t "$(APP_PROJECT)-agent-browser:local" .

build: build-agent build-agent-workspace build-project-executor build-agent-browser

test-tool-process: $(TEST_DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" \
		../server_template/3rd/skynet/skynet tests/integration/tool_process.config
