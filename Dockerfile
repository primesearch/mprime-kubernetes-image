# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# Where mprime comes from, per CPU architecture.
#
# Each *_SOURCE is an http(s) URL, or the path of a .tar.gz inside the build
# context (e.g. an experimental build). The tarball must unpack to a directory
# containing the `mprime` binary. Each *_SHA256 is checked if non-empty. If you
# override a source, set its SHA256 as well (empty skips the check).
#
# The three MPRIME_MAJOR/VERSION/BUILD values and MPRIME_SHA256_AMD64 below are bumped together by
# scripts/update-mprime.sh (the daily update workflow). Only amd64 has an official build. For other architectures (e.g. the generic C
# implementation) pass MPRIME_SOURCE_<ARCH> and build with --platform. To add an
# architecture, copy the arm64 stage and the matching case below.
# ---------------------------------------------------------------------------
ARG TARGETARCH
ARG MPRIME_MAJOR=31
ARG MPRIME_VERSION=31.07
ARG MPRIME_BUILD=p95v3107b02

FROM scratch AS src-amd64
ARG MPRIME_MAJOR
ARG MPRIME_VERSION
ARG MPRIME_BUILD
ARG MPRIME_SOURCE_AMD64=https://www.mersenne.org/download/software/v${MPRIME_MAJOR}/${MPRIME_VERSION}/${MPRIME_BUILD}.linux64.tar.gz
# hadolint ignore=DL3020
ADD --unpack=false ${MPRIME_SOURCE_AMD64} /mprime.tar.gz

FROM scratch AS src-arm64
ARG MPRIME_SOURCE_ARM64
# hadolint ignore=DL3020
ADD --unpack=false ${MPRIME_SOURCE_ARM64} /mprime.tar.gz

# hadolint ignore=DL3006
FROM src-${TARGETARCH} AS src

# ---------------------------------------------------------------------------
FROM debian:trixie-slim

ARG TARGETARCH
ARG MPRIME_SHA256_AMD64=d275ffa06e826bc84aa6f97f7bd3cd342794b80c0b4f9a73022da85a0b35f3b1
ARG MPRIME_SHA256_ARM64=
ARG MPRIME_SOURCE_ARM64

# Optimization. See: https://blog.packagecloud.io/eng/2017/02/21/set-environment-variable-save-thousands-of-system-calls/
ENV TZ=:/etc/localtime

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# mprime is installed in /opt/mprime (read-only at runtime); its working
# directory (/mnt/mprime) is expected to be a mounted volume.
# hadolint ignore=DL3008
RUN DEBIAN_FRONTEND=noninteractive apt-get update \
    && apt-get -y install --no-install-recommends ca-certificates libgmp10 libcurl4t64 libhwloc15 \
    && apt-get clean && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 1000 mprime \
    && useradd --home-dir /mnt/mprime --shell /bin/sh --uid 1000 --gid 1000 mprime \
    && mkdir -p /opt/mprime /mnt/mprime \
    && chown -R mprime:mprime /mnt/mprime

RUN --mount=from=src,source=/mprime.tar.gz,target=/tmp/mprime.tar.gz \
    case "${TARGETARCH}" in \
        amd64) expected="${MPRIME_SHA256_AMD64}" ;; \
        arm64) test -n "${MPRIME_SOURCE_ARM64}" || { echo "no official arm64 build: set MPRIME_SOURCE_ARM64 (and MPRIME_SHA256_ARM64)" >&2; exit 1; }; \
               expected="${MPRIME_SHA256_ARM64}" ;; \
        *) echo "unsupported architecture ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && if [ -n "${expected}" ]; then echo "${expected}  /tmp/mprime.tar.gz" | sha256sum -c -; fi \
    && test -f /tmp/mprime.tar.gz \
    && tar xzf /tmp/mprime.tar.gz -C /opt/mprime \
    && test -x /opt/mprime/mprime

COPY --chmod=0755 entrypoint.sh autoconfig.sh /usr/local/bin/

USER 1000:1000
WORKDIR /mnt/mprime
VOLUME /mnt/mprime

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
