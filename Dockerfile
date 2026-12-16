# syntax=docker.io/docker/dockerfile:1
#
# Self-contained OpenHost packaging of Cap (https://github.com/CapSoftware/cap).
# Runs the whole open-source Loom as ONE rootless container: Cap's web app +
# bundled MySQL 8 + MinIO (S3 API) + a Caddy front-proxy, all data on the
# instance's persistent disk. Nothing leaves the box.
#
# Cap officially requires MySQL 8 — its migrations use JSON-function GENERATED
# columns that MariaDB rejects — so we run on a glibc base (Ubuntu) with real
# mysql-server. Cap's web app and media-server are built here from an upstream
# release, fetched by commit, with our small patches (patches/) applied.

# Upstream release we build: CapSoftware/cap tag cap-v0.6.3. Fetched by commit, so a
# moved tag can't change what we build; bump both together.
ARG CAP_COMMIT=029aa29a4c1cebf66f585829aef5ff8dbbca908c

FROM docker.io/oven/bun:1.4.4@sha256:1d22548f177f4ff38e0c15baa3c2c46c6c2060ba2d1bc573bb4720b407548f1d AS bun

# --- Cap's source at CAP_COMMIT, with patches/ applied ---
FROM docker.io/library/node:24.23.0-bookworm-slim@sha256:f3690d9da7fcdea20facb2f14f08cbd0f6e442164d8b4bae44f11e850597b48f AS capsrc
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*
ARG CAP_COMMIT
WORKDIR /src
COPY patches/ /patches/
RUN git init -q \
    && git fetch -q --depth 1 https://github.com/CapSoftware/cap.git "${CAP_COMMIT}" \
    && git checkout -q FETCH_HEAD \
    && test "$(git rev-parse HEAD)" = "${CAP_COMMIT}" \
    && for p in /patches/*.patch; do echo "applying $p"; git apply "$p"; done \
    && rm -rf .git

# --- Cap web app (Next.js standalone), built like upstream's apps/web/Dockerfile but on
#     glibc (Debian) instead of Alpine, so its native modules (sharp, ...) match the runtime ---
FROM capsrc AS capweb-build
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
# The same .env upstream's "Docker Build Web" workflow writes before building.
RUN printf 'WEB_URL=http://localhost:3000\nNEXT_PUBLIC_DOCKER_BUILD=true\n' > .env \
    && bun install --frozen-lockfile
ENV NEXT_PUBLIC_DOCKER_BUILD=true NEXT_PUBLIC_WEB_URL=http://localhost:3000 NEXT_TELEMETRY_DISABLED=1
# Cloud in a Bottle builds the image within the app's memory_mb (4 GB): keep Node's heap
# well under it (Turbopack's native memory comes on top), with one build worker (patches/0003).
RUN NODE_OPTIONS=--max-old-space-size=2048 bun run build:web \
    && mkdir -p /app/apps/web/.next \
    && cp -a apps/web/.next/standalone/. /app/ \
    && cp -a apps/web/.next/static /app/apps/web/.next/static \
    && cp -a apps/web/public /app/apps/web/public \
    && cp -a packages/database/migrations /app/apps/web/migrations

# --- Cap's media-server (Bun + FFmpeg): transcoding, HLS, thumbnails, Loom import ---
#     Built like upstream's apps/media-server/Dockerfile (minus its test run), from the same commit.
FROM bun AS mediaserver
WORKDIR /app
COPY --from=capsrc /src/apps/media-server/package.json /src/apps/media-server/bun.lock ./
RUN bun install --frozen-lockfile --production
COPY --from=capsrc /src/apps/media-server/src ./src
COPY --from=capsrc /src/apps/media-server/capcodec.md ./capcodec.md

# --- glibc runtime: MySQL 8 + Node 24 + MinIO + Caddy ---
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# MySQL 8 server/client (core packages avoid the systemd/postinst datadir dance),
# plus tools. mysql-server-core provides /usr/sbin/mysqld; mysql-common creates
# the `mysql` system user.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       mysql-server-core-8.0 mysql-client-core-8.0 mysql-common \
       ffmpeg ca-certificates curl xz-utils tar \
    && id mysql >/dev/null 2>&1 || (groupadd -r mysql && useradd -r -g mysql -s /usr/sbin/nologin mysql) \
    && rm -rf /var/lib/apt/lists/*

# Node 24 (glibc) via NodeSource — matches the version Cap's app was built with.
# The setup script is fetched at a fixed nodesource/distributions commit and the
# nodejs package pinned to an exact version; bump NODEJS_VERSION deliberately.
ARG NODESOURCE_REF=c6e581b0d24e5d043476ddb947d70e6fe10e83c9
ARG NODEJS_VERSION=24.23.0-1nodesource1
RUN curl -fsSL "https://raw.githubusercontent.com/nodesource/distributions/${NODESOURCE_REF}/scripts/deb/setup_24.x" -o /tmp/setup_node.sh \
    && echo "6e3d580f5bd7ccf2aa1e8df8d35c60d78e873c3ff8beb282c9bebd914904ad72  /tmp/setup_node.sh" | sha256sum -c - \
    && bash /tmp/setup_node.sh && rm /tmp/setup_node.sh \
    && apt-get install -y --no-install-recommends "nodejs=${NODEJS_VERSION}" \
    && rm -rf /var/lib/apt/lists/* \
    && node --version

# MinIO server + Caddy, matched to the host architecture.
# dl.min.io and MinIO's container images are gone; the official release binaries
# remain on the (archived) minio/minio GitHub releases, verified by sha256.
# Caddy is checked against the sha512 in its release's caddy_2.11.9_checksums.txt.
ARG MINIO_RELEASE=RELEASE.2025-09-07T16-13-09Z
RUN set -eux; \
    case "$(uname -m)" in \
      x86_64) A=amd64; MINIO_SHA256=7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f; \
        CADDY_SHA512=0e85544340290a16ce4bfb76fe7d65e9de1bf3a6e67f5ccfff30b30d27ea4c73e078077b7bf3e58ae60b6b12e44327705287059c775bca5782e8ee85ea7edd75 ;; \
      aarch64) A=arm64; MINIO_SHA256=5c83cd2cf151717ba0243f73e1c7802ff36e272b67144bdd7f1f7d684fd6f03d; \
        CADDY_SHA512=9e5e76d7888542924de2c25353ae87c5f77e2a22c5b1198633cae13688922282e05383d142599205c88d8d80eee5e967d291214d7abce4835329a191b20dd6e0 ;; \
      *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/minio/minio/releases/download/${MINIO_RELEASE}/minio.linux-${A}.${MINIO_RELEASE}" -o /usr/local/bin/minio; \
    echo "${MINIO_SHA256}  /usr/local/bin/minio" | sha256sum -c -; \
    chmod +x /usr/local/bin/minio; /usr/local/bin/minio --version; \
    curl -fsSL "https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_linux_${A}.tar.gz" -o /tmp/caddy.tgz; \
    echo "${CADDY_SHA512}  /tmp/caddy.tgz" | sha512sum -c -; \
    tar -xzf /tmp/caddy.tgz -C /usr/local/bin caddy; rm /tmp/caddy.tgz; caddy version

# Cap's web app (standalone) lives at /app (server at /app/apps/web/server.js).
# Built on glibc, so the sharp it ships (for Next's image optimizer) loads here.
COPY --from=capweb-build /app /app
RUN cd /app && node -e "require('sharp'); console.log('sharp OK')"

# Bundled media-server: copy the Bun runtime + the app. Both stages are glibc
# (Debian/Ubuntu), so the native node-av addon is ABI-compatible; it uses the
# system ffmpeg installed above. Runs as a loopback process on :3456.
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
COPY --from=mediaserver /app /opt/media-server

COPY Caddyfile /etc/caddy/Caddyfile
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# The OpenHost router terminates TLS and forwards plain HTTP to this port.
EXPOSE 8080

ENTRYPOINT ["/entrypoint.sh"]
