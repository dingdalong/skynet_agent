FROM node:26.7.0-trixie-slim AS deps
WORKDIR /opt/skynet/client
COPY client/package.json client/pnpm-lock.yaml client/pnpm-workspace.yaml ./
COPY client/apps/host/package.json ./apps/host/package.json
RUN npm install --global "$(node -p 'require("./package.json").packageManager')"
ARG TARGETARCH
RUN --mount=type=cache,id=skynet-pnpm-${TARGETARCH},target=/var/cache/pnpm \
    --mount=type=cache,id=skynet-pnpm-metadata,target=/root/.cache/pnpm \
    mkdir -p /root/.config/pnpm \
    && printf 'fetchTimeout: 300000\nverifyDepsBeforeRun: false\n' > /root/.config/pnpm/config.yaml \
    && CI=true pnpm install --frozen-lockfile --store-dir /var/cache/pnpm \
    && test -x node_modules/.bin/vite && test -x node_modules/.bin/astryx

FROM deps AS package
COPY client ./
COPY common/proto ../common/proto
# 依赖已按锁文件安装。打包不再触发 pnpm 的自动重装。
RUN --network=none node tooling/build-apps.mjs \
    && for folder in dist/workspace dist/builtins/*.skapp/ui; do \
        pnpm exec astryx doctor --built "$folder" || exit 1; \
    done

FROM scratch AS assets
COPY --from=package /opt/skynet/client/dist/workspace /workspace
COPY --from=package /opt/skynet/client/dist/builtins /builtins

FROM emscripten/emsdk:4.0.23 AS workspace-wasm
COPY client/native/core /workspace
RUN --network=none emcmake cmake -S /workspace -B /build -DBUILD_TESTING=OFF -DCMAKE_BUILD_TYPE=Release \
    && cmake --build /build --target skynet_workspace_wasm --parallel 2

FROM package AS web-package
COPY --from=workspace-wasm /build/workspace.wasm /workspace.wasm
RUN --network=none node tooling/build-web.mjs /workspace.wasm \
    && for folder in dist/web dist/web/builtins/*.skapp/ui; do \
        pnpm exec astryx doctor --built "$folder" || exit 1; \
    done

FROM scratch AS web-assets
COPY --from=web-package /opt/skynet/client/dist/web /web

FROM nginx:1.27.5-alpine AS web
COPY --from=web-package /opt/skynet/client/dist/web /usr/share/nginx/html
COPY client/apps/host/web/nginx/default.conf.template /etc/nginx/templates/default.conf.template

FROM mcr.microsoft.com/playwright:v1.64.1-noble AS web-test
WORKDIR /opt/skynet/client
COPY --from=docker:28.5.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=deps /opt/skynet/client/node_modules ./node_modules
COPY client ./
COPY common/proto ../common/proto

FROM deps AS check
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git cmake g++ make jq openssl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=docker:28.5.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:28.5.2-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/
COPY client ./
COPY common/proto ../common/proto
COPY --from=workspace-wasm /build/workspace.wasm /workspace.wasm
ENV SKYNET_WORKSPACE_WASM=/workspace.wasm
