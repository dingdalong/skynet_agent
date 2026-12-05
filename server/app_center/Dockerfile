ARG TEMPLATE_BUILD_IMAGE=skynet-server-template-build:local
ARG TEMPLATE_RUNTIME_IMAGE=skynet-server-template-runtime:local
ARG TEMPLATE_DEV_IMAGE=skynet-server-template-dev:local

FROM ${TEMPLATE_BUILD_IMAGE} AS build
RUN apt-get update && apt-get install -y --no-install-recommends libarchive-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/app_center
COPY server/app_center/native ./native
RUN mkdir -p luaclib \
    && cc -O2 -Wall -Wextra -Werror -shared -fPIC \
        -I../server_template/3rd/skynet/3rd/lua \
        -o luaclib/package_archive.so native/package_archive.c -larchive

FROM ${TEMPLATE_RUNTIME_IMAGE} AS app-center
RUN apt-get update && apt-get install -y --no-install-recommends curl docker-cli docker-compose libarchive13t64 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/app_center
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/app_center ../../common/proto/app_center
RUN ../server_template/bin/lua ../server_template/deploy/check_protocol.lua app-center app_center/schema.proto
COPY --from=build /opt/skynet/server/app_center/luaclib/package_archive.so ./luaclib/
COPY server/app_center/etc ./etc
COPY server/app_center/src ./src
COPY server/app_center/deploy ./deploy
COPY server/app_center/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_modules.lua \
    && sh ../server_template/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${TEMPLATE_DEV_IMAGE} AS dev
RUN apt-get update && apt-get install -y --no-install-recommends libarchive13t64 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/app_center
COPY common/proto/common.proto ../../common/proto/
COPY common/proto/app_center ../../common/proto/app_center
COPY --from=build /opt/skynet/server/app_center/luaclib/package_archive.so ./luaclib/
COPY server/app_center/etc ./etc
COPY server/app_center/src ./src
COPY server/app_center/deploy ./deploy
COPY server/app_center/tests ./tests
COPY server/app_center/VERSION ./VERSION
