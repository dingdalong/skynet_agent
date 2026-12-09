ARG PLATFORM_SDK_DEV_IMAGE=skynet-platform-sdk-dev:local
ARG GATEWAY_DEV_IMAGE=skynet-gateway-dev:local
ARG APP_CENTER_DEV_IMAGE=skynet-app_center-dev:local
ARG AGENT_DEV_IMAGE=skynet-agent-dev:local

FROM ${GATEWAY_DEV_IMAGE} AS gateway-dev
FROM ${APP_CENTER_DEV_IMAGE} AS app-center-dev
FROM ${AGENT_DEV_IMAGE} AS agent-dev

FROM ${PLATFORM_SDK_DEV_IMAGE} AS platform-test
COPY --from=agent-dev /usr/local/libexec/workspace-sandbox /usr/local/libexec/workspace-sandbox
COPY --from=gateway-dev /opt/skynet/server/gateway /opt/skynet/server/gateway
COPY --from=app-center-dev /opt/skynet/server/app_center /opt/skynet/server/app_center
COPY --from=agent-dev /opt/skynet/server/agent /opt/skynet/server/agent
COPY common/proto /opt/skynet/common/proto
COPY server/tests /opt/skynet/server/tests
WORKDIR /opt/skynet/server/tests
