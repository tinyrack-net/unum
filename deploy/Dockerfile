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
# Worktrees share this target cache. A checkout can predate the cached
# binaries even when the source differs, so refresh workspace inputs.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target,sharing=locked \
    find crates -type f -exec touch {} + \
 && cargo build --release --locked -p unum-runtime -p unum-core -p env-hub -p envd -p vault -p browser-hub \
 && mkdir -p /out \
 && cp target/release/unum-runtime target/release/unum-core target/release/env-hub target/release/envd target/release/unum-vault target/release/browser-hub /out/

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
RUN --mount=type=cache,target=/root/.pub-cache flutter pub get
COPY app ./
RUN --mount=type=cache,target=/root/.pub-cache \
    flutter build web --release --no-web-resources-cdn \
 && mkdir -p /out && cp -r build/web /out/web

# ---------------------------------------------------------------------------
# Runtime images

FROM scratch AS prebuilt-web
COPY out/web/ /out/web/

FROM ${WEB_STAGE} AS web-files

FROM debian:bookworm-slim AS runtime-base
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/*

FROM runtime-base AS core
COPY --from=builder /out/unum-core /usr/local/bin/unum-core
COPY --from=web-files /out/web /srv/web
ENV CORE_WEB_DIR=/srv/web CORE_DATA_DIR=/data
RUN mkdir -p /data && chown 65532:65532 /data
USER 65532:65532
ENTRYPOINT ["unum-core"]

FROM runtime-base AS vault
COPY --from=builder /out/unum-vault /usr/local/bin/unum-vault
ENV VAULT_DATA_DIR=/data
RUN mkdir -p /data && chown 65532:65532 /data
USER 65532:65532
ENTRYPOINT ["unum-vault"]

FROM runtime-base AS env-hub
COPY --from=builder /out/unum-runtime /usr/local/bin/unum-runtime
COPY --from=builder /out/env-hub /usr/local/bin/env-hub
ENV HUB_DATA_DIR=/data
RUN mkdir -p /data && chown 65532:65532 /data
USER 65532:65532
ENTRYPOINT ["env-hub"]

FROM runtime-base AS browser-hub
COPY --from=builder /out/browser-hub /usr/local/bin/browser-hub
USER 65532:65532
ENTRYPOINT ["browser-hub"]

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
