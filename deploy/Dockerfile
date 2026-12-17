# syntax=docker/dockerfile:1.7
# One builder for every Rust binary; each runtime image is a separate target.

FROM rust:1-bookworm AS builder
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --locked -p agent-core -p env-hub -p envd \
 && mkdir -p /out \
 && cp target/release/agent-core target/release/env-hub target/release/envd /out/

FROM debian:bookworm-slim AS runtime-base
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/*

FROM runtime-base AS core
COPY --from=builder /out/agent-core /usr/local/bin/agent-core
USER 65532:65532
ENTRYPOINT ["agent-core"]

FROM runtime-base AS env-hub
COPY --from=builder /out/env-hub /usr/local/bin/env-hub
# Needs the Docker socket; runs as root inside its own container.
ENTRYPOINT ["env-hub"]

# Default sandbox image. Anything works as long as it runs envd as PID 1's
# child and has /bin/sh.
FROM debian:bookworm AS sandbox
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl wget git jq unzip xz-utils procps less \
      python3 python3-pip python3-venv build-essential \
 && rm -rf /var/lib/apt/lists/*
COPY --from=builder /out/envd /usr/local/bin/envd
WORKDIR /workspace
ENTRYPOINT ["envd"]
