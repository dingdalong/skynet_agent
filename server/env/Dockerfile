ARG BASE_BUILD_IMAGE=skynet-base-build:local
ARG BASE_RUNTIME_IMAGE=skynet-base-runtime:local
ARG BASE_DEV_IMAGE=skynet-base-dev:local

FROM ${BASE_BUILD_IMAGE} AS platform-build
RUN apt-get update && apt-get install -y --no-install-recommends libarchive-dev \
    && rm -rf /var/lib/apt/lists/*

FROM ${BASE_RUNTIME_IMAGE} AS platform-runtime
RUN apt-get update && apt-get install -y --no-install-recommends libarchive13t64 git \
    && rm -rf /var/lib/apt/lists/*

FROM ${BASE_DEV_IMAGE} AS platform-dev
RUN apt-get update && apt-get install -y --no-install-recommends libarchive-dev ripgrep git ffmpeg \
    && rm -rf /var/lib/apt/lists/*
COPY --from=node:26.7.0-trixie-slim /usr/local/bin/node /usr/local/bin/node

FROM debian:13 AS k8s-tools-builder
ARG TARGETARCH
RUN set -eu \
    && apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && case "${TARGETARCH}" in \
        arm64) \
            kubectl_sha=232f6e517633fbb4696c9eb7a0431ee14b3fccbb47360b4843d451e0d8c9a3a2; \
            crane_arch=arm64; \
            crane_sha=d2235f7779cd39c6e40f43701d2512c997409f629fb53e621ede0d57d3f995e2 ;; \
        amd64) \
            kubectl_sha=b8f24d467a8963354b028796a85904824d636132bef00988394cadacffe959c9; \
            crane_arch=x86_64; \
            crane_sha=36c67a932f489b3f2724b64af90b599a8ef2aa7b004872597373c0ad694dc059 ;; \
        *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://dl.k8s.io/release/v1.32.7/bin/linux/${TARGETARCH}/kubectl" -o /usr/local/bin/kubectl \
    && printf '%s  /usr/local/bin/kubectl\n' "${kubectl_sha}" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/kubectl \
    && curl -fsSL "https://github.com/google/go-containerregistry/releases/download/v0.20.3/go-containerregistry_Linux_${crane_arch}.tar.gz" -o /tmp/crane.tar.gz \
    && printf '%s  /tmp/crane.tar.gz\n' "${crane_sha}" | sha256sum -c - \
    && tar -xzf /tmp/crane.tar.gz -C /usr/local/bin crane \
    && rm -f /tmp/crane.tar.gz \
    && chmod 0755 /usr/local/bin/crane

FROM scratch AS k8s-tools
COPY --from=k8s-tools-builder /usr/local/bin/kubectl /usr/local/bin/crane /usr/local/bin/

FROM node:26.7.0-trixie-slim AS agent-workspace-base
RUN apt-get update && apt-get install -y --no-install-recommends git python3 ripgrep ffmpeg ca-certificates media-types tini libarchive13t64 libssl3t64 \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -o 65532 -g 65532 /workspace

FROM node:26.7.0-trixie-slim AS agent-browser-base
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    SKYNET_BROWSER_SOCKET=/tmp/skynet-browser-daemon.sock
WORKDIR /opt/skynet/browser
RUN npm install --no-save --omit=dev playwright-core@1.64.1 \
    && node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
    && apt-get update && apt-get install -y --no-install-recommends fonts-wqy-microhei tini \
    && rm -rf /var/lib/apt/lists/* /root/.npm \
    && chmod -R a+rX /ms-playwright
