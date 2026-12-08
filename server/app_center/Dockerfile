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

FROM debian:13 AS k8s-tools
ARG TARGETARCH
RUN set -eu \
    && apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && case "${TARGETARCH}" in \
        arm64) \
            kubectl_sha=232f6e517633fbb4696c9eb7a0431ee14b3fccbb47360b4843d451e0d8c9a3a2; \
            crane_arch=arm64; \
            crane_sha=d2235f7779cd39c6e40f43701d2512c997409f629fb53e621ede0d57d3f995e2 ;; \
        amd64) \
            kubectl_sha=b8f24d467a8963354b028796a85904824d636132bef00988394cadacffe959c9; \
            crane_arch=x86_64; \
            crane_sha=36c67a932f489b3f2724b64af90b599a8ef2aa7b004872597373c0ad694dc059 ;; \
        *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://dl.k8s.io/release/v1.32.7/bin/linux/${TARGETARCH}/kubectl" -o /usr/local/bin/kubectl \
    && printf '%s  /usr/local/bin/kubectl\n' "${kubectl_sha}" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/kubectl \
    && curl -fsSL "https://github.com/google/go-containerregistry/releases/download/v0.20.3/go-containerregistry_Linux_${crane_arch}.tar.gz" -o /tmp/crane.tar.gz \
    && printf '%s  /tmp/crane.tar.gz\n' "${crane_sha}" | sha256sum -c - \
    && tar -xzf /tmp/crane.tar.gz -C /usr/local/bin crane \
    && rm -f /tmp/crane.tar.gz \
    && chmod 0755 /usr/local/bin/crane

FROM ${TEMPLATE_RUNTIME_IMAGE} AS app-center
RUN apt-get update && apt-get install -y --no-install-recommends libarchive13t64 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=k8s-tools /usr/local/bin/kubectl /usr/local/bin/crane /usr/local/bin/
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
