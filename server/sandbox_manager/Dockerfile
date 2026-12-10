ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local
ARG PLATFORM_ENV_K8S_TOOLS_IMAGE=skynet-agent-env-k8s-tools:local

FROM ${PLATFORM_ENV_K8S_TOOLS_IMAGE} AS k8s-tools

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS sandbox-manager
COPY --from=k8s-tools /usr/local/bin/kubectl /usr/local/bin/kubectl
WORKDIR /opt/skynet/server/sandbox_manager
COPY server/sandbox_manager/etc ./etc
COPY server/sandbox_manager/src ./src
COPY server/sandbox_manager/VERSION ./VERSION
RUN ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua \
    && sh ../skynet_base/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/sandbox_manager
COPY server/sandbox_manager/etc ./etc
COPY server/sandbox_manager/src ./src
COPY server/sandbox_manager/tests ./tests
COPY server/sandbox_manager/VERSION ./VERSION
