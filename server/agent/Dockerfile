ARG PLATFORM_SDK_BUILD_IMAGE=skynet-platform-sdk-build:local
ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_APP_IMAGE=skynet-platform-sdk-app:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local
ARG CLIENT_APP_TOOLCHAIN_IMAGE=skynet-client-app-toolchain:local
ARG AGENT_ENV_WORKSPACE_IMAGE=skynet-agent-env-agent-workspace-base:local
ARG AGENT_ENV_BROWSER_IMAGE=skynet-agent-env-agent-browser-base:local

FROM ${PLATFORM_SDK_BUILD_IMAGE} AS build
WORKDIR /opt/skynet/server/agent
COPY server/agent/native ./native
RUN mkdir -p luaclib \
    && cc -O2 -Wall -Wextra -Werror native/workspace_sandbox.c -o /tmp/workspace-sandbox \
    && cc -O2 -Wall -Wextra -Werror native/git_sandbox.c -o /tmp/git-sandbox \
    && cc -O2 -Wall -Wextra -Werror -shared -fPIC \
        -I../skynet_base/3rd/skynet/3rd/lua \
        -o luaclib/agent_tls.so native/agent_tls.c -lssl -lcrypto

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS platform-runtime

FROM ${PLATFORM_SDK_APP_IMAGE} AS platform-app

FROM ${PLATFORM_SDK_DEV_IMAGE} AS platform-dev

FROM ${CLIENT_APP_TOOLCHAIN_IMAGE} AS client-toolchain

FROM ${PLATFORM_SDK_APP_IMAGE} AS agent
ARG AGENT_WORKSPACE_IMAGE=skynet-agent-workspace:local
ARG AGENT_BROWSER_IMAGE=skynet-agent-browser:local
WORKDIR /opt/skynet/server/agent
RUN install -d -o 65532 -g 65532 /work
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY --from=build /tmp/git-sandbox /usr/local/libexec/git-sandbox
COPY --from=build /opt/skynet/server/agent/luaclib/agent_tls.so ./luaclib/
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy/deploy.json /opt/skynet/deploy.json
RUN AGENT_WORKSPACE_IMAGE="${AGENT_WORKSPACE_IMAGE}" AGENT_BROWSER_IMAGE="${AGENT_BROWSER_IMAGE}" \
    ../skynet_base/bin/lua -e ' \
    package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath; \
    local json = require("cjson"); \
    json.encode_escape_forward_slash(false); \
    local ws = assert(os.getenv("AGENT_WORKSPACE_IMAGE")); \
    local br = assert(os.getenv("AGENT_BROWSER_IMAGE")); \
    local f = assert(io.open("/opt/skynet/deploy.json", "rb")); \
    local doc = json.decode(assert(f:read("a"))); \
    f:close(); \
    for _, c in ipairs(doc.sandboxes.templates.workspace.containers) do \
        if c.name == "runner" then c.image = ws elseif c.name == "browser" then c.image = br end \
    end; \
    local out = assert(io.open("/opt/skynet/deploy.json", "wb")); \
    assert(out:write(json.encode(doc), "\n")); \
    out:close()'
COPY server/agent/VERSION ./VERSION
RUN ../skynet_base/bin/lua ../platform_sdk/deploy/check_protocol.lua agent agent/schema.proto \
    && ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua
RUN sh ../skynet_base/deploy/stamp-version.sh VERSION
USER 65532:65532
CMD ["etc/config"]

FROM ${AGENT_ENV_WORKSPACE_IMAGE} AS agent-workspace
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=platform-runtime /opt/skynet/server/skynet_base/bin/lua /usr/local/libexec/skynet/lua
COPY --from=platform-runtime /opt/skynet/server/platform_sdk/bin/process_launcher /usr/local/libexec/skynet/process_launcher
COPY --from=platform-runtime /opt/skynet/server/skynet_base/luaclib/cjson.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/skynet_base/luaclib/lfs.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/platform_sdk/luaclib/agent_filesystem.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/platform_sdk/luaclib/agent_process.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/skynet_base/luaclib/posix /usr/local/libexec/skynet/luaclib/posix
COPY --from=platform-runtime /usr/share/doc/luaposix/copyright /usr/share/doc/luaposix/copyright
COPY server/agent/deploy/browser/net_guard.mjs \
    /usr/local/libexec/skynet/lua_lib/deploy/browser/
COPY server/agent/deploy/project/task.lua server/agent/deploy/project/readonly.lua server/agent/deploy/project/stream.lua server/agent/deploy/project/wire.lua server/agent/deploy/project/web_fetch.mjs server/agent/deploy/project/video_slice.lua \
    /usr/local/libexec/skynet/lua_lib/deploy/project/
COPY server/agent/src/service/agent/workspace.lua server/agent/src/service/agent/base64.lua server/agent/src/service/agent/media_video.lua \
    /usr/local/libexec/skynet/lua_lib/agent/
COPY server/agent/src/service/agent/prompts/project.lua \
    /usr/local/libexec/skynet/lua_lib/agent/prompts/
# 仅工作区阶段合入完整只读 skynet-platform-sdk-app 底座树、Busted 单测工具、客户端工具链及 skynet-app CLI（不打进业务底座镜像）。
COPY --from=platform-app /opt/skynet /opt/skynet
COPY --from=platform-dev /usr/local/share/lua /usr/local/share/lua
COPY --from=platform-dev /usr/local/lib/lua /usr/local/lib/lua
COPY --from=platform-dev /usr/local/lib/luarocks /usr/local/lib/luarocks
COPY --from=platform-dev /usr/local/etc/luarocks /usr/local/etc/luarocks
COPY --from=platform-dev /usr/local/bin/busted /usr/local/bin/busted
COPY --from=platform-dev /opt/skynet/server/skynet_base/tests/testkit /usr/local/share/skynet-testkit/testkit
COPY --from=client-toolchain /opt/skynet/client /opt/skynet/client
COPY --from=client-toolchain /usr/local/bin/skynet-client-toolchain /usr/local/bin/astryx /usr/local/bin/
COPY --from=platform-dev /opt/skynet/server/platform_sdk/deploy/app_cli/skynet-app /usr/local/bin/skynet-app
RUN sed -i 's#/opt/skynet/server/skynet_base/3rd/skynet/3rd/lua/lua#/opt/skynet/server/skynet_base/bin/lua#g' /usr/local/bin/busted \
    && chmod 0755 /usr/local/bin/busted /usr/local/bin/skynet-app
USER 65532:65532
WORKDIR /workspace
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/bin/sleep"]
CMD ["infinity"]

FROM ${AGENT_ENV_BROWSER_IMAGE} AS agent-browser
COPY server/agent/deploy/browser/*.mjs ./
USER 65532:65532
ENTRYPOINT ["/usr/bin/tini", "--", "node", "/opt/skynet/browser/daemon.mjs"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/agent
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=build /tmp/git-sandbox /usr/local/libexec/git-sandbox
COPY --from=build /opt/skynet/server/agent/luaclib/agent_tls.so ./luaclib/
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY common/proto/testdata/agent_task_events.json ../../common/proto/testdata/agent_task_events.json
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy ./deploy
COPY server/agent/tests ./tests
COPY server/agent/VERSION ./VERSION
