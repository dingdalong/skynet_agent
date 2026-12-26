FROM node:26.7.0-trixie-slim AS client-node
WORKDIR /opt/skynet/client

FROM client-node AS deps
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

FROM deps AS app-toolchain
COPY client/tooling/app-aliases.mjs client/tooling/build-apps.mjs client/tooling/check-boundaries.mjs \
    client/tooling/client-toolchain.mjs \
    client/tooling/create-app.mjs client/tooling/file-hashes.mjs client/tooling/generated-file.mjs \
    client/tooling/generate-protocol.mjs client/tooling/generate-tokens.mjs client/tooling/load-protocol.mjs \
    client/tooling/static-web-protocol.mjs client/tooling/store-assets.mjs \
    ./tooling/
COPY client/tooling/fixtures/echo ./tooling/fixtures/echo
COPY client/packages/contracts ./packages/contracts
COPY client/packages/app-runtime ./packages/app-runtime
COPY client/packages/app-sdk ./packages/app-sdk
COPY client/packages/ui ./packages/ui
COPY client/packages/tokens ./packages/tokens
COPY common/proto ../common/proto
RUN --network=none node tooling/generate-tokens.mjs --check \
    && printf '#!/bin/sh\nexec node /opt/skynet/client/tooling/client-toolchain.mjs "$@"\n' \
        > /usr/local/bin/skynet-client-toolchain \
    && printf '#!/bin/sh\nexec node /opt/skynet/client/node_modules/@astryxdesign/cli/clients/cli/bin/astryx.mjs "$@"\n' \
        > /usr/local/bin/astryx \
    && chmod 0755 /usr/local/bin/skynet-client-toolchain /usr/local/bin/astryx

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
COPY client/apps/host/web/nginx/15-skynet-access.sh /docker-entrypoint.d/15-skynet-access.sh
COPY client/apps/host/web/nginx/default.conf.template /etc/nginx/templates/default.conf.template
RUN chmod 0755 /docker-entrypoint.d/15-skynet-access.sh

FROM client-node AS kubectl
ARG TARGETARCH
RUN set -eu \
    && apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && case "${TARGETARCH}" in \
        arm64) kubectl_sha=232f6e517633fbb4696c9eb7a0431ee14b3fccbb47360b4843d451e0d8c9a3a2 ;; \
        amd64) kubectl_sha=b8f24d467a8963354b028796a85904824d636132bef00988394cadacffe959c9 ;; \
        *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://dl.k8s.io/release/v1.32.7/bin/linux/${TARGETARCH}/kubectl" -o /usr/local/bin/kubectl \
    && printf '%s  /usr/local/bin/kubectl\n' "${kubectl_sha}" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/kubectl

FROM client-node AS web-test
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
COPY --from=deps /opt/skynet/client/node_modules/playwright-core ./node_modules/playwright-core
RUN node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
    && rm -rf /var/lib/apt/lists/*
COPY --from=kubectl /usr/local/bin/kubectl /usr/local/bin/kubectl
# Web 夹具使用 ws 和 protobufjs；锁文件中的 protobufjs 依赖 long。
COPY --from=deps /opt/skynet/client/node_modules/ws ./node_modules/ws
COPY --from=deps /opt/skynet/client/node_modules/protobufjs ./node_modules/protobufjs
COPY --from=deps /opt/skynet/client/node_modules/long ./node_modules/long
COPY client/tooling ./tooling
COPY common/proto ../common/proto

FROM deps AS check
RUN set -eu \
    && apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git cmake g++ make jq openssl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=kubectl /usr/local/bin/kubectl /usr/local/bin/kubectl
COPY --from=docker:28.5.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:28.5.2-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/
COPY client ./
COPY common/proto ../common/proto
COPY --from=workspace-wasm /build/workspace.wasm /workspace.wasm
ENV SKYNET_WORKSPACE_WASM=/workspace.wasm
