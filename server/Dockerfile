FROM debian:13 AS build-tools
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev libreadline-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server

FROM build-tools AS build
COPY common/native ../common/native
COPY server/toolchain.mk ./makefile
COPY server/3rd ./3rd
COPY server/src/service/app/agent/native ./src/service/app/agent/native
COPY server/src/service/user_manager/credentials.c ./src/service/user_manager/credentials.c
RUN make linux MALLOC_STATICLIB= SKYNET_DEFINES=-DNOUSE_JEMALLOC
COPY server/deploy/workspace_sandbox.c /tmp/workspace_sandbox.c
RUN cc -O2 -Wall -Wextra -Werror /tmp/workspace_sandbox.c -o /tmp/workspace-sandbox

FROM build AS luaposix
RUN --network=none --mount=type=bind,source=server/deploy/build-luaposix.sh,target=/tmp/build-luaposix.sh \
    sh /tmp/build-luaposix.sh

FROM debian:13 AS project-executor
RUN apt-get update && apt-get install -y --no-install-recommends curl icu-devtools && rm -rf /var/lib/apt/lists/*
COPY --from=docker:28.5.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:28.5.2-cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
WORKDIR /opt/skynet/server
COPY --from=build /opt/skynet/server/3rd/skynet/3rd/lua/lua ./bin/lua
COPY --from=build /opt/skynet/server/luaclib/cjson.so ./luaclib/
COPY --from=luaposix /opt/posix ./luaclib
COPY server/src/lualib/docker ./src/lualib/docker
COPY server/deploy/agent/compose.yaml server/deploy/agent/broker.lua ./deploy/agent/
COPY server/deploy/project/wire.lua server/deploy/project/stream.lua ./deploy/project/
ENV LUA_PATH="./?.lua;./src/lualib/?.lua;;" LUA_CPATH="./luaclib/?.so;;"
ENTRYPOINT ["./bin/lua", "deploy/agent/broker.lua"]
COPY server/3rd/luaposix/LICENSE /usr/share/doc/luaposix/copyright

FROM debian:13 AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends libssl3t64 ca-certificates netcat-openbsd && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server
COPY --from=build /opt/skynet/server/3rd/skynet/skynet ./3rd/skynet/skynet
COPY --from=build /opt/skynet/server/3rd/skynet/cservice ./3rd/skynet/cservice
COPY --from=build /opt/skynet/server/3rd/skynet/luaclib ./3rd/skynet/luaclib
COPY --from=build /opt/skynet/server/luaclib ./luaclib
COPY server/3rd/skynet/lualib ./3rd/skynet/lualib
COPY server/3rd/skynet/service ./3rd/skynet/service
COPY server/3rd/lua-protobuf/*.lua ./3rd/lua-protobuf/
COPY common/enum ../common/enum
COPY server/etc ./etc
COPY server/src/lualib ./src/lualib
COPY server/src/clusteragent.lua ./src/
COPY server/src/service/database ./src/service/database
COPY server/src/service/init.lua ./src/service/init.lua
ENTRYPOINT ["./3rd/skynet/skynet"]

FROM build AS app-center-build
RUN apt-get update && apt-get install -y --no-install-recommends libarchive-dev && rm -rf /var/lib/apt/lists/*
COPY server/deploy/native/package_archive.c ./deploy/native/
RUN cc -O2 -Wall -Wextra -Werror -shared -fPIC -I3rd/skynet/3rd/lua \
    -o luaclib/package_archive.so deploy/native/package_archive.c -larchive

FROM runtime AS app-center
RUN apt-get update && apt-get install -y --no-install-recommends curl docker-cli docker-compose libarchive13t64 && rm -rf /var/lib/apt/lists/*
COPY common/proto/common.proto ../common/proto/
COPY common/proto/app_center ../common/proto/app_center
RUN --mount=type=bind,from=build,source=/opt/skynet/server/3rd/skynet/3rd/lua/lua,target=/tmp/lua \
    --mount=type=bind,source=server/deploy/check_protocol.lua,target=/tmp/check_protocol.lua \
    /tmp/lua /tmp/check_protocol.lua app-center app_center/schema.proto
COPY --from=luaposix /opt/posix ./luaclib
COPY server/3rd/luaposix/LICENSE /usr/share/doc/luaposix/copyright
COPY server/src/center_main.lua server/src/submit_app.lua ./src/
COPY server/src/service/app/app_center ./src/service/app/app_center
COPY --from=build /opt/skynet/server/3rd/skynet/3rd/lua/lua ./3rd/skynet/3rd/lua/lua
COPY --from=build /opt/skynet/server/bin/process_launcher ./bin/
COPY --from=app-center-build /opt/skynet/server/luaclib/package_archive.so ./luaclib/
COPY server/deploy/container.lua server/deploy/client_package_extract.lua ./deploy/
COPY server/deploy/agent/compose.yaml ./deploy/agent/compose.yaml
RUN --mount=type=bind,source=server/deploy/stamp-version.sh,target=/tmp/stamp-version.sh \
    sh /tmp/stamp-version.sh src/service/app/app_center/VERSION
CMD ["etc/config.center"]

FROM runtime AS gateway
COPY common/proto/common.proto common/proto/login.proto common/proto/gateway.proto ../common/proto/
COPY common/proto/user_management ../common/proto/user_management
RUN --mount=type=bind,from=build,source=/opt/skynet/server/3rd/skynet/3rd/lua/lua,target=/tmp/lua \
    --mount=type=bind,source=server/deploy/check_protocol.lua,target=/tmp/check_protocol.lua \
    /tmp/lua /tmp/check_protocol.lua login login.proto
RUN --mount=type=bind,from=build,source=/opt/skynet/server/3rd/skynet/3rd/lua/lua,target=/tmp/lua \
    --mount=type=bind,source=server/deploy/check_protocol.lua,target=/tmp/check_protocol.lua \
    /tmp/lua /tmp/check_protocol.lua user-management user_management/schema.proto
COPY server/src/main.lua ./src/
COPY server/src/service/app_routes ./src/service/app_routes
COPY server/src/service/gateway ./src/service/gateway
COPY server/src/service/logind ./src/service/logind
COPY server/src/service/user_manager/init.lua ./src/service/user_manager/
COPY server/src/service/client ./src/service/client
COPY server/src/service/websocket ./src/service/websocket
RUN --mount=type=bind,source=server/deploy/stamp-version.sh,target=/tmp/stamp-version.sh \
    sh /tmp/stamp-version.sh src/service/gateway/VERSION
CMD ["etc/config"]

FROM runtime AS app
COPY server/src/app_main.lua ./src/
COPY server/src/service/app_endpoint ./src/service/app_endpoint
COPY --from=build /opt/skynet/server/3rd/skynet/3rd/lua/lua ./bin/lua
COPY server/deploy/check_protocol.lua ./deploy/check_protocol.lua
CMD ["etc/config.app"]

FROM app AS agent
COPY --from=luaposix /opt/posix ./luaclib
ENV APP_SCHEMA=agent/schema.proto AGENT_WORKSPACE_ROOT=/work AGENT_SANDBOX_BACKEND=landlock AGENT_PROJECT_CONTAINERS=1
RUN apt-get update && apt-get install -y --no-install-recommends git python3 && rm -rf /var/lib/apt/lists/* \
    && install -d -o 65532 -g 65532 /work /run/skynet-web-host
COPY --from=build /tmp/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=build /opt/skynet/server/bin ./bin
COPY server/3rd/lua-openai ./3rd/lua-openai
COPY server/3rd/tableshape ./3rd/tableshape
COPY common/proto/common.proto ../common/proto/
COPY common/proto/agent ../common/proto/agent
COPY server/src/service/app/agent ./src/service/app/agent
COPY server/deploy/project/*.lua ./deploy/project/
RUN bin/lua deploy/check_protocol.lua agent agent/schema.proto
RUN --mount=type=bind,source=server/deploy/stamp-version.sh,target=/tmp/stamp-version.sh \
    sh /tmp/stamp-version.sh src/service/app/agent/VERSION
USER 65532:65532
COPY server/3rd/luaposix/LICENSE /usr/share/doc/luaposix/copyright

FROM node:26.7.0-trixie-slim AS agent-browser
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
WORKDIR /opt/skynet/browser
RUN npm install --no-save --omit=dev playwright-core@1.64.1 \
    && node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
    && apt-get update && apt-get install -y --no-install-recommends fonts-wqy-microhei \
    && rm -rf /var/lib/apt/lists/* /root/.npm \
    && chmod -R a+rX /ms-playwright \
    && install -d -o 65532 -g 65532 /run/skynet-web-host
COPY server/deploy/browser/*.mjs ./
USER 65532:65532
ENTRYPOINT ["node", "/opt/skynet/browser/daemon.mjs"]

FROM app AS echo-fixture
ENV APP_SCHEMA=echo.proto APP_INSTANCES=1
COPY server/tests/fixtures/echo/echo.proto ../common/proto/
COPY server/tests/fixtures/echo/init.lua server/tests/fixtures/echo/VERSION ./src/service/app/echo/
RUN bin/lua deploy/check_protocol.lua echo echo.proto
RUN --mount=type=bind,source=server/deploy/stamp-version.sh,target=/tmp/stamp-version.sh \
    sh /tmp/stamp-version.sh src/service/app/echo/VERSION

FROM build-tools AS dev-tools
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

FROM dev-tools AS dev
RUN apt-get update && apt-get install -y --no-install-recommends \
    bubblewrap jq netcat-openbsd openssl unzip \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /opt/skynet /opt/skynet
COPY --from=build /tmp/workspace-sandbox /tmp/workspace-sandbox
RUN curl -fsSL https://luarocks.github.io/luarocks/releases/luarocks-3.13.0.tar.gz \
    | tar xz -C /tmp \
    && cd /tmp/luarocks-3.13.0 \
    && lua_dir=/opt/skynet/server/3rd/skynet/3rd/lua \
    && ./configure --lua-version=5.5 --with-lua-bin="$lua_dir" --with-lua-include="$lua_dir" \
    && make install \
    && luarocks install busted 2.3.0-1 \
    && rm -rf /tmp/luarocks-3.13.0
COPY --from=luaposix /opt/posix ./luaclib
COPY --from=node:26.7.0-trixie-slim /usr/local/bin/node /usr/local/bin/node
COPY common/enum ../common/enum
COPY common/proto ../common/proto
COPY server/etc ./etc
COPY server/src ./src
COPY server/deploy/console.sh ./deploy/console.sh
COPY server/deploy/browser ./deploy/browser
COPY server/deploy/project ./deploy/project
COPY server/tests ./tests

FROM dev-tools AS formatter
# 安装层不继承任何仓库源码，最后才从 build 取 Lua 和格式化脚本的 C 模块。
RUN apt-get update && apt-get install -y --no-install-recommends git clang-format-19 \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/bin/clang-format-19 /usr/local/bin/clang-format
ARG TARGETARCH
RUN case "$TARGETARCH" in \
        arm64) arch=arm64; checksum=17b8e401a874440adeb649e5024c364f2bb9d15156c74a40e56d1ae9a1b2e4f2 ;; \
        amd64) arch=x64; checksum=93ad326b10f6c00911dd8c450fa098332dbd8f9f45d1052f5636a2d54479b947 ;; \
        *) printf '不支持 LuaLS 架构：%s\n' "$TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fSL --retry 3 -o /tmp/luals.tar.gz "https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-linux-$arch.tar.gz" \
    && printf '%s  %s\n' "$checksum" /tmp/luals.tar.gz | sha256sum -c - \
    && mkdir /opt/luals && tar -xzf /tmp/luals.tar.gz -C /opt/luals \
    && rm /tmp/luals.tar.gz
COPY --from=build /opt/skynet/server/3rd/skynet/3rd/lua/lua /usr/local/bin/lua
COPY --from=build /opt/skynet/server/luaclib/cjson.so /opt/skynet/server/luaclib/lfs.so ./luaclib/
ENV PATH="/opt/luals/bin:${PATH}" \
    LUA_CPATH="/opt/skynet/server/luaclib/?.so;;"
