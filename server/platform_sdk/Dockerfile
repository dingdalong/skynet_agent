ARG PLATFORM_ENV_BUILD_IMAGE=skynet-agent-env-platform-build:local
ARG PLATFORM_ENV_RUNTIME_IMAGE=skynet-agent-env-platform-runtime:local
ARG PLATFORM_ENV_DEV_IMAGE=skynet-agent-env-platform-dev:local

FROM ${PLATFORM_ENV_BUILD_IMAGE} AS build
WORKDIR /opt/skynet/server/platform_sdk
COPY common/native ../../common/native
COPY server/platform_sdk/toolchain.mk ./toolchain.mk
COPY server/platform_sdk/native ./native
RUN make -f toolchain.mk build

FROM ${PLATFORM_ENV_RUNTIME_IMAGE} AS runtime
WORKDIR /opt/skynet/server/platform_sdk
COPY --from=build /opt/skynet/server/platform_sdk/luaclib ./luaclib
COPY --from=build /opt/skynet/server/platform_sdk/bin ./bin
COPY --from=build /opt/skynet/server/platform_sdk/bin/git-sandbox /usr/local/libexec/git-sandbox
COPY common/enum ../../common/enum
COPY common/proto/wire.json ../../common/proto/
COPY server/platform_sdk/etc/config.path ./etc/
COPY server/platform_sdk/src/lualib ./src/lualib
COPY server/platform_sdk/src/service ./src/service
COPY server/platform_sdk/deploy/check_protocol.lua ./deploy/

FROM runtime AS app
COPY server/platform_sdk/src/app_main.lua ./src/
# 派生应用沿用这个工作目录，只需加入协议、服务入口和 VERSION。
WORKDIR /opt/skynet/server/app
COPY server/platform_sdk/etc/app ./etc
CMD ["etc/config"]

FROM app AS echo-fixture
COPY server/platform_sdk/tests/fixtures/echo/echo.proto ../../common/proto/
COPY server/platform_sdk/tests/fixtures/echo/init.lua ./src/service/echo/init.lua
COPY server/platform_sdk/tests/fixtures/echo/deploy.json /opt/skynet/deploy.json
COPY server/platform_sdk/tests/fixtures/echo/VERSION ./VERSION
RUN ../skynet_base/bin/lua ../platform_sdk/deploy/check_protocol.lua echo echo.proto \
    && ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua
RUN sh ../skynet_base/deploy/stamp-version.sh VERSION

FROM ${PLATFORM_ENV_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/platform_sdk
COPY --from=build /opt/skynet/server/platform_sdk/luaclib ./luaclib
COPY --from=build /opt/skynet/server/platform_sdk/bin ./bin
COPY --from=build /opt/skynet/server/platform_sdk/bin/git-sandbox /usr/local/libexec/git-sandbox
COPY common/native ../../common/native
COPY common/enum ../../common/enum
COPY common/proto ../../common/proto
COPY server/platform_sdk/toolchain.mk ./toolchain.mk
COPY server/platform_sdk/native ./native
COPY server/platform_sdk/etc ./etc
COPY server/platform_sdk/src ./src
COPY server/platform_sdk/deploy ./deploy
COPY server/platform_sdk/tests ./tests
