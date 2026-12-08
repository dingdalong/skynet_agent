ARG TEMPLATE_RUNTIME_IMAGE=skynet-server-template-runtime:local
ARG TEMPLATE_DEV_IMAGE=skynet-server-template-dev:local

FROM ${TEMPLATE_RUNTIME_IMAGE} AS sandbox-manager
RUN apt-get update && apt-get install -y --no-install-recommends docker-cli \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/skynet/server/sandbox_manager
COPY server/sandbox_manager/etc ./etc
COPY server/sandbox_manager/src ./src
COPY server/sandbox_manager/deploy ./deploy
COPY server/sandbox_manager/VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_modules.lua \
    && sh ../server_template/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${TEMPLATE_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/sandbox_manager
COPY server/sandbox_manager/etc ./etc
COPY server/sandbox_manager/src ./src
COPY server/sandbox_manager/deploy ./deploy
COPY server/sandbox_manager/tests ./tests
COPY server/sandbox_manager/VERSION ./VERSION
