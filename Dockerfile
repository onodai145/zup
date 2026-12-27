# zup container image. See docs/superpowers/specs/2026-12-18-zup-docker-design.md section 5.

ARG ZIG_VERSION=0.17.1
# The base image is pinned by digest (the multi-architecture index, so amd64 and arm64 both resolve).
# To update: docker pull debian:bookworm-slim prints "Digest: sha256:..." (the index digest); put it here, then run
# scripts/docker-smoke.sh. apt still installs the current packages of the release at build time.
ARG DEBIAN_IMAGE=debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

FROM ${DEBIAN_IMAGE} AS build
ARG ZIG_VERSION
ARG TARGETARCH
# Official checksums from https://ziglang.org/download/index.json (0.17.1).
ARG ZIG_SHA256_AMD64=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ARG ZIG_SHA256_ARM64=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils libmariadb-dev libcurl4-openssl-dev libjpeg-dev libpng-dev libgif-dev \
 && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "${TARGETARCH:-amd64}" in \
      amd64) zarch=x86_64;  sha="$ZIG_SHA256_AMD64" ;; \
      arm64) zarch=aarch64; sha="$ZIG_SHA256_ARM64" ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/zig-${zarch}-linux-${ZIG_VERSION}.tar.xz"; \
    echo "${sha}  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir /opt/zig; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    rm /tmp/zig.tar.xz
WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
# Debian puts curl/curl.h and jconfig.h under the multiarch directory, which Zig's translate-c does not search by itself.
# -Dcpu=baseline: without it Zig compiles for the CPU of the build machine, and the image dies with SIGILL on an older
# one (scripts/docker-cpu-check.sh catches that).
RUN set -eu; \
    case "${TARGETARCH:-amd64}" in \
      amd64) triplet=x86_64-linux-gnu ;; \
      arm64) triplet=aarch64-linux-gnu ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    /opt/zig/zig build --release=safe -Dcpu=baseline -Dcurl-include="/usr/include/${triplet}" -Dimage-include="/usr/include/${triplet}"

FROM ${DEBIAN_IMAGE}
RUN apt-get update \
 && apt-get install -y --no-install-recommends libmariadb3 libcurl4 libjpeg62-turbo libpng16-16 libgif7 ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/zig-out/bin/zup /usr/local/bin/zup
# The notices of the code built into the binary.
COPY THIRD_PARTY_LICENSES /usr/share/doc/zup/THIRD_PARTY_LICENSES
# No .env is read from "/" and nothing is written here: configure with environment variables.
WORKDIR /
USER 65534:65534
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/zup"]
