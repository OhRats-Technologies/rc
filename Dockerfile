FROM oven/bun:1.4.4 AS web
WORKDIR /src
COPY package.json bun.lock tsconfig.json ./
RUN bun install --frozen-lockfile
COPY web ./web
COPY public ./public
COPY scripts/copy-installers.ts ./scripts/copy-installers.ts
RUN bun run build:client

FROM debian:bookworm-slim AS lean-build
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl git build-essential libssl-dev \
 && rm -rf /var/lib/apt/lists/*
COPY lean/lean-toolchain /tmp/lean-toolchain
RUN curl -fsSL https://raw.githubusercontent.com/leanprover/elan/master/elan-init.sh \
      | sh -s -- -y --default-toolchain "$(cat /tmp/lean-toolchain)" \
 && rm /tmp/lean-toolchain
ENV PATH="/root/.elan/bin:${PATH}"
WORKDIR /src
COPY lean ./lean
RUN cd lean && lake build Rc && sh scripts/build-exe.sh

FROM debian:bookworm-slim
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
