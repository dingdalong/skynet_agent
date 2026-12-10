ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local
ARG PLATFORM_ENV_K8S_TOOLS_IMAGE=skynet-agent-env-k8s-tools:local

FROM ${PLATFORM_ENV_K8S_TOOLS_IMAGE} AS k8s-tools

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS app-center
COPY --from=k8s-tools /usr/local/bin/kubectl /usr/local/bin/crane /usr/local/bin/
WORKDIR /opt/skynet/server/app_center
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/app_center ../../common/proto/app_center
RUN ../skynet_base/bin/lua ../platform_sdk/deploy/check_protocol.lua app-center app_center/schema.proto
COPY server/app_center/etc ./etc
COPY server/app_center/src ./src
COPY server/app_center/deploy ./deploy
COPY server/app_center/VERSION ./VERSION
RUN ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua \
    && sh ../skynet_base/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/app_center
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/app_center ../../common/proto/app_center
COPY server/app_center/etc ./etc
COPY server/app_center/src ./src
COPY server/app_center/deploy ./deploy
COPY server/app_center/tests ./tests
COPY server/app_center/VERSION ./VERSION
