FROM oven/bun:1.4.4@sha256:1d22548f177f4ff38e0c15baa3c2c46c6c2060ba2d1bc573bb4720b407548f1d AS web
WORKDIR /src
COPY package.json bun.lock tsconfig.json ./
RUN bun install --frozen-lockfile
COPY web ./web
COPY public ./public
COPY scripts/copy-installers.ts ./scripts/copy-installers.ts
RUN bun run build:client

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS lean-build
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl git build-essential libssl-dev python3 \
 && rm -rf /var/lib/apt/lists/*
COPY lean/lean-toolchain /tmp/lean-toolchain
RUN set -eu; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) target=x86_64-unknown-linux-gnu; sha=797beeb1244d07a6887942f85b32b5c03339c5a69adbb24ffa6ca747eb6bd5e4 ;; \
      arm64) target=aarch64-unknown-linux-gnu; sha=bcbd317af7c5b6a14c55cbaa601045f4bd2513ec36ae38cc0764bd894e270695 ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/elan-init.tar.gz \
      "https://github.com/leanprover/elan/releases/download/v4.5.0/elan-${target}.tar.gz"; \
    echo "$sha  /tmp/elan-init.tar.gz" | sha256sum -c -; \
    mkdir -p /tmp/elan-init-dir; \
    tar -xzf /tmp/elan-init.tar.gz -C /tmp/elan-init-dir elan-init; \
    chmod 0755 /tmp/elan-init-dir/elan-init; \
    /tmp/elan-init-dir/elan-init -y --default-toolchain "$(cat /tmp/lean-toolchain)"; \
    rm -rf /tmp/elan-init.tar.gz /tmp/elan-init-dir /tmp/lean-toolchain
ENV PATH="/root/.elan/bin:${PATH}"
WORKDIR /src
COPY lean ./lean
# build-exe.sh runs the size/bytearray gates from the repo root (cd ..),
# so the root scripts/ they live in must exist in the build image too.
COPY scripts/check-bytearray-access.sh scripts/check-source-size.sh ./scripts/
RUN cd lean && lake build Rc && sh scripts/build-exe.sh

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl tini libssl3 \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --gid 10001 rc \
 && useradd --uid 10001 --gid 10001 --home-dir /home/rc --create-home --shell /bin/sh rc \
 && passwd -d rc \
 && mkdir -p /app/assets /data \
 && chown -R rc:rc /data

COPY --from=lean-build /src/lean/.lake/build/bin/rc /usr/local/bin/rc
COPY --from=web /src/dist/assets /app/assets
COPY docker-entrypoint.sh /usr/local/bin/rc-entrypoint

RUN chmod 0755 /usr/local/bin/rc /usr/local/bin/rc-entrypoint

ENV RC_DATA_DIR=/data

EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD sh -c 'curl -fsS "http://127.0.0.1:${RC_PORT:-${PORT:-8080}}/healthz" || exit 1'
WORKDIR /app
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/rc-entrypoint"]
CMD ["/usr/local/bin/rc", "serve"]
