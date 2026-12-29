# syntax=docker/dockerfile:1
#
# Hardened Wolfi-based build for lago-api, and the only one. Every
# downstream build — staging, production and the OSS release — targets
# this file. The Debian-based `Dockerfile.legacy` it replaced is gone.
#
# Consumes two apko-built bases from https://github.com/getlago/lago-packages.
# Both are public, multi-arch and cosign-signed, so building this file needs no
# registry credentials:
#   - ghcr.io/getlago/lago-api-build          — ruby-4-dev, rust, build-base, node
#   - ghcr.io/getlago/lago-api-base           — ruby-4, jemalloc, libpq, pdfcpu, git
#
# The bases carry no shell history, no apt, no distro cruft; every package
# has an SBOM and is signed. This Dockerfile just bundles gems and copies code.

# BASE PIN: `:<YYYYMMDD>-r<run>@sha256:<index digest>`, an immutable
# lago-packages publish. Docker builds from the digest, so a build is
# reproducible. Renovate (getlago/lago-packages renovate/lago-bases) moves tag
# and digest together when a newer base is published; the base refresh
# rebuilds deployed tags with a newer RUNTIME_IMAGE in between.
ARG BUILD_IMAGE=ghcr.io/getlago/lago-api-build:20261216-r3707@sha256:a41a279fbb221326b49692774f975c6d5fdbf10027dc7ace32269873aebbfd39
ARG RUNTIME_IMAGE=ghcr.io/getlago/lago-api-base:20261216-r3706@sha256:45e92144a0d6ec2961c0b6ef7339ab7dc0c499762d45988f54051b557432499f

FROM ${BUILD_IMAGE} AS build

ARG BUNDLE_WITH
ARG BUNDLER_VERSION=4.0.19

USER root
WORKDIR /app

ENV BUNDLE_WITH=${BUNDLE_WITH:-}
ENV BUNDLE_WITHOUT="development test"
ENV BUNDLE_PATH=/usr/local/bundle
ENV GEM_HOME=/usr/local/bundle
ENV PATH=/usr/local/bundle/bin:${PATH}

COPY Gemfile Gemfile.lock ./

RUN gem install bundler --no-document -v "${BUNDLER_VERSION}"

RUN --mount=type=secret,id=BUNDLE_GEMS__CONTRIBSYS__COM,env=BUNDLE_GEMS__CONTRIBSYS__COM \
    bundle config set --local build.nokogiri --use-system-libraries && \
    bundle install --jobs=3 --retry=3

# Some gems ship their own dev Gemfile.lock. Ruby never reads it, but
# scanners report every gem it lists as installed.
RUN find /usr/local/bundle -path '*/gems/*' \( -name Gemfile.lock -o -name gems.locked \) -type f -delete

FROM ${RUNTIME_IMAGE}

ARG BUNDLE_WITH
ARG SEGMENT_WRITE_KEY
ARG GOCARDLESS_CLIENT_ID
ARG GOCARDLESS_CLIENT_SECRET

ENV SEGMENT_WRITE_KEY=${SEGMENT_WRITE_KEY}
ENV GOCARDLESS_CLIENT_ID=${GOCARDLESS_CLIENT_ID}
ENV GOCARDLESS_CLIENT_SECRET=${GOCARDLESS_CLIENT_SECRET}

ENV BUNDLE_WITH=${BUNDLE_WITH:-}
ENV BUNDLE_WITHOUT="development test"
ENV BUNDLE_PATH=/usr/local/bundle
ENV GEM_HOME=/usr/local/bundle
ENV PATH=/usr/local/bundle/bin:${PATH}

WORKDIR /app

COPY --from=build --chown=nonroot:nonroot /usr/local/bundle /usr/local/bundle
COPY --chown=nonroot:nonroot . .

USER nonroot

# Explicitly empty, and load-bearing. The runtime base used to set an
# ENTRYPOINT of its own; anything inherited here would turn the `command:` of
# every docker-compose service and the `command` of every k8s container into a
# mere argument of that entrypoint, which start.sh ignores. That is how
# v1.54.0 shipped an image where `migrate` silently booted Puma. The base no
# longer sets one, and this line keeps the contract true regardless of which
# revision of the floating `:latest` base this is built against.
# `ci/docker-boot-contract.sh` asserts it.
ENTRYPOINT []

CMD ["/app/scripts/start.sh"]
