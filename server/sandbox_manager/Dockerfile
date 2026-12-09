ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local

FROM debian:13 AS k8s-tools
ARG TARGETARCH
RUN set -eu \
    && apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && case "${TARGETARCH}" in \
        arm64) kubectl_sha=232f6e517633fbb4696c9eb7a0431ee14b3fccbb47360b4843d451e0d8c9a3a2 ;; \
        amd64) kubectl_sha=b8f24d467a8963354b028796a85904824d636132bef00988394cadacffe959c9 ;; \
        *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://dl.k8s.io/release/v1.32.7/bin/linux/${TARGETARCH}/kubectl" -o /usr/local/bin/kubectl \
    && printf '%s  /usr/local/bin/kubectl\n' "${kubectl_sha}" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/kubectl

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS sandbox-manager
COPY --from=k8s-tools /usr/local/bin/kubectl /usr/local/bin/kubectl
WORKDIR /opt/skynet/server/sandbox_manager
COPY server/sandbox_manager/etc ./etc
COPY server/sandbox_manager/src ./src
COPY server/sandbox_manager/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_modules.lua \
    && sh ../server_template/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/sandbox_manager
COPY server/sandbox_manager/etc ./etc
COPY server/sandbox_manager/src ./src
COPY server/sandbox_manager/tests ./tests
COPY server/sandbox_manager/VERSION ./VERSION
