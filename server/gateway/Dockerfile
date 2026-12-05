ARG TEMPLATE_BUILD_IMAGE=skynet-server-template-build:local
ARG TEMPLATE_RUNTIME_IMAGE=skynet-server-template-runtime:local
ARG TEMPLATE_DEV_IMAGE=skynet-server-template-dev:local

FROM ${TEMPLATE_BUILD_IMAGE} AS build
WORKDIR /opt/skynet/server/gateway
COPY server/gateway/native ./native
RUN mkdir -p luaclib \
    && cc -O2 -Wall -Wextra -Werror -fPIC -shared \
        -I../server_template/3rd/skynet/3rd/lua \
        -o luaclib/user_credentials.so native/user_credentials.c -lcrypto

FROM ${TEMPLATE_RUNTIME_IMAGE} AS gateway
WORKDIR /opt/skynet/server/gateway
COPY common/proto/common.proto common/proto/login.proto common/proto/gateway.proto ../../common/proto/
COPY common/proto/user_management ../../common/proto/user_management
RUN ../server_template/bin/lua ../server_template/deploy/check_protocol.lua login login.proto \
    && ../server_template/bin/lua ../server_template/deploy/check_protocol.lua user-management user_management/schema.proto
COPY --from=build /opt/skynet/server/gateway/luaclib/user_credentials.so ./luaclib/
COPY server/gateway/etc ./etc
COPY server/gateway/src ./src
COPY server/gateway/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_modules.lua \
    && sh ../server_template/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${TEMPLATE_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/gateway
COPY --from=build /opt/skynet/server/gateway/luaclib/user_credentials.so ./luaclib/
COPY server/gateway/etc ./etc
COPY server/gateway/src ./src
COPY server/gateway/tests ./tests
COPY server/gateway/VERSION ./VERSION
