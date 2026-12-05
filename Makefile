# SoCcentric WebConfig — top-level Makefile.
#
# Per SoCcentric global CLAUDE.md §12, the repo-root Makefile is the single
# entry point for build/test/lint, wrapping the underlying tool (cargo). The
# git workflows (§9 step 6) run `make build && make test && make lint`.
#
# Targets:
#   make toolchain  — install rustup + the exact pinned toolchain (one-time
#                     host setup; see rust-toolchain.toml)
#   make build      — compile the workspace natively on the host (debug)
#   make release    — optimized release build on the host (spec profile)
#   make cross      — release cross-compile for aarch64 + armv7 (device targets)
#   make test       — engine + HTTP integration tests (fake sysroot, no HW)
#   make lint       — clippy + rustfmt --check
#   make fmt        — format in place
#   make vendor     — (re)generate the vendored offline crate sources
#   make run        — run the daemon against the real host (live /proc, real
#                     backends); persistent state in ./data (dev)
#   make run-mock   — run against a tempdir fake sysroot (mock backends, no HW)
#   make stop       — stop the process listening on the WebConfig TCP port
#   make clean      — remove target/

# Install rustup (if missing) plus the exact pinned toolchain, components,
# and cross targets declared in rust-toolchain.toml (spec §6 host/CI parity).
# Idempotent — safe to re-run. Needs network access to static.rust-lang.org /
# sh.rustup.rs; not usable in network-restricted sandboxes.
.DEFAULT_GOAL := help

toolchain: ## Install rustup + the exact pinned toolchain (one-time host setup)
	@set -e; \
	export PATH="$$HOME/.cargo/bin:$$PATH"; \
	if ! command -v rustup >/dev/null 2>&1; then \
		echo "==> rustup not found; installing"; \
		curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
			| sh -s -- -y --default-toolchain none --profile minimal; \
	fi; \
	echo "==> installing toolchain $(RUST_CHANNEL) (rustfmt, clippy)"; \
	rustup toolchain install $(RUST_CHANNEL) --profile minimal \
		--component rustfmt --component clippy; \
	echo "==> adding cross targets: $(TARGETS)"; \
	rustup target add --toolchain $(RUST_CHANNEL) $(TARGETS); \
	echo "==> ready: $$(rustup run $(RUST_CHANNEL) rustc --version)"

# Prefer the standard rustup installation even when the caller's shell has not
# sourced ~/.cargo/env; an explicit CARGO override still takes precedence.
# Default build path is Docker: docker/rust-build.Dockerfile (official Rust
# image at the pinned channel + protoc) ships cargo, rustfmt, clippy, a linker, so a stock host needs
# only make + Docker (no sudo). BUILD_IN_DOCKER=0 uses the host toolchain.
# RUSTUP_TOOLCHAIN stops rustup from installing the file's extra cross targets
# into the image's read-only toolchain; `make cross`, `run` and
# `run-mock` always use the host toolchain (they need real host access).
BUILD_IN_DOCKER ?= 1
RUST_IMAGE ?= acadia-configuration-build:$(RUST_CHANNEL)
DOCKER_TTY := $(shell [ -t 0 ] && echo -t)
DOCKER_CARGO = docker run --rm -i $(DOCKER_TTY) -u $(shell id -u):$(shell id -g) \
	-e HOME=/tmp -e CARGO_HOME=/workspace/target/.cargo-home -e RUSTUP_TOOLCHAIN=$(RUST_CHANNEL) \
	-e WEBCONFIG_PORT -v $(CURDIR):/workspace -w /workspace $(RUST_IMAGE) cargo
HOST_CARGO := $(if $(wildcard $(HOME)/.cargo/bin/cargo),$(HOME)/.cargo/bin/cargo,cargo)
CARGO ?= $(if $(filter 1,$(BUILD_IN_DOCKER)),$(DOCKER_CARGO),$(HOST_CARGO))
WEBCONFIG_PORT ?= 8443
export WEBCONFIG_PORT
TARGETS := x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu armv7-unknown-linux-gnueabihf
# Pinned channel, read straight from rust-toolchain.toml so this target can't
# drift from the pin.
RUST_CHANNEL := $(shell grep -m1 '^channel' rust-toolchain.toml | sed -E 's/.*"([^"]*)".*/\1/')

