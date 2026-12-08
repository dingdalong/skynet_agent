ARG TEMPLATE_BUILD_IMAGE=skynet-server-template-build:local
ARG TEMPLATE_RUNTIME_IMAGE=skynet-server-template-runtime:local
ARG TEMPLATE_APP_IMAGE=skynet-server-template-app:local
ARG TEMPLATE_DEV_IMAGE=skynet-server-template-dev:local

FROM ${TEMPLATE_BUILD_IMAGE} AS build
WORKDIR /opt/skynet/server/agent
COPY server/agent/native ./native
RUN mkdir -p luaclib \
    && cc -O2 -Wall -Wextra -Werror native/workspace_sandbox.c -o /tmp/workspace-sandbox \
    && cc -O2 -Wall -Wextra -Werror -shared -fPIC \
        -I../server_template/3rd/skynet/3rd/lua \
        -o luaclib/agent_tls.so native/agent_tls.c -lssl -lcrypto

FROM ${TEMPLATE_RUNTIME_IMAGE} AS template-runtime

FROM ${TEMPLATE_APP_IMAGE} AS agent
WORKDIR /opt/skynet/server/agent
ENV APP_SCHEMA=agent/schema.proto
RUN install -d -o 65532 -g 65532 /work
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY --from=build /opt/skynet/server/agent/luaclib/agent_tls.so ./luaclib/
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy/deploy.json /opt/skynet/deploy.json
COPY server/agent/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_protocol.lua agent agent/schema.proto \
    && ../server_template/bin/lua ../server_template/deploy/check_modules.lua
RUN sh ../server_template/deploy/stamp-version.sh VERSION
USER 65532:65532
CMD ["etc/config"]

FROM debian:13-slim AS agent-workspace
RUN apt-get update && apt-get install -y --no-install-recommends git python3 ca-certificates media-types \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -o 65532 -g 65532 /workspace
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=template-runtime /opt/skynet/server/server_template/bin/lua /usr/local/libexec/skynet/lua
COPY --from=template-runtime /opt/skynet/server/server_template/bin/process_launcher /usr/local/libexec/skynet/process_launcher
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/cjson.so /usr/local/libexec/skynet/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/lfs.so /usr/local/libexec/skynet/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/agent_filesystem.so /usr/local/libexec/skynet/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/agent_process.so /usr/local/libexec/skynet/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/posix /usr/local/libexec/skynet/luaclib/posix
COPY --from=template-runtime /usr/share/doc/luaposix/copyright /usr/share/doc/luaposix/copyright
COPY server/agent/deploy/project/task.lua server/agent/deploy/project/stream.lua server/agent/deploy/project/wire.lua \
    /usr/local/libexec/skynet/lua_lib/deploy/project/
COPY server/agent/src/service/agent/workspace.lua server/agent/src/service/agent/base64.lua \
    /usr/local/libexec/skynet/lua_lib/agent/
COPY server/agent/src/service/agent/prompts/project.lua \
    /usr/local/libexec/skynet/lua_lib/agent/prompts/
USER 65532:65532
WORKDIR /workspace
ENTRYPOINT ["/usr/bin/sleep"]
CMD ["infinity"]

FROM debian:13-slim AS project-executor
WORKDIR /opt/skynet/server/agent
RUN install -d -o 0 -g 0 /run/skynet-project /run/skynet-browser-control
COPY --from=template-runtime /opt/skynet/server/server_template/bin/lua ../server_template/bin/lua
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/cjson.so ../server_template/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/lfs.so ../server_template/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/posix ../server_template/luaclib/posix
COPY --from=template-runtime /opt/skynet/server/server_template/src/lualib/docker/engine.lua \
    ../server_template/src/lualib/docker/engine.lua
COPY --from=template-runtime /usr/share/doc/luaposix/copyright /usr/share/doc/luaposix/copyright
COPY server/agent/deploy/broker.lua ./deploy/
COPY server/agent/deploy/project/wire.lua server/agent/deploy/project/stream.lua ./deploy/project/
ENV LUA_PATH="./?.lua;../server_template/src/lualib/?.lua;;" \
    LUA_CPATH="../server_template/luaclib/?.so;;"
ENTRYPOINT ["../server_template/bin/lua", "deploy/broker.lua"]

FROM node:26.7.0-trixie-slim AS agent-browser
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    SKYNET_BROWSER_SOCKET=/run/skynet-browser/daemon.sock
WORKDIR /opt/skynet/browser
RUN npm install --no-save --omit=dev playwright-core@1.64.1 \
    && node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
    && apt-get update && apt-get install -y --no-install-recommends fonts-wqy-microhei \
    && rm -rf /var/lib/apt/lists/* /root/.npm \
    && chmod -R a+rX /ms-playwright \
    && install -d -o 65532 -g 65532 /run/skynet-browser
COPY server/agent/deploy/browser/*.mjs ./
USER 65532:65532
ENTRYPOINT ["node", "/opt/skynet/browser/daemon.mjs"]

FROM ${TEMPLATE_DEV_IMAGE} AS dev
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
