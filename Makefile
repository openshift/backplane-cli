unexport GOFLAGS

GOOS?=linux
GOARCH?=amd64
GOENV=GOOS=${GOOS} GOARCH=${GOARCH} CGO_ENABLED=0 GOFLAGS=

# These tags make sure we can statically link and avoid shared dependencies
GO_BUILD_FLAGS :=-tags 'include_gcs include_oss containers_image_openpgp gssapi'
GO_BUILD_FLAGS_DARWIN :=-tags 'include_gcs include_oss containers_image_openpgp'
GO_BUILD_FLAGS_LINUX_CROSS :=-tags 'include_gcs include_oss containers_image_openpgp'

# Enforce Go version for the Go toolchains.
GO_VERSION=go1.26.4+auto

GOLANGCI_LINT_VERSION=v2.12.2
GORELEASER_VERSION=v2.15.3
GOVULNCHECK_VERSION=v1.1.4

TESTOPTS ?=

# Temporary lint cache
export GOLANGCI_LINT_CACHE=/tmp

UNAME_S := $(shell uname -s)


CONTAINER_ENGINE:=$(shell command -v podman 2>/dev/null || command -v docker 2>/dev/null)
DOCKER_PRESENT := $(shell basename $$(which docker) 2>/dev/null )
ifeq ($(DOCKER_PRESENT),docker)
	DOCKER_TO_INSTALL := docker.io
endif

PODMAN_PRESENT := $(shell basename $$(which podman) 2>/dev/null  )
ifeq ($(PODMAN_PRESENT),podman)
	DOCKER_TO_INSTALL := podman
endif

ifeq ($(HOST_OS),fedora)
	DOCKER_TO_INSTALL ?= podman
	PACKAGE_MANAGER := yum
endif

RUN_IN_CONTAINER_CMD:=$(CONTAINER_ENGINE) run --platform linux/amd64 --rm -v $(shell pwd):/app -w=/app backplane-cli-builder /bin/bash -c

OUTPUT_DIR :=_output
CROSS_BUILD_BINDIR :=$(OUTPUT_DIR)/bin

build: clean
	env -u GOTOOLCHAIN GOTOOLCHAIN=$(GO_VERSION) go build -o ocm-backplane ./cmd/ocm-backplane || exit 1

build-static: clean
	env -u GOTOOLCHAIN GOTOOLCHAIN=$(GO_VERSION) go build -a -installsuffix cgo -ldflags '-extldflags "-static"' -o ocm-backplane ./cmd/ocm-backplane || exit 1

install:
	GOTOOLCHAIN=$(GO_VERSION) go install ./cmd/ocm-backplane

clean:
	rm -f ocm-backplane

test-in-container: build-image
	$(RUN_IN_CONTAINER_CMD) "make test"

# Installed using instructions from: https://golangci-lint.run/usage/install/#linux-and-windows
getlint:
	@mkdir -p $(GOPATH)/bin
	@echo "Installing golangci-lint $(GOLANGCI_LINT_VERSION)..."
	curl -sSfL https://golangci-lint.run/install.sh | sh -s -- -b $(GOPATH)/bin $(GOLANGCI_LINT_VERSION)
.PHONY: lint
lint: getlint
	GOTOOLCHAIN=$(GO_VERSION) go mod download
	$(GOPATH)/bin/golangci-lint run --timeout 15m

ensure-goreleaser:
	@command -v goreleaser >/dev/null 2>&1 || go install github.com/goreleaser/goreleaser/v2@${GORELEASER_VERSION}

release: ensure-goreleaser
	GOTOOLCHAIN=$(GO_VERSION) goreleaser release --clean

release-with-note: ensure-goreleaser
	GOTOOLCHAIN=$(GO_VERSION) goreleaser release --clean --release-notes="$(NOTE)"

