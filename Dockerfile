# syntax=docker/dockerfile:1@sha256:2780b5c3bab67f1f76c781860de469442999ed1a0d7992a5efdf2cffc0e3d769

# ── Build stage ──────────────────────────────────────────────────────────────
FROM docker.io/eclipse-temurin:25-jdk-noble@sha256:e1a6ad3d4280bd8c0e501c240b51c85534caf2322a2ae9156fc64ed263f3892f AS builder

# Install Node.js directly from the official distribution with SHA256 verification.
# To update: download the new tarball, verify against nodejs.org/dist/vX.Y.Z/SHASUMS256.txt,
# and update both NODE_VERSION and NODE_SHA256 below.
RUN apt-get update && apt-get install -y --no-install-recommends curl libatomic1 && rm -rf /var/lib/apt/lists/*

ARG NODE_VERSION=26.3.1
ARG NODE_SHA256_AMD64=e892cd615e637edebcf22f9653d80fba63167ad6754d20881fd52cc37be81441
ARG NODE_SHA256_ARM64=2f0829b201e9db20996ae15bce62138df1e3d317775b005778b05cf7b19714f1
ARG TARGETARCH
RUN case "${TARGETARCH}" in \
      arm64) NODE_ARCH=linux-arm64; NODE_SHA256="${NODE_SHA256_ARM64}" ;; \
      *)     NODE_ARCH=linux-x64;   NODE_SHA256="${NODE_SHA256_AMD64}" ;; \
    esac \
    && curl -fsSL https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-${NODE_ARCH}.tar.gz \
       -o /tmp/node.tar.gz \
    && echo "${NODE_SHA256}  /tmp/node.tar.gz" | sha256sum --check \
    && tar -xzf /tmp/node.tar.gz -C /usr/local --strip-components=1 \
    && rm /tmp/node.tar.gz \
    && node --version \
    && npm --version

WORKDIR /workspace

# Download the Gradle wrapper JARs in a dedicated layer so they are cached
# independently of source changes.
COPY gradle/ gradle/
COPY gradlew gradlew.bat ./
RUN ./gradlew --version --no-daemon -q

COPY . .

# Build the distribution (all deps bundled in lib/).
# Node.js is installed above; the node-gradle plugin uses it from PATH (download=false).
# BuildKit cache mounts persist Gradle/npm downloads across builds.
# gitleaksTargets is derived from TARGETARCH so only the matching binary is bundled,
# keeping each arch-specific image lean (amd64 image carries only linux_x64, etc.).
# The commit is passed in rather than read from the checkout: this image has no git binary, and the
# build context's .git would only be readable with one. Defaults to 'unknown' so a plain `docker build`
# still produces a working image, just one that cannot name its commit.
ARG BUILD_COMMIT=unknown
RUN --mount=type=cache,target=/root/.gradle/caches \
    --mount=type=cache,target=/root/.gradle/wrapper \
    --mount=type=cache,target=/gitleaks-cache \
    --mount=type=cache,target=/root/.npm \
    case "${TARGETARCH}" in \
      arm64) GITLEAKS_TARGET=linux_arm64 ;; \
      *)     GITLEAKS_TARGET=linux_x64   ;; \
    esac \
    && GITLEAKS_CACHE_DIR=/gitleaks-cache \
       ./gradlew clean :fogwall-server:installDist :fogwall-dashboard:installDist generateThirdPartyNotices \
       -PgitleaksTargets=${GITLEAKS_TARGET} -PbuildCommit=${BUILD_COMMIT} --no-daemon -q

# Prepend a conf/ directory to the classpath so that a mounted fogwall-local.yml
# is picked up by JettyConfigurationLoader at runtime.
RUN sed -i \
    's|^CLASSPATH=\$APP_HOME/lib|CLASSPATH=$APP_HOME/conf:$APP_HOME/lib|' \
    fogwall-dashboard/build/install/fogwall-dashboard/bin/fogwall-dashboard \
    fogwall-server/build/install/fogwall-server/bin/fogwall-server

# ── Runtime stage: standalone server (no dashboard, no Spring, no Node) ────────
# Not built by default — `docker build --target server .` opts in explicitly.
# Lighter footprint: no React/Node build step, no Spring/dashboard dependencies.
FROM docker.io/eclipse-temurin:25-jre-noble@sha256:22979b66470fe2b26bfe2716793388ddcc131cc6965772f1d0383c8154138fdd AS server

# Packages to upgrade beyond what the base image ships, space-separated. Patches CVEs that are fixed in Ubuntu's
# repos but not yet in the upstream temurin rebuild. Changing the value re-runs the layer; prune it once the base
# image catches up. The step stays in place; an empty list makes it a no-op.
ARG SECURITY_UPGRADE_PKGS="libc6 libc-bin locales"
# Changes weekly in CI (docker-publish.yml) so the layer below is rebuilt against the current Ubuntu archive instead
# of being served from the build cache, which would skip the upgrade even after a fix is published.
ARG APT_REFRESH=none

WORKDIR /app

RUN echo "apt refresh window: ${APT_REFRESH}" \
    && apt-get update \
    && apt-get install -y --no-install-recommends git \
    && if [ -n "${SECURITY_UPGRADE_PKGS}" ]; then \
         apt-get install -y --only-upgrade ${SECURITY_UPGRADE_PKGS}; \
       fi \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder \
    /workspace/fogwall-server/build/install/fogwall-server/ /app/

COPY --from=builder /workspace/LICENSE /app/LICENSE
COPY --from=builder \
    /workspace/build/notices/server/THIRD-PARTY-NOTICES.json \
    /workspace/build/notices/server/THIRD-PARTY-NOTICES.txt \
    /app/

# Bundled upstream SSH host keys, baked at a stable path so operators can mount their own to add or rotate host
# keys without upgrading fogwall (point server.ssh.known-hosts-path here to use it).
COPY --from=builder \
    /workspace/fogwall-core/src/main/resources/ssh/known_hosts /etc/fogwall/known_hosts

# Create the conf directory; mount a fogwall-{profile}.yml here to override config.
RUN mkdir -p /app/conf

RUN bash -c 'mkdir -p /app/{.data,logs,home} \
    && chown -R 1000:0 /app/{.data,logs,home} \
    && chmod g+rwX /app/{.data,logs,home}'

ENV HOME=/app/home

EXPOSE 8080
# SSH transport (server.ssh.enabled, default false) - declared for images that opt into it.
EXPOSE 2222

USER 1000

ENTRYPOINT ["/app/bin/fogwall-server"]

# ── Runtime stage: dashboard (default) ──────────────────────────────────────────
FROM docker.io/eclipse-temurin:25-jre-noble@sha256:22979b66470fe2b26bfe2716793388ddcc131cc6965772f1d0383c8154138fdd AS dashboard

# See the server stage: packages to upgrade beyond what the base image ships, and the weekly cache refresh.
ARG SECURITY_UPGRADE_PKGS="libc6 libc-bin locales"
ARG APT_REFRESH=none

WORKDIR /app

RUN echo "apt refresh window: ${APT_REFRESH}" \
    && apt-get update \
    && apt-get install -y --no-install-recommends git \
    && if [ -n "${SECURITY_UPGRADE_PKGS}" ]; then \
         apt-get install -y --only-upgrade ${SECURITY_UPGRADE_PKGS}; \
       fi \
    && rm -rf /var/lib/apt/lists/*

# Copy the built distribution
COPY --from=builder \
    /workspace/fogwall-dashboard/build/install/fogwall-dashboard/ /app/

COPY --from=builder /workspace/LICENSE /app/LICENSE
COPY --from=builder \
    /workspace/build/notices/dashboard/THIRD-PARTY-NOTICES.json \
    /workspace/build/notices/dashboard/THIRD-PARTY-NOTICES.txt \
    /app/

# Bundled upstream SSH host keys, baked at a stable path so operators can mount their own to add or rotate host
# keys without upgrading fogwall (point server.ssh.known-hosts-path here to use it).
COPY --from=builder \
    /workspace/fogwall-core/src/main/resources/ssh/known_hosts /etc/fogwall/known_hosts

# Create the conf directory; mount a fogwall-{profile}.yml here to override config.
# Example: -v ./docker/fogwall-local.yml:/app/conf/fogwall-local.yml:ro
# docker run -e FOGWALL_CONFIG_PROFILES=local -v ./docker/fogwall-local.yml:/app/conf/fogwall-local.yml:ro ...
RUN mkdir -p /app/conf

# Data directory for file-based databases (h2-file, sqlite), log output, and
# JGit home (used for lock files and system config). Owned by GID 0 with
# group-write so the image works under restricted security contexts that run
# containers as an arbitrary non-root UID.
RUN bash -c 'mkdir -p /app/{.data,logs,home} \
    && chown -R 1000:0 /app/{.data,logs,home} \
    && chmod g+rwX /app/{.data,logs,home}'

ENV HOME=/app/home

EXPOSE 8080
# SSH transport (server.ssh.enabled, default false) - declared for images that opt into it.
EXPOSE 2222

USER 1000

ENTRYPOINT ["/app/bin/fogwall-dashboard"]
