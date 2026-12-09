ARG PG_VERSION
ARG PREV_IMAGE
ARG TS_VERSION
ARG ALPINE_VERSION
############################
# Build tools binaries in separate image
############################

# Cross-compile on the build host. Both tools are pure Go, so a static
# binary works on every target platform without QEMU.
FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 AS tools

ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT
ARG TIMESCALEDB_TUNE_COMMIT
ARG TIMESCALEDB_PARALLEL_COPY_COMMIT
# Build each tool from a pinned commit. -mod=readonly makes the build use the
# dependencies recorded in that commit's go.sum.
RUN set -e \
    && echo "${TIMESCALEDB_TUNE_COMMIT}" | grep -Eqx '[0-9a-f]{40}' \
    && echo "${TIMESCALEDB_PARALLEL_COPY_COMMIT}" | grep -Eqx '[0-9a-f]{40}' \
    && apk add --no-cache git \
    && git clone https://github.com/timescale/timescaledb-tune.git /src/timescaledb-tune \
    && git -C /src/timescaledb-tune checkout --detach "${TIMESCALEDB_TUNE_COMMIT}" \
    && git clone https://github.com/timescale/timescaledb-parallel-copy.git /src/timescaledb-parallel-copy \
    && git -C /src/timescaledb-parallel-copy checkout --detach "${TIMESCALEDB_PARALLEL_COPY_COMMIT}" \
    && export CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} GOARM=${TARGETVARIANT#v} GOFLAGS=-mod=readonly \
    && mkdir -p /out \
    && cd /src/timescaledb-tune && go build -o /out/ ./cmd/timescaledb-tune \
    && cd /src/timescaledb-parallel-copy && go build -o /out/ ./cmd/timescaledb-parallel-copy

############################
# Fetch the sources on the build host. git under QEMU fails intermittently
# with "cannot pread pack file: Bad address".
############################
ARG ALPINE_VERSION
FROM --platform=$BUILDPLATFORM alpine:${ALPINE_VERSION} AS pgvector-src
ARG PGVECTOR_COMMIT
RUN set -e \
    && echo "${PGVECTOR_COMMIT}" | grep -Eqx '[0-9a-f]{40}' \
    && apk add --no-cache git \
    && git clone https://github.com/pgvector/pgvector.git /build/pgvector \
    && cd /build/pgvector && git checkout --detach "${PGVECTOR_COMMIT}"

ARG ALPINE_VERSION
FROM --platform=$BUILDPLATFORM alpine:${ALPINE_VERSION} AS timescaledb-src
ARG TS_COMMIT
RUN set -e \
    && echo "${TS_COMMIT}" | grep -Eqx '[0-9a-f]{40}' \
    && apk add --no-cache git \
    && git clone https://github.com/timescale/timescaledb /build/timescaledb \
    && cd /build/timescaledb && git checkout --detach "${TS_COMMIT}"

############################
# Grab old versions from previous version
############################
ARG PG_VERSION
ARG PREV_IMAGE=postgres:${PG_VERSION}-alpine
FROM ${PREV_IMAGE} AS oldversions

# Remove mock files
RUN rm -f $(pg_config --sharedir)/extension/timescaledb*mock*.sql

############################
# Now build image and copy in tools
############################
ARG PG_VERSION
ARG ALPINE_VERSION
FROM postgres:${PG_VERSION}-alpine${ALPINE_VERSION}
ARG OSS_ONLY

LABEL maintainer="Timescale https://www.timescale.com"


ARG PG_VERSION
ARG PG_MAJOR_VERSION
ARG ALPINE_VERSION
RUN set -ex; \
    echo "https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VERSION}/community/" >> /etc/apk/repositories; \
    apk update; \
    if [ "$PG_MAJOR_VERSION" -ge 16 ] && [ "$PG_MAJOR_VERSION" -lt 18 ] ; then \
        apk add --no-cache postgresql${PG_VERSION}-plpython3; \
    fi

ARG PG_VERSION
ARG PG_MAJOR_VERSION
RUN --mount=type=bind,from=pgvector-src,source=/build/pgvector,target=/build/pgvector,rw \
    set -ex; \
    LLVM_VERSION="$(sed -n 's/^CLANG = clang-\([0-9]*\)$/\1/p' "$(dirname "$(pg_config --pgxs)")/../Makefile.global")"; \
    test -n "$LLVM_VERSION"; \
    apk update; \
    apk add --no-cache --virtual .vector-deps \
        postgresql${PG_VERSION}-dev \
        build-base \
        clang${LLVM_VERSION} \
        llvm${LLVM_VERSION}-dev \
        llvm${LLVM_VERSION}; \
    cd /build/pgvector; \
    make -j"$(nproc)" OPTFLAGS=""; \
    make install; \
    apk del .vector-deps

COPY docker-entrypoint-initdb.d/* /docker-entrypoint-initdb.d/
COPY --from=tools /out/* /usr/local/bin/
COPY --from=oldversions /usr/local/lib/postgresql/timescaledb-*.so /usr/local/lib/postgresql/
COPY --from=oldversions /usr/local/share/postgresql/extension/timescaledb--*.sql /usr/local/share/postgresql/extension/

ARG TS_VERSION
ARG TS_COMMIT
LABEL com.timescale.timescaledb.version="${TS_VERSION}" \
      com.timescale.timescaledb.commit="${TS_COMMIT}"
# cmake reads the commit and the previous versions with git, so git stays.
RUN --mount=type=bind,from=timescaledb-src,source=/build/timescaledb,target=/build/timescaledb,rw \
    set -ex \
    && apk add --no-cache --virtual .fetch-deps \
                ca-certificates \
                git \
                openssl \
                openssl-dev \
                tar \
    \
    && apk add --no-cache --virtual .build-deps \
                coreutils \
                dpkg-dev dpkg \
                icu-dev \
                gcc \
                libc-dev \
                make \
                cmake \
                util-linux-dev \
    \
    # Build current version \
    && cd /build/timescaledb && rm -fr build \
    && ./bootstrap -DCMAKE_BUILD_TYPE=RelWithDebInfo -DREGRESS_CHECKS=OFF -DTAP_CHECKS=OFF -DGENERATE_DOWNGRADE_SCRIPT=ON -DWARNINGS_AS_ERRORS=OFF -DPROJECT_INSTALL_METHOD="docker"${OSS_ONLY} \
    && cd build && make -j"$(nproc)" install \
    && cd ~ \
    \
    && if [ "${OSS_ONLY}" != "" ]; then rm -f $(pg_config --pkglibdir)/timescaledb-tsl-*.so; fi \
    && apk del .fetch-deps .build-deps \
    && sed -r -i "s/[#]*\s*(shared_preload_libraries)\s*=\s*'(.*)'/\1 = 'timescaledb,\2'/;s/,'/'/" /usr/local/share/postgresql/postgresql.conf.sample
