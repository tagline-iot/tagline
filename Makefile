OUTPUT_BASE := $(CURDIR)/output
DL_DIR ?= $(CURDIR)/dl
CCACHE_DIR ?= $(CURDIR)/.zig-cache
DL_DIR_ABS := $(abspath $(DL_DIR))
CCACHE_DIR_ABS := $(abspath $(CCACHE_DIR))

TAGLINE_DIR := $(CURDIR)
TAGLINE_SRC_DIR := $(CURDIR)/src
TAGLINE_HTTP_PORT ?= 9080
TAGLINE_API_ORIGIN ?= http://127.0.0.1:$(TAGLINE_HTTP_PORT)
TAGLINE_TEST_FILTER ?=
TAGLINE_ADMIN_USER ?= admin
TAGLINE_ADMIN_PASS ?= admin

TAGLINE_UI_DIR := $(CURDIR)/ui
TAGLINE_UI_DIST_DIR := $(TAGLINE_UI_DIR)

# build.zig lives here; the Zig sources live in src/ (passed via -Dsrc-dir).
ZIG_BUILD = env \
	ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
	ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
	zig build -Dsrc-dir=$(TAGLINE_SRC_DIR)/
# Keep verification builds isolated from stale default Zig linker caches.

.PHONY: clean cleanup ci tagline-ui-build tagline-host-check-deps tagline-host-build tagline-host-run tagline-host-test tagline-host-ci tagline-host-outbox-bench tagline-host-watch

cleanup:
	@rm -rf \
		"$(CURDIR)/.zig-cache" \
		"$(CURDIR)"/.zig-* \
		"$(CURDIR)/zig-out" \
		"$(CURDIR)/zig-pkg" \
		"$(CURDIR)/ui/node_modules" \
		"$(CURDIR)/output"

clean: cleanup

tagline-host-check-deps:
	@if ! command -v zig >/dev/null 2>&1; then \
		echo "'zig' is required for LoRaWAN host builds but is not installed."; \
		echo "Run 'make setup' from the repo root (or scripts/setup-dev.sh)."; \
		exit 1; \
	fi
	@# sqlite3 and libuv are vendored and compiled from source by build.zig,
	@# so no system pkg-config / -dev packages are required.

# Pre-create the global cache tmp dir: Zig's .zip dependency fetch (sqlite
# amalgamation) needs <cache>/tmp to already exist.
tagline-host-build: tagline-host-check-deps
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) -Doptimize=Debug

tagline-ui-build:
	@test -f "$(TAGLINE_UI_DIR)/index.html" || { \
		echo "UI entrypoint missing: $(TAGLINE_UI_DIR)/index.html"; \
		exit 1; \
	}
	@echo "Using static UI from $(TAGLINE_UI_DIR)"

tagline-host-run: tagline-host-check-deps tagline-ui-build
	@mkdir -p "$(OUTPUT_BASE)/tagline-host"
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		printf '==> DB: %s\n==> Frontend: %s\n' \
			"$(OUTPUT_BASE)/tagline-host/tagline.db" \
			"$(TAGLINE_UI_DIST_DIR)" && \
		env \
			TAGLINE_ADMIN_USER=$(TAGLINE_ADMIN_USER) \
			TAGLINE_ADMIN_PASS=$(TAGLINE_ADMIN_PASS) \
			TAGLINE_HTTP_PORT=$(TAGLINE_HTTP_PORT) \
			TAGLINE_DB_PATH="$(OUTPUT_BASE)/tagline-host/tagline.db" \
			TAGLINE_FRONTEND_PATH="$(TAGLINE_UI_DIST_DIR)" \
			TAGLINE_LOG_DIR="$(OUTPUT_BASE)/tagline-host/logs" \
			ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
			ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
			zig build run -Doptimize=Debug -Dsrc-dir=$(TAGLINE_SRC_DIR)/

tagline-host-test: tagline-host-check-deps
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) test -Doptimize=Debug \
			$(if $(TAGLINE_TEST_FILTER),-Dtest-filter="$(TAGLINE_TEST_FILTER)")

tagline-host-outbox-bench: tagline-host-check-deps
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) outbox-bench -Doptimize=ReleaseSafe -- $(TAGLINE_OUTBOX_BENCH_ARGS)

ci: tagline-host-ci

tagline-host-ci: tagline-host-check-deps tagline-host-test
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		env \
			ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
			ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
		zig fmt --check build.zig src && \
		$(ZIG_BUILD) -Doptimize=Debug && \
		$(ZIG_BUILD) test -Doptimize=Debug

tagline-host-watch:
	@mkdir -p "$(OUTPUT_BASE)/tagline-host/logs" && \
		cd "$(TAGLINE_DIR)" && \
		env \
			TAGLINE_ADMIN_USER=$(TAGLINE_ADMIN_USER) \
			TAGLINE_ADMIN_PASS=$(TAGLINE_ADMIN_PASS) \
			TAGLINE_HTTP_PORT=$(TAGLINE_HTTP_PORT) \
			TAGLINE_DB_PATH="$(OUTPUT_BASE)/tagline-host/tagline.db" \
			TAGLINE_FRONTEND_PATH="$(TAGLINE_UI_DIST_DIR)" \
			TAGLINE_LOG_DIR="$(OUTPUT_BASE)/tagline-host/logs" \
			./scripts/watcher.sh
