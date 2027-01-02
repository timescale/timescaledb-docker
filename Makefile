NAME=timescaledb
# Default is to timescaledev to avoid unexpected push to the main repo
# Set ORG to timescale in the caller
ORG=timescaledev
PG_VER=pg17
PG_VER_NUMBER=$(shell echo $(PG_VER) | cut -c3-)
PG_MAJOR_VERSION=$(shell echo $(PG_VER_NUMBER) | cut -d. -f1)
ALPINE_VERSION=3.24

# The base image for each PostgreSQL version, pinned by the digest of the
# multi-platform image index, so every platform of a build uses the same
# base. Renovate updates the digests. The tags must name Alpine
# $(ALPINE_VERSION). To move to a new Alpine release or add a PostgreSQL
# version, change them by hand.
POSTGRES_16_IMAGE=postgres:16-alpine3.24@sha256:42914b05f8e415ea80eb523e0e969468b03c9275dbe9de3fe7d465d2b0f3b7c9
POSTGRES_17_IMAGE=postgres:17-alpine3.24@sha256:b1a82bbd00d3a590fa07ae000cf6043af30b41589fe4d1bfc758239d5ea610d7
POSTGRES_18_IMAGE=postgres:18-alpine3.24@sha256:35e905948140421ac0f2eb620a4c387d3d9de12d20e6654f14917dbd2851e0df
POSTGRES_IMAGE=$(or $(POSTGRES_$(PG_VER_NUMBER)_IMAGE),$(error No pinned postgres image for $(PG_VER)))
$(if $(findstring alpine$(ALPINE_VERSION)@sha256:,$(POSTGRES_IMAGE)),,$(error $(POSTGRES_IMAGE) is not Alpine $(ALPINE_VERSION) pinned by digest))

