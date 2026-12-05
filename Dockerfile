# syntax=docker/dockerfile:1.19@sha256:b6afd42430b15f2d2a4c5a02b919e98a525b785b1aaff16747d2f623364e39b6

ARG NODE_IMAGE=node:26.14.0-bookworm-slim@sha256:c54438ba7af5c051f986abcbd084d07111a0c442343f3c27941806a4dddcb57c
ARG GO_IMAGE=golang:1.27.4-bookworm@sha256:ce59b41415e2524ae99926fe1f37ce48ba8c194dcbd2a56a65436cdcefa2bd34
ARG RUNTIME_IMAGE=debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
ARG NGINX_IMAGE=nginx:1.30.8-alpine-slim@sha256:e9eaa7298465eab06d618c51556fdcf3fb5061f9ff40bd28ee898fbd7ee7f900
ARG DOCKER_CLI_IMAGE=docker:29.10.1-cli@sha256:4e60c31615e83523afbb59773b25d055c0da9edcd5f80a4c6a6eebad49de1a25

# The Web bundle is static and identical for every target platform, so it is
# built once on the build host instead of under emulation.
FROM --platform=${BUILDPLATFORM} ${NODE_IMAGE} AS web-builder

ARG VERSION=dev

ENV NODE_OPTIONS=--max-old-space-size=1536 \
    VITE_MODEMDECK_BUILD_ID=${VERSION}
WORKDIR /workspace/web

COPY web/package.json web/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --include=dev --no-audit --no-fund

COPY web/ ./
COPY internal/audiocore/ ../internal/audiocore/
COPY scripts/build-audio-core.mjs ../scripts/build-audio-core.mjs
COPY scripts/audio-core/ ../scripts/audio-core/
COPY third_party/audio/ ../third_party/audio/
RUN npm run build


FROM ${GO_IMAGE} AS go-toolchain

ENV GOTOOLCHAIN=local \
    CGO_ENABLED=1 \
    CGO_LDFLAGS_ALLOW="-Wl,--gc-sections"
WORKDIR /workspace

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update \
    && apt-get install -y --no-install-recommends cmake=3.25.1-1 ninja-build=1.11.1-2~deb12u1

COPY third_party/audio/ /opt/modemdeck-audio/third_party/audio/
COPY internal/audiocore/native/ /opt/modemdeck-audio/internal/audiocore/native/
RUN cmake -S /opt/modemdeck-audio/internal/audiocore/native -B /opt/modemdeck-audio/build -G Ninja \
    && cmake --build /opt/modemdeck-audio/build --target md_audio_core_bundle --parallel 4 \
    && install -m 0644 /opt/modemdeck-audio/build/libmd_audio_core.a /usr/local/lib/ \
    && install -m 0644 /opt/modemdeck-audio/internal/audiocore/native/include/md_neteq.h /usr/local/include/ \
    && mkdir -p /usr/local/share/modemdeck-audio \
    && install -m 0644 /opt/modemdeck-audio/build/audio-source.sha256 /usr/local/share/modemdeck-audio/source.sha256 \
    && install -m 0755 /opt/modemdeck-audio/internal/audiocore/native/go-build-env.sh /usr/local/bin/modemdeck-go-env \
    && mkdir -p /usr/local/include/opus \
    && cp /opt/modemdeck-audio/build/upstream/src/third_party/opus/src/include/*.h /usr/local/include/opus/


ENTRYPOINT ["/usr/local/bin/modemdeck-go-env"]
SHELL ["/usr/local/bin/modemdeck-go-env", "/bin/sh", "-c"]

FROM go-toolchain AS app-builder

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev

COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    go mod download

COPY cmd/modemdeck/ ./cmd/modemdeck/
COPY cmd/modemdeck-updater/ ./cmd/modemdeck-updater/
COPY internal/ ./internal/
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build <<'EOF'
set -eu
test -n "${VERSION}"
# Resolve cgo's -lstdc++ to the archive while leaving the glibc search unchanged.
libstdcxx=$(gcc -print-file-name=libstdc++.a)
test -f "$libstdcxx"
static_libs=/tmp/modemdeck-static-libs
mkdir "$static_libs"
ln -s "$libstdcxx" "${static_libs}/libstdc++.a"
GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -mod=readonly -tags=netgo,osusergo -trimpath -buildvcs=false \
    -ldflags="-s -w -linkmode=external -extldflags '-L${static_libs} -static-libgcc' \
      -X main.version=${VERSION}" \
    -o /out/modemdeck ./cmd/modemdeck
rm "${static_libs}/libstdc++.a"
rmdir "$static_libs"

dynamic_section=$(readelf -dW /out/modemdeck)
printf '%s\n' "$dynamic_section" | awk '
    /\(NEEDED\)/ {
        if ($NF == "[libc.so.6]") libc = 1
        if ($NF !~ /^\[(libc\.so\.6|libm\.so\.6|ld-linux-(aarch64\.so\.1|x86-64\.so\.2))\]$/) {
            print "Unexpected API shared library: " $NF > "/dev/stderr"
            unexpected = 1
        }
    }
    END {
        if (!libc) print "API must dynamically link libc.so.6" > "/dev/stderr"
        exit (!libc || unexpected)
    }
'
EOF

RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    updater_version="${VERSION}" \
    && test -n "${updater_version}" \
    && CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -mod=readonly -tags=netgo,osusergo -trimpath -buildvcs=false \
    -ldflags="-s -w -X main.version=${updater_version}" \
    -o /out/modemdeck-updater ./cmd/modemdeck-updater

# Ship the license and notice files of every module linked into each binary,
# listed with the same build settings, plus the Go distribution's own.
COPY --chmod=0755 scripts/collect-go-licenses.sh /usr/local/bin/collect-go-licenses
RUN --mount=type=cache,target=/go/pkg/mod \
    set -eu; \
    export GOOS="${TARGETOS}" GOARCH="${TARGETARCH}"; \
    collect-go-licenses /out/licenses/modemdeck -tags=netgo,osusergo ./cmd/modemdeck; \
    CGO_ENABLED=0 collect-go-licenses /out/licenses/modemdeck-updater \
      -tags=netgo,osusergo ./cmd/modemdeck-updater; \
    ls /out/licenses/modemdeck/std@go*/LICENSE \
      /out/licenses/modemdeck/modernc.org/sqlite@*/LICENSE \
      /out/licenses/modemdeck-updater/std@go*/LICENSE >/dev/null


