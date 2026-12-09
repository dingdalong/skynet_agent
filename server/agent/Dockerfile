ARG PLATFORM_SDK_BUILD_IMAGE=skynet-platform-sdk-build:local
ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_APP_IMAGE=skynet-platform-sdk-app:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local

FROM ${PLATFORM_SDK_BUILD_IMAGE} AS build
WORKDIR /opt/skynet/server/agent
COPY server/agent/native ./native
RUN mkdir -p luaclib \
    && cc -O2 -Wall -Wextra -Werror native/workspace_sandbox.c -o /tmp/workspace-sandbox \
    && cc -O2 -Wall -Wextra -Werror -shared -fPIC \
        -I../server_template/3rd/skynet/3rd/lua \
        -o luaclib/agent_tls.so native/agent_tls.c -lssl -lcrypto

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS platform-runtime

FROM ${PLATFORM_SDK_APP_IMAGE} AS agent
ARG AGENT_WORKSPACE_IMAGE=skynet-agent-workspace:local
ARG AGENT_BROWSER_IMAGE=skynet-agent-browser:local
WORKDIR /opt/skynet/server/agent
ENV APP_SCHEMA=agent/schema.proto
RUN install -d -o 65532 -g 65532 /work
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY --from=build /opt/skynet/server/agent/luaclib/agent_tls.so ./luaclib/
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy/deploy.json /opt/skynet/deploy.json
RUN AGENT_WORKSPACE_IMAGE="${AGENT_WORKSPACE_IMAGE}" AGENT_BROWSER_IMAGE="${AGENT_BROWSER_IMAGE}" \
    ../server_template/bin/lua -e ' \
    package.cpath = "../server_template/luaclib/?.so;" .. package.cpath; \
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
RUN ../server_template/bin/lua ../platform_sdk/deploy/check_protocol.lua agent agent/schema.proto \
    && ../server_template/bin/lua ../server_template/deploy/check_modules.lua
RUN sh ../server_template/deploy/stamp-version.sh VERSION
USER 65532:65532
CMD ["etc/config"]

FROM debian:13-slim AS agent-workspace
RUN apt-get update && apt-get install -y --no-install-recommends git python3 ca-certificates media-types tini \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -o 65532 -g 65532 /workspace
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=platform-runtime /opt/skynet/server/server_template/bin/lua /usr/local/libexec/skynet/lua
COPY --from=platform-runtime /opt/skynet/server/platform_sdk/bin/process_launcher /usr/local/libexec/skynet/process_launcher
COPY --from=platform-runtime /opt/skynet/server/server_template/luaclib/cjson.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/server_template/luaclib/lfs.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/platform_sdk/luaclib/agent_filesystem.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/platform_sdk/luaclib/agent_process.so /usr/local/libexec/skynet/luaclib/
COPY --from=platform-runtime /opt/skynet/server/server_template/luaclib/posix /usr/local/libexec/skynet/luaclib/posix
COPY --from=platform-runtime /usr/share/doc/luaposix/copyright /usr/share/doc/luaposix/copyright
COPY server/agent/deploy/project/task.lua server/agent/deploy/project/stream.lua server/agent/deploy/project/wire.lua \
    /usr/local/libexec/skynet/lua_lib/deploy/project/
COPY server/agent/src/service/agent/workspace.lua server/agent/src/service/agent/base64.lua \
    /usr/local/libexec/skynet/lua_lib/agent/
COPY server/agent/src/service/agent/prompts/project.lua \
    /usr/local/libexec/skynet/lua_lib/agent/prompts/
USER 65532:65532
WORKDIR /workspace
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/bin/sleep"]
CMD ["infinity"]

FROM node:26.7.0-trixie-slim AS agent-browser
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    SKYNET_BROWSER_SOCKET=/tmp/skynet-browser-daemon.sock
WORKDIR /opt/skynet/browser
RUN npm install --no-save --omit=dev playwright-core@1.64.1 \
    && node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
    && apt-get update && apt-get install -y --no-install-recommends fonts-wqy-microhei tini \
    && rm -rf /var/lib/apt/lists/* /root/.npm \
    && chmod -R a+rX /ms-playwright
COPY server/agent/deploy/browser/*.mjs ./
USER 65532:65532
ENTRYPOINT ["/usr/bin/tini", "--", "node", "/opt/skynet/browser/daemon.mjs"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
COPY --from=node:26.7.0-trixie-slim /usr/local/bin/node /usr/local/bin/node
WORKDIR /opt/skynet/server/agent
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=build /opt/skynet/server/agent/luaclib/agent_tls.so ./luaclib/
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy ./deploy
COPY server/agent/tests ./tests
COPY server/agent/VERSION ./VERSION