# Preferred way to cut a release: bump the VERSION file on a branch and open a PR.
# Once merged to main, GitHub Actions tags vX.Y.Z and publishes the release.
# See docs/release.md.
.PHONY: new-release
new-release:
	@if [ -z "$(RELEASE_VERSION)" ]; then \
		echo "Usage: make new-release RELEASE_VERSION=x.y.z (current: $$(cat VERSION))"; \
		exit 1; \
	fi
	@if ! echo "$(RELEASE_VERSION)" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]$$'; then \
		echo "RELEASE_VERSION must be MAJOR.MINOR.PATCH (e.g. 1.2.0), got '$(RELEASE_VERSION)'"; \
		exit 1; \
	fi
	@echo "$(RELEASE_VERSION)" > VERSION
	@echo "Updated VERSION -> $(RELEASE_VERSION)."
	@echo "Commit this on a branch and open a PR. Merging it tags v$(RELEASE_VERSION) and publishes the release."

test:
	env -u GOTOOLCHAIN GOTOOLCHAIN=$(GO_VERSION) go test -v $(TESTOPTS) ./...

.PHONY: coverage
coverage:
	hack/codecov.sh

cross-build-darwin-amd64:
	+@GOOS=darwin GOARCH=amd64 GOTOOLCHAIN=$(GO_VERSION) go build $(GO_BUILD_FLAGS_DARWIN) -o $(CROSS_BUILD_BINDIR)/ocm-backplane_darwin_amd64 ./cmd/ocm-backplane
.PHONY: cross-build-darwin-amd64

cross-build-linux-amd64:
	+@GOOS=linux GOARCH=amd64 GOTOOLCHAIN=$(GO_VERSION) go build $(GO_BUILD_FLAGS_LINUX_CROSS) -o $(CROSS_BUILD_BINDIR)/ocm-backplane_linux_amd64 ./cmd/ocm-backplane
.PHONY: cross-build-linux-amd64

cross-build: cross-build-darwin-amd64 cross-build-linux-amd64
.PHONY: cross-build

clean-cross-build:
	$(RM) -r '$(CROSS_BUILD_BINDIR)'
	if [ -d '$(OUTPUT_DIR)' ]; then rmdir --ignore-fail-on-non-empty '$(OUTPUT_DIR)'; fi
.PHONY: clean-cross-build

.PHONY: generate
generate:
	GOTOOLCHAIN=$(GO_VERSION) go generate ./...

.PHONY: build-image
build-image:
	$(CONTAINER_ENGINE) build --pull --platform linux/amd64 --build-arg GOLANGCI_LINT_VERSION=$(GOLANGCI_LINT_VERSION) -t backplane-cli-builder -f ./make.Dockerfile .

.PHONY: lint-in-container
lint-in-container: build-image
	$(RUN_IN_CONTAINER_CMD) "go mod download && make lint"

ensure-govulncheck:
	@ls $(GOPATH)/bin/govulncheck 1>/dev/null || go install golang.org/x/vuln/cmd/govulncheck@${GOVULNCHECK_VERSION}

scan: ensure-govulncheck
	@output=$$($(GOPATH)/bin/govulncheck ./... 2>&1); \
	echo "$$output"; \
	if echo "$$output" | grep -q "Vulnerability"; then \
		echo "Note: Detected vulnerabilities (non-blocking for now). Consider updating vulnerable Go packages to their fixed versions."; \
		exit 0; \
	fi

.PHONY: help
help:
	@echo
	@echo "================================================"
	@echo "           ocm-backplane Makefile Help           "
	@echo "================================================"
	@echo
	@echo "Targets:"
	@echo "  lint        Install/Run golangci-lint checks"
	@echo "  clean       Remove compiled binaries and build artifacts"
	@echo "  build       Compile project (set ARCH= for cross-compilation)"
	@echo "  install     Install binary system-wide (set ARCH= for architecture)"
	@echo "  test        Run unit tests"
	@echo "  cross-build Create multi-architecture binaries"
	@echo "  help        Show this help message"
	@echo
	@echo "Variables:"
	@echo "  ARCH        Target architecture (e.g., amd64, arm64 - sets GOARCH)"
	@echo "  GOOS        Target OS (default: linux)"
	@echo
	@echo "Examples:"
	@echo "  make build ARCH=arm64       # Cross-compile for ARM64"
	@echo "  make clean && make install  # Fresh install"
	@echo "  GOOS=darwin make build      # Build for macOS"
	@echo
