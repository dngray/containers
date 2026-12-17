# syntax=docker/dockerfile:1
# Build Traefik from upstream master (raises the version from the last commit
# SHA) so unreleased post-quantum ML-DSA support is available:
#   01c9b155cb1466530ff182cf025d0eb038e35175  ML-DSA ACME certificate resolvers
#   3ee26d0e83a00b24a654fafcfa02bacc26eda399  ML-DSA mutual TLS tests/docs
ARG GO_VERSION=1.27
ARG NODE_VERSION=26
ARG TRAEFIK_COMMIT=master

########################################
# Web UI build stage
########################################
FROM docker.io/node:${NODE_VERSION}-trixie AS webui

ARG TRAEFIK_COMMIT
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        git \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git init -q \
    && git remote add origin https://github.com/traefik/traefik.git \
    && git fetch -q --depth 1 origin "${TRAEFIK_COMMIT}" \
    && git checkout -q FETCH_HEAD

WORKDIR /src/webui
RUN npm i -g corepack@0.36.0 --ignore-scripts \
    && corepack enable \
    && yarn install \
    && yarn build

########################################
# Build stage
########################################
FROM docker.io/golang:${GO_VERSION}-trixie AS build

ARG TRAEFIK_COMMIT
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        git \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git init -q \
    && git remote add origin https://github.com/traefik/traefik.git \
    && git fetch -q --depth 1 origin "${TRAEFIK_COMMIT}" \
    && git checkout -q FETCH_HEAD

# Embed the Web UI static assets built above.
COPY --from=webui /src/webui/static ./webui/static

RUN set -eux; \
    VERSION="$(git rev-parse HEAD)"; \
    DATE="$(date -u '+%Y-%m-%d_%I:%M:%S%p')"; \
    echo "Building Traefik ${VERSION} (${DATE})"; \
    CGO_ENABLED=0 go build \
        -ldflags "-s -w \
            -X github.com/traefik/traefik/v3/pkg/version.Version=${VERSION} \
            -X github.com/traefik/traefik/v3/pkg/version.Codename=cheddar \
            -X github.com/traefik/traefik/v3/pkg/version.BuildDate=${DATE}" \
        -installsuffix nocgo \
        -o /traefik ./cmd/traefik

########################################
# Runtime stage
########################################
FROM gcr.io/distroless/static-debian13

COPY --from=build /traefik /
EXPOSE 8080 4430
USER nobody
ENTRYPOINT ["/traefik"]

########################################
# Upstream release download (commented out while building master)
########################################
# ARG TRAEFIK_VERSION=3.9.0
# ARG CHECKSUM=
# FROM alpine AS downloader
#
# ARG TRAEFIK_VERSION
# ARG CHECKSUM
#
# RUN wget --quiet -O /tmp/traefik.tar.gz https://github.com/traefik/traefik/releases/download/v${TRAEFIK_VERSION}/traefik_v${TRAEFIK_VERSION}_linux_amd64.tar.gz \
#  && CHECKSUM_STATE=$(echo -n $(echo "${CHECKSUM}  /tmp/traefik.tar.gz" | sha256sum -c) | tail -c 2) \
#  && if [ "${CHECKSUM_STATE}" != "OK" ]; then echo "Error: checksum does not match" && exit 1; fi \
#  && tar xzvf /tmp/traefik.tar.gz -C /usr/local/bin traefik \
#  && rm -f /tmp/traefik.tar.gz \
#  && chmod +x /usr/local/bin/traefik
