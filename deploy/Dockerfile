# syntax=docker/dockerfile:1.7
# One builder per toolchain; each runtime image is a separate target.
# CI builds the static web client once on x64, including for ARM64 images.
ARG WEB_STAGE=web-builder

# ---------------------------------------------------------------------------
# Rust binaries

FROM rust:1-bookworm AS builder
WORKDIR /src
COPY Cargo.toml Cargo.lock rustfmt.toml ./
COPY crates ./crates
COPY app/web/pod_host.js app/web/pod_action.js app/web/pod_layout.js ./app/web/
# Worktrees share this target cache, and a checkout's mtimes say nothing about
# what the cache last compiled. Compare content with the inputs of the last
# successful build: changed files become newer than every artifact, unchanged
# files older, so Cargo rebuilds only the affected crates. Without a record
# (first or failed build) every input counts as changed.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target,sharing=locked \
    find Cargo.toml Cargo.lock crates app/web -type f -print0 | sort -z | xargs -0 sha256sum >/tmp/inputs \
 && if [ -f target/.unum-inputs ]; then grep -vxFf target/.unum-inputs /tmp/inputs || :; else cat /tmp/inputs; fi \
    | cut -c67- | tr '\n' '\0' >/tmp/changed \
 && find Cargo.toml Cargo.lock crates app/web -type f -exec touch -d @1 {} + \
 && xargs -0 -r touch </tmp/changed \
 && rm -f target/.unum-inputs \
 && cargo build --release --locked -p unum-core -p envd \
 && cp /tmp/inputs target/.unum-inputs \
 && mkdir -p /out \
 && cp target/release/unum-server target/release/envd /out/

# ---------------------------------------------------------------------------
# Flutter web client (same app as mobile/desktop)

FROM debian:bookworm-slim AS flutter
ARG FLUTTER_VERSION=3.50.0
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git unzip xz-utils \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz" \
    | tar -xJ -C /opt \
 && git config --global --add safe.directory /opt/flutter
ENV PATH="/opt/flutter/bin:${PATH}"
RUN flutter config --no-analytics --enable-web >/dev/null && flutter precache --web >/dev/null

FROM flutter AS web-builder
WORKDIR /app
COPY app/pubspec.yaml app/pubspec.lock ./
# Keep dependencies in the builder layer. BuildKit may evict a cache mount
# independently of the layer containing .dart_tool/package_config.json.
RUN flutter pub get --enforce-lockfile
COPY app ./
RUN flutter build web --no-pub --release --no-web-resources-cdn \
 && mkdir -p /out && cp -r build/web /out/web

# ---------------------------------------------------------------------------
# Runtime images

FROM scratch AS prebuilt-web
COPY out/web/ /out/web/

# API-only test stacks (scripts/test.sh without web UI suites) skip the web
# build; core then serves only the API.
FROM debian:bookworm-slim AS no-web
RUN mkdir -p /out/web

FROM ${WEB_STAGE} AS web-files

FROM debian:bookworm-slim AS runtime-base
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/*

FROM runtime-base AS server
COPY --from=builder /out/unum-server /usr/local/bin/
COPY --from=web-files /out/web /srv/web
ENV CORE_WEB_DIR=/srv/web CORE_DATA_DIR=/data
RUN mkdir -p /data && chown 65532:65532 /data
USER 65532:65532
ENTRYPOINT ["unum-server"]

# Fixed Chromium service. Stateless: read-only root,
# profile on tmpfs.
FROM debian:bookworm-slim AS browser
RUN apt-get update \
 && apt-get install -y --no-install-recommends chromium socat xvfb xauth x11-utils ca-certificates \
      fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -m -u 1000 browser
COPY deploy/browser/start.sh /usr/local/bin/start-browser
USER 1000:1000
ENTRYPOINT ["start-browser"]

# Default sandbox image. Anything works as long as it runs envd and has /bin/sh.
FROM debian:bookworm AS sandbox
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl wget git jq unzip xz-utils procps less \
      python3 python3-pip python3-venv build-essential \
 && rm -rf /var/lib/apt/lists/*
COPY --from=builder /out/envd /usr/local/bin/envd
WORKDIR /workspace
ENTRYPOINT ["envd"]
