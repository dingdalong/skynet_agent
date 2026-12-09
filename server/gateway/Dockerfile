ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS gateway
WORKDIR /opt/skynet/server/gateway
COPY common/proto/common.proto common/proto/gateway.proto ../../common/proto/
COPY common/proto/user_management ../../common/proto/user_management
RUN ../server_template/bin/lua ../platform_sdk/deploy/check_protocol.lua user-management user_management/schema.proto
COPY server/gateway/etc ./etc
COPY server/gateway/src ./src
COPY server/gateway/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_modules.lua \
    && sh ../server_template/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/gateway
COPY server/gateway/etc ./etc
COPY server/gateway/src ./src
COPY server/gateway/tests ./tests
COPY server/gateway/VERSION ./VERSION