.PHONY: help build release cross test lint fmt vendor release-artifacts run run-mock stop clean check toolchain

# Bare `make` prints help rather than building, so a stray invocation never
# kicks off a network install or a build by surprise.


test: ## Engine + HTTP integration tests (fake sysroot, no hardware)
	$(CARGO) test --workspace --all-targets

test-image: ## Image-level boot integration tests (webconfigd under systemd; requires a booted image)
	@if command -v bats >/dev/null 2>&1; then \
		bats meta-webconfig/recipes-core/webconfig/tests; \
	else \
		echo "bats not installed — image-level tests skipped (target-required)"; \
	fi

# CFG-034: the layer location is overridable so CI can check meta-acadia out
# next to this repo (it is its own repository, not part of Acadia-OS's tree).
META_ACADIA_DIR ?= ../Acadia-OS/meta/meta-acadia

lint-image-wiring: ## Static check that the OS image installs webconfig packages (task 26/27)
	@test -f $(META_ACADIA_DIR)/recipes-core/images/acadia-image.bb || \
		{ echo "ERROR: $(META_ACADIA_DIR)/recipes-core/images/acadia-image.bb not found (set META_ACADIA_DIR)"; exit 1; }
	@fail=0; \
	for p in webconfigd webconfig-static webconfig-schemas webconfig-manifest; do \
		if grep -q "IMAGE_INSTALL:append.*$$p" $(META_ACADIA_DIR)/recipes-core/images/acadia-image.bb 2>/dev/null; then \
			echo "  OK: $$p referenced in acadia-image.bb"; \
		else \
			echo "  FAIL: $$p not referenced in Acadia-OS acadia-image.bb"; fail=1; \
		fi; \
	done; \
	[ "$$fail" -eq 0 ] || { echo "ERROR: webconfig packages missing from OS image recipe"; exit 1; }

lint-checksums: ## Fail if any placeholder/invalid release checksum remains in the recipes (task 28)
	@fail=0; \
	echo "Checking release checksums in meta-webconfig recipes..."; \
	if grep -rn 'TODO_REPLACE_WITH_RELEASED_TARBALL_SHA256' meta-webconfig/recipes-*; then \
		echo "  FAIL: placeholder checksum present"; fail=1; \
	else \
		echo "  OK: no placeholder checksum present"; \
	fi; \
	for f in meta-webconfig/recipes-core/webconfig/webconfigd.bb; do \
		[ -f "$$f" ] || continue; \
		for var in src vendor; do \
			sha=$$(grep -oE "SRC_URI\[$$var\.sha256sum\] = \"[0-9a-f]{64}\"" "$$f" | grep -oE '[0-9a-f]{64}'); \
			if [ -z "$$sha" ]; then \
				echo "  FAIL: $$f missing a valid 64-hex $$var checksum"; fail=1; \
			else \
				echo "  OK: $$var checksum = $$sha"; \
			fi; \
		done; \
		if [ -f dist/vendor.tar.gz ]; then \
			want=$$(sha256sum dist/vendor.tar.gz | awk '{print $$1}'); \
			have=$$(grep -oE "SRC_URI\[vendor\.sha256sum\] = \"[0-9a-f]{64}\"" "$$f" | grep -oE '[0-9a-f]{64}'); \
			if [ "$$want" != "$$have" ]; then \
				echo "  FAIL: vendor checksum drift - recipe has $$have, dist/ has $$want"; \
				echo "        run: make vendor && make release-artifacts, then paste the checksums into the recipe"; \
				fail=1; \
			else \
				echo "  OK: vendor checksum matches dist/vendor.tar.gz"; \
			fi; \
		fi; \
		src_tar=$$(ls dist/webconfigd-*.tar.gz 2>/dev/null | head -1); \
		if [ -n "$$src_tar" ]; then \
			want=$$(sha256sum "$$src_tar" | awk '{print $$1}'); \
			have=$$(grep -oE "SRC_URI\[src\.sha256sum\] = \"[0-9a-f]{64}\"" "$$f" | grep -oE '[0-9a-f]{64}'); \
			if [ "$$want" != "$$have" ]; then \
				echo "  FAIL: src checksum drift - recipe has $$have, $$src_tar has $$want"; \
				fail=1; \
			else \
				echo "  OK: src checksum matches $$src_tar"; \
			fi; \
		fi; \
	done; \
	[ "$$fail" -eq 0 ] || { echo "ERROR: release checksum gate failed (task 28)"; exit 1; }
