ARG TEMPLATE_BUILD_IMAGE=skynet-server-template-build:local
ARG TEMPLATE_RUNTIME_IMAGE=skynet-server-template-runtime:local
ARG TEMPLATE_APP_IMAGE=skynet-server-template-app:local
ARG TEMPLATE_DEV_IMAGE=skynet-server-template-dev:local

FROM ${TEMPLATE_BUILD_IMAGE} AS build
WORKDIR /opt/skynet/server/agent
COPY common/native ../../common/native
COPY server/agent/native ./native
RUN make -C ../../common/native/agent_runtime BUILD_DIR=/tmp/agent-native /tmp/agent-native/agent_worker \
    && mkdir -p bin \
    && cp /tmp/agent-native/agent_worker bin/agent_worker
RUN cc -O2 -Wall -Wextra -Werror native/workspace_sandbox.c -o /tmp/workspace-sandbox

FROM ${TEMPLATE_RUNTIME_IMAGE} AS template-runtime

FROM ${TEMPLATE_APP_IMAGE} AS agent
WORKDIR /opt/skynet/server/agent
ENV APP_SCHEMA=agent/schema.proto AGENT_SANDBOX_BACKEND=landlock AGENT_PROJECT_CONTAINERS=1
RUN apt-get update && apt-get install -y --no-install-recommends git python3 \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -o 65532 -g 65532 /work /run/skynet-web-host
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=build /opt/skynet/server/agent/bin/agent_worker ./bin/agent_worker
COPY server/agent/3rd ./3rd
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy/project ./deploy/project
COPY server/agent/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_protocol.lua agent agent/schema.proto \
    && ../server_template/bin/lua ../server_template/deploy/check_modules.lua
RUN sh ../server_template/deploy/stamp-version.sh VERSION
USER 65532:65532
CMD ["etc/config"]

FROM debian:13 AS project-executor
RUN apt-get update && apt-get install -y --no-install-recommends curl icu-devtools \
    && rm -rf /var/lib/apt/lists/*
COPY --from=docker:28.5.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:28.5.2-cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
WORKDIR /opt/skynet/server/agent
COPY --from=template-runtime /opt/skynet/server/server_template/bin/lua ../server_template/bin/lua
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/cjson.so ../server_template/luaclib/
COPY --from=template-runtime /opt/skynet/server/server_template/luaclib/posix ../server_template/luaclib/posix
COPY --from=template-runtime /opt/skynet/server/server_template/src/lualib/docker ../server_template/src/lualib/docker
COPY --from=template-runtime /usr/share/doc/luaposix/copyright /usr/share/doc/luaposix/copyright
COPY server/agent/deploy/compose.yaml server/agent/deploy/broker.lua ./deploy/
COPY server/agent/deploy/project/wire.lua server/agent/deploy/project/stream.lua ./deploy/project/
ENV LUA_PATH="./?.lua;../server_template/src/lualib/?.lua;;" \
    LUA_CPATH="../server_template/luaclib/?.so;;"
ENTRYPOINT ["../server_template/bin/lua", "deploy/broker.lua"]

FROM node:26.7.0-trixie-slim AS agent-browser
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
WORKDIR /opt/skynet/browser
RUN npm install --no-save --omit=dev playwright-core@1.64.1 \
    && node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
    && apt-get update && apt-get install -y --no-install-recommends fonts-wqy-microhei \
    && rm -rf /var/lib/apt/lists/* /root/.npm \
    && chmod -R a+rX /ms-playwright \
    && install -d -o 65532 -g 65532 /run/skynet-web-host
COPY server/agent/deploy/browser/*.mjs ./
USER 65532:65532
ENTRYPOINT ["node", "/opt/skynet/browser/daemon.mjs"]

FROM ${TEMPLATE_DEV_IMAGE} AS dev
RUN apt-get update && apt-get install -y --no-install-recommends bubblewrap \
    && rm -rf /var/lib/apt/lists/*
COPY --from=node:26.7.0-trixie-slim /usr/local/bin/node /usr/local/bin/node
WORKDIR /opt/skynet/server/agent
COPY --from=build /tmp/workspace-sandbox /tmp/workspace-sandbox
COPY --from=build /opt/skynet/server/agent/bin/agent_worker ./bin/agent_worker
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/agent ../../common/proto/agent
COPY server/agent/3rd ./3rd
COPY server/agent/etc ./etc
COPY server/agent/src ./src
COPY server/agent/deploy ./deploy
COPY server/agent/tests ./tests
COPY server/agent/VERSION ./VERSION