TS_VERSION=main
# The commit to build. BuildKit keys the clone layer on the build args, so a
# moving branch must change the arg or the cache serves stale sources. CI
# resolves once per run and passes TS_COMMIT, so all platforms build the
# same commit. See scripts/resolve-ts-commit.sh for the matching rules.
TS_COMMIT=$(or $(shell ./scripts/resolve-ts-commit.sh '$(TS_VERSION)'),$(error Cannot resolve $(TS_VERSION) to a commit))
# version.config comes from the ref being built, so grep lets only a plain
# release version through.
PREV_TS_VERSION=$(or $(shell wget -qO- https://raw.githubusercontent.com/timescale/timescaledb/$(TS_COMMIT)/version.config | sed -nE 's/^(previous_version|update_from_version) *= *//p' | grep -Ex '[0-9]+\.[0-9]+\.[0-9]+'),$(error Cannot read a valid previous version from version.config))
PREV_TS_IMAGE=timescale/timescaledb:$(PREV_TS_VERSION)-pg$(PG_VER_NUMBER)$(PREV_EXTRA)
# manifest inspect checks the registry without a pull. The builder pulls the image.
PREV_IMAGE=$(shell if docker manifest inspect '$(PREV_TS_IMAGE)' >/dev/null 2>&1; then echo '$(PREV_TS_IMAGE)'; else echo '$(POSTGRES_IMAGE)'; fi)
# Beta releases should not be tagged as latest, so BETA is used to track.
BETA=1
PLATFORM=linux/386,linux/amd64,linux/arm/v6,linux/arm/v7,linux/arm64

TAG_VERSION=$(ORG)/$(NAME):$(TS_VERSION)-$(PG_VER)
TAG_LATEST=$(ORG)/$(NAME):latest-$(PG_VER)
TAG=-t $(TAG_VERSION) $(if $(BETA),,-t $(TAG_LATEST))
TAG_OSS=-t $(TAG_VERSION)-oss $(if $(BETA),,-t $(TAG_LATEST)-oss)

# Renovate updates each VERSION/COMMIT pair together, so keep them adjacent.
PGVECTOR_VERSION=v0.8.7
PGVECTOR_COMMIT=f37c13f68b57d2c3472b2214fbcff699d6d34876
TIMESCALEDB_TUNE_VERSION=v0.19.1
TIMESCALEDB_TUNE_COMMIT=8e9c58d5e48458ec459d59051e048b7e6ef4ffdc
TIMESCALEDB_PARALLEL_COPY_VERSION=v0.14.1
TIMESCALEDB_PARALLEL_COPY_COMMIT=2ea6d92131f94967df08d5e70c1c766719eb0287

COMMON_BUILD_ARGS= --build-arg TS_VERSION=$(TS_VERSION) \
		--build-arg TS_COMMIT='$(TS_COMMIT)' \
		--build-arg PREV_IMAGE='$(PREV_IMAGE)' \
		--build-arg PG_VERSION=$(PG_VER_NUMBER) \
		--build-arg PG_MAJOR_VERSION=$(PG_MAJOR_VERSION) \
		--build-arg ALPINE_VERSION=$(ALPINE_VERSION) \
		--build-arg POSTGRES_IMAGE='$(POSTGRES_IMAGE)' \
		--build-arg PGVECTOR_COMMIT=$(PGVECTOR_COMMIT) \
		--build-arg TIMESCALEDB_TUNE_COMMIT=$(TIMESCALEDB_TUNE_COMMIT) \
		--build-arg TIMESCALEDB_PARALLEL_COPY_COMMIT=$(TIMESCALEDB_PARALLEL_COPY_COMMIT)

default: image

.build_$(TS_VERSION)_$(PG_VER)_oss: Dockerfile
	docker build $(COMMON_BUILD_ARGS) --build-arg OSS_ONLY=" -DAPACHE_ONLY=1" $(TAG_OSS) .
	touch .build_$(TS_VERSION)_$(PG_VER)_oss

.build_$(TS_VERSION)_$(PG_VER): Dockerfile
	docker build $(COMMON_BUILD_ARGS) $(TAG) .
	touch .build_$(TS_VERSION)_$(PG_VER)

image: .build_$(TS_VERSION)_$(PG_VER)

oss: .build_$(TS_VERSION)_$(PG_VER)_oss

push: image
	docker push $(TAG_VERSION)
	if [ -z "$(BETA)" ]; then \
		docker push $(TAG_LATEST); \
	fi

push-oss: oss
	docker push $(TAG_VERSION)-oss
	if [ -z "$(BETA)" ]; then \
		docker push $(TAG_LATEST)-oss; \
	fi

# CI builds one platform per job, pushes it by digest and keeps the build
# metadata in $(DIGESTS_DIR). publish-manifest tags the digests of all
# platforms as one image. Both need a docker-container builder.
DIGESTS_DIR=digests

# BuildKit layer cache in the GitHub Actions cache. DOCKER_CACHE_SCOPE turns
# it on. The gha cache type needs the Actions runtime env, so CI only.
ifneq ($(DOCKER_CACHE_SCOPE),)
  DOCKER_CACHE=--cache-from type=gha,scope=$(DOCKER_CACHE_SCOPE) \
	--cache-to type=gha,mode=max,scope=$(DOCKER_CACHE_SCOPE)
endif

build-platform:
	mkdir -p $(DIGESTS_DIR)
	docker buildx build --platform $(PLATFORM) $(COMMON_BUILD_ARGS) $(OSS_BUILD_ARGS) $(DOCKER_CACHE) \
		--output type=image,name=$(ORG)/$(NAME),push-by-digest=true,name-canonical=true,push=true \
		--metadata-file $(DIGESTS_DIR)/$(subst /,-,$(PLATFORM)).json .

build-platform-oss: OSS_BUILD_ARGS=--build-arg OSS_ONLY=" -DAPACHE_ONLY=1"
build-platform-oss: build-platform

MANIFEST_TAGS=$(TAG)
publish-manifest:
	docker buildx imagetools create $(MANIFEST_TAGS) \
		$$(jq -r '"$(ORG)/$(NAME)@" + ."containerimage.digest"' $(DIGESTS_DIR)/*.json)

publish-manifest-oss: MANIFEST_TAGS=$(TAG_OSS)
publish-manifest-oss: publish-manifest

clean:
	rm -f *~ .build_*
	rm -rf $(DIGESTS_DIR)

.PHONY: default image push push-oss oss clean \
	build-platform build-platform-oss publish-manifest publish-manifest-oss