lint: ## clippy -D warnings + rustfmt --check
	$(CARGO) clippy --workspace --all-targets -- -D warnings
	$(CARGO) fmt --all -- --check

lint-toolchain: ## Assert one pinned Rust toolchain across rust-toolchain.toml and GitLab (task 30)
	@set -e; \
	echo "Checking Rust toolchain consistency..."; \
	PINNED=$$(sed -n 's/^channel = "\([0-9.]*\)"/\1/p' rust-toolchain.toml | head -1); \
	[ -n "$$PINNED" ] || { echo "FAIL: no channel in rust-toolchain.toml"; exit 1; }; \
	echo "  pinned channel: $$PINNED"; \
	if ! grep -q "rust:$$PINNED" .gitlab-ci.yml; then \
		echo "FAIL: GitLab CI does not pin rust:$$PINNED"; exit 1; \
	fi; \
	actual=$$(rustc --version | awk '{print $$2}'); \
	if [ "$$actual" != "$$PINNED" ]; then \
		echo "WARN: local rustc is $$actual, pinned is $$PINNED"; \
	fi; \
	echo "  OK: one pinned toolchain $$PINNED everywhere"

fmt: ## Format the workspace in place
	$(CARGO) fmt --all

# Regenerate vendored sources for offline builds (spec §2). Run after any
# dependency change; commit the result.
vendor: ## Regenerate the vendored offline crate tarball
	$(CARGO) vendor --versioned-dirs vendor

# Package the release artifacts webconfigd.bb fetches (source + vendor
# tarballs) and print their real SHA-256 checksums (Checkpoint 3.2). Requires
# `make vendor` to have been run at least once.
release-artifacts: ## Package release tarballs + compute real checksums for webconfigd.bb
	@./tools/release-artifacts.sh

# Dev run against the REAL host sysroot (spec §6): no WEBCONFIG_SYSROOT is
# set, so resolve_sysroot() uses "/" and is_real_root() is true — the daemon
# reads live /proc + /sys and uses the real systemd/update backends (mock
# backends are only selected for a tempdir fake sysroot). State (config.db,
# cert.pem, key.pem) is redirected to a persistent, gitignored ./data so the
# first-boot admin and config survive restarts, mirroring a device's /data
# partition. Wipe ./data to reset to first-boot. For the no-hardware mock
# mode, use `make run-mock`.
run: ## Run the daemon against the real host (live /proc, real backends)
	@mkdir -p data; \
	WEBCONFIG_DATA_DIR="$$(pwd)/data" \
	RUST_LOG=info \
	$(HOST_CARGO) run -p webconfigd -- --

# Mock mode: run against a tempdir fake sysroot so no hardware is required and
# no host side effects occur (spec §6). Vitals read as zeros; backends are
# mocks. The tempdir is wiped by the OS on reboot; state does not persist.
run-mock: ## Run against a tempdir fake sysroot (mock backends, no hardware)
	WEBCONFIG_SYSROOT=$$(mktemp -d) \
	WEBCONFIG_DATA_DIR=$$WEBCONFIG_SYSROOT/data \
	RUST_LOG=info \
	$(HOST_CARGO) run -p webconfigd -- --

# Stop the process holding the default daemon port, or an overridden
# WEBCONFIG_PORT. A clear port is already in the desired state.
stop: ## Stop the process listening on WEBCONFIG_PORT (default: 8443)
	@case "$$WEBCONFIG_PORT" in \
		[1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) ;; \
		*) echo "WEBCONFIG_PORT must be an integer between 1 and 65535" >&2; exit 2 ;; \
	esac; \
	if [ "$$WEBCONFIG_PORT" -lt 1 ] || [ "$$WEBCONFIG_PORT" -gt 65535 ]; then \
		echo "WEBCONFIG_PORT must be an integer between 1 and 65535" >&2; exit 2; \
	fi; \
	fuser "$$WEBCONFIG_PORT/tcp" >/dev/null 2>&1; status=$$?; \
	if [ $$status -eq 0 ]; then \
		fuser -k -TERM "$$WEBCONFIG_PORT/tcp" >/dev/null || exit $$?; \
		for attempt in 1 2 3 4 5; do \
			if ! fuser "$$WEBCONFIG_PORT/tcp" >/dev/null 2>&1; then \
				echo "Stopped process listening on port $$WEBCONFIG_PORT"; exit 0; \
			fi; \
			sleep 1; \
		done; \
		echo "Port $$WEBCONFIG_PORT is still in use after SIGTERM" >&2; exit 1; \
	fi; \
	if [ $$status -eq 1 ]; then \
		echo "No process is listening on port $$WEBCONFIG_PORT"; \
	else \
		echo "Unable to inspect port $$WEBCONFIG_PORT" >&2; exit $$status; \
	fi

