ARG PLATFORM_SDK_RUNTIME_IMAGE=skynet-platform-sdk-runtime:local
ARG PLATFORM_SDK_APP_IMAGE=skynet-platform-sdk-app:local
ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local
ARG PLATFORM_ENV_K8S_TOOLS_IMAGE=skynet-agent-env-k8s-tools:local

FROM ${PLATFORM_ENV_K8S_TOOLS_IMAGE} AS k8s-tools
FROM ${PLATFORM_SDK_APP_IMAGE} AS sdk-app

FROM ${PLATFORM_SDK_RUNTIME_IMAGE} AS app-builder
# 独立构建器仅携带 crane 执行无特权叠层推镜，不携带 kubectl、不拥有任何 K8s RBAC 权限。
COPY --from=k8s-tools /usr/local/bin/crane /usr/local/bin/crane
# 完整复制实际被叠层的 skynet-platform-sdk-app 底座只读文件树，作为协议与模块校验的唯一真源。
COPY --from=sdk-app /opt/skynet /opt/skynet-sdk-app
WORKDIR /opt/skynet/server/app_builder
COPY server/app_builder/etc ./etc
COPY server/app_builder/src ./src
COPY server/app_builder/VERSION ./VERSION
RUN ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua \
    && sh ../skynet_base/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${PLATFORM_SDK_DEV_IMAGE} AS dev
COPY --from=sdk-app /opt/skynet /opt/skynet-sdk-app
WORKDIR /opt/skynet/server/app_builder
COPY server/app_builder/etc ./etc
COPY server/app_builder/src ./src
COPY server/app_builder/tests ./tests
COPY server/app_builder/VERSION ./VERSION
