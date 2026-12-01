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

FROM deps AS check
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git cmake g++ make jq openssl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=docker:28.5.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:28.5.2-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/
COPY client ./
COPY common/proto ../common/proto