FROM scratch AS modemdeck-artifact

COPY --from=app-builder /out/modemdeck /modemdeck


FROM ${DOCKER_CLI_IMAGE} AS updater-runtime

ARG VERSION=dev
ARG BUILD_DATE=unknown
ARG VCS_REF=unknown

COPY --from=app-builder /out/modemdeck-updater /usr/local/bin/modemdeck-updater
COPY --from=app-builder /out/licenses/modemdeck-updater/ /usr/share/licenses/modemdeck/go-modules/
COPY LICENSE NOTICE.md THIRD_PARTY_NOTICES.md /usr/share/licenses/modemdeck/
COPY third_party/audio/LICENSES.txt /usr/share/licenses/modemdeck/audio-LICENSES.txt

LABEL org.opencontainers.image.title="ModemDeck Updater" \
      org.opencontainers.image.description="Digest-pinned update control plane for ModemDeck containers" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}"

USER 0:0
EXPOSE 8081
STOPSIGNAL SIGTERM

ENTRYPOINT ["/usr/local/bin/modemdeck-updater"]


FROM ${NGINX_IMAGE} AS web-runtime

ARG VERSION=dev
ARG BUILD_DATE=unknown
ARG VCS_REF=unknown

COPY --chown=101:101 web/nginx.conf /etc/nginx/nginx.conf
COPY --chown=101:101 --chmod=0755 scripts/nginx-entrypoint.sh /usr/local/bin/modemdeck-web-entrypoint
COPY --from=web-builder --chown=101:101 /workspace/web/dist/ /usr/share/nginx/html/
COPY LICENSE NOTICE.md THIRD_PARTY_NOTICES.md /usr/share/licenses/modemdeck/
COPY third_party/audio/LICENSES.txt /usr/share/licenses/modemdeck/audio-LICENSES.txt
COPY web/THIRD_PARTY_NOTICES.md /usr/share/licenses/modemdeck/web-THIRD_PARTY_NOTICES.md

LABEL org.opencontainers.image.title="ModemDeck Web" \
      org.opencontainers.image.description="ModemDeck Web frontend and API reverse proxy" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}"

USER 101:101

EXPOSE 7575 7576 7577/tcp 7577/udp
STOPSIGNAL SIGQUIT

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD wget -q -T 3 --no-check-certificate -O /dev/null https://127.0.0.1:7577/api/v1/health/live || exit 1

ENTRYPOINT ["/usr/local/bin/modemdeck-web-entrypoint"]
CMD ["-g", "daemon off;"]


FROM ${RUNTIME_IMAGE} AS runtime

ARG VERSION=dev
ARG BUILD_DATE=unknown
ARG VCS_REF=unknown
ARG MODEMDECK_UID=10001
ARG MODEMDECK_GID=10001

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates wget \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid "${MODEMDECK_GID}" modemdeck \
    && useradd --no-create-home --no-log-init --home-dir /nonexistent --shell /usr/sbin/nologin \
        --uid "${MODEMDECK_UID}" --gid modemdeck modemdeck \
    && mkdir -p /var/lib/modemdeck /run/modemdeck /tmp \
    && ln -s /var/lib/modemdeck /data \
    && chown -R "${MODEMDECK_UID}:${MODEMDECK_GID}" /var/lib/modemdeck /tmp \
    && chmod 0770 /var/lib/modemdeck \
    && chmod 0750 /run/modemdeck

COPY --from=app-builder /out/modemdeck /usr/local/bin/modemdeck
COPY --from=app-builder /out/licenses/modemdeck/ /usr/share/licenses/modemdeck/go-modules/
COPY --chmod=0755 scripts/docker-entrypoint.sh /usr/local/bin/modemdeck-entrypoint
COPY LICENSE NOTICE.md THIRD_PARTY_NOTICES.md /usr/share/licenses/modemdeck/
COPY third_party/audio/LICENSES.txt /usr/share/licenses/modemdeck/audio-LICENSES.txt

LABEL org.opencontainers.image.title="ModemDeck" \
      org.opencontainers.image.description="Self-hosted cellular communications console" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}"

ENV MODEMDECK_LISTEN_ADDRESS=0.0.0.0:8080 \
    MODEMDECK_DATABASE_PATH=/var/lib/modemdeck/modemdeck.db \
    MODEMDECK_RECORDINGS_PATH=/data/recordings \
    MODEMDECK_AGENT_SOCKET=/run/modemdeck/agent.sock \
    MODEMDECK_SECURE_COOKIES=true \
    MODEMDECK_HEALTHCHECK_URL=http://127.0.0.1:8080/api/v1/health

USER ${MODEMDECK_UID}:${MODEMDECK_GID}
WORKDIR /var/lib/modemdeck

EXPOSE 8080
STOPSIGNAL SIGTERM

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD wget -q -T 3 -O /dev/null "${MODEMDECK_HEALTHCHECK_URL}" || exit 1

ENTRYPOINT ["/usr/local/bin/modemdeck-entrypoint"]