clean: ## Remove target/
	$(CARGO) clean

# ── Native builds ─────────────────────────────────────────────────────────────
# The daemon builds natively with the pinned toolchain: plain cargo on the host
# and, for the device targets, a true cross-compile against the GNU cross
# toolchains (linkers are wired up in .cargo/config.toml; the rustup targets
# are installed by `make toolchain`). Deployment is the meta-webconfig Yocto
# layer — the image builds webconfigd from the release tarballs itself.

build: ## Compile the workspace natively on the host (debug)
	$(CARGO) build --workspace

release: ## Optimized release build on the host (spec profile)
	$(CARGO) build --workspace --release

CROSS_TARGETS := aarch64-unknown-linux-gnu armv7-unknown-linux-gnueabihf

cross: ## Release cross-compile for the device targets (aarch64, armv7)
	@set -e; \
	for t in $(CROSS_TARGETS); do \
		echo "==> cargo build --workspace --release --target $$t"; \
		$(HOST_CARGO) build --workspace --release --target $$t; \
		echo "==> $$t: target/$$t/release/webconfigd"; \
	done

# Convenience alias: full validation gate (§9 step 6).
check: build test lint ## Full validation gate: build && test && lint

# ── Fleet-standard aliases ────────────────────────────────────────────────────
# Same verbs mean the same thing in every repo; these forward to this
# repo's own targets rather than duplicating their recipes.
.PHONY: format
format: fmt ## Alias for fmt

# ── Help ──────────────────────────────────────────────────────────────────────
# Targets are self-documenting: text after `## ` on a target line is picked up
# by `make help` automatically, so the listing can never drift from the rules.
.PHONY: help
version: ## Print the project version (CONV-004)
	@sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1

help: ## Show this help
	@printf '\n  \033[1m%s\033[0m\n' 'Acadia-Configuration'
	@printf '  Usage: make <target> [VAR=value ...]\n'
	@printf '\n'
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z0-9_.\/-]+:.*?## / { printf "    \033[36m%-24s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@printf '\n'

# Host prerequisites. Never uses sudo: Docker must already be installed and
# the current user must be in the docker group. Everything else (buildx,
# emulation, toolchains) is fetched through Docker into $$HOME.
.PHONY: setup docker-install
setup: docker-install ## Prepare host: Docker access, buildx, emulation (no sudo)
	@docker buildx version >/dev/null 2>&1 || { \
		echo "Installing docker buildx plugin into $$HOME/.docker/cli-plugins..."; \
		mkdir -p "$$HOME/.docker/cli-plugins" && \
		c=$$(docker create docker/buildx-bin /buildx) && \
		docker cp "$$c:/buildx" "$$HOME/.docker/cli-plugins/docker-buildx" && \
		docker rm "$$c" >/dev/null; }
	@echo "Host is ready."

docker-install: ## Verify Docker is installed and usable without sudo
	@command -v docker >/dev/null 2>&1 || { echo "ERROR: Docker is not installed. Ask an admin to install it and add $$(id -un) to the docker group."; exit 1; }
	@docker info >/dev/null 2>&1 || { echo "ERROR: cannot reach the Docker daemon as $$(id -un). Add this user to the docker group."; exit 1; }

# Cargo targets need the build container first when building in Docker.
.PHONY: rust-image
ifeq ($(BUILD_IN_DOCKER),1)
build release test lint fmt vendor check: rust-image
endif
rust-image: docker-install ## Build the cargo build container (once per pinned channel)
	@docker image inspect $(RUST_IMAGE) >/dev/null 2>&1 || \
		docker build --build-arg RUST_VERSION=$(RUST_CHANNEL) -t $(RUST_IMAGE) -f docker/rust-build.Dockerfile docker
