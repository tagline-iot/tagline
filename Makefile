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

TAGLINE_LNS_DIR ?= $(OUTPUT_BASE)/tagline-lns
TAGLINE_LNS_DB ?= $(TAGLINE_LNS_DIR)/lns.sqlite3
TAGLINE_LNS_JOIN_DB ?= $(TAGLINE_LNS_DIR)/join.sqlite3
TAGLINE_LNS_RPC_UNIX ?= $(TAGLINE_LNS_DIR)/lns-rpc.sock
TAGLINE_LNS_OPERATOR_KEY_FILE ?= $(TAGLINE_LNS_DIR)/operator.key
TAGLINE_LNS_UDP_LISTEN ?= 0.0.0.0:1700
TAGLINE_LNS_STATION_LISTEN ?= 0.0.0.0:8443
TAGLINE_LNS_STATION_PUBLIC_URI ?= wss://localhost:8443
TAGLINE_LNS_STATION_TLS_CERT ?= $(TAGLINE_LNS_DIR)/station-cert.pem
TAGLINE_LNS_STATION_TLS_KEY ?= $(TAGLINE_LNS_DIR)/station-key.pem
TAGLINE_LNS_STATION_MUX ?= 0000000000000001
TAGLINE_LNS_STATION_GATEWAY_EUI ?= a84041ffff24a4b8
TAGLINE_LNS_STATION_CLIENT_CA ?= $(TAGLINE_LNS_DIR)/station-dev-ca.pem
TAGLINE_LNS_STATION_CLIENT_MAP ?= $(TAGLINE_LNS_DIR)/station-client-map
TAGLINE_LNS_STATION_REGENERATE_MTLS ?= 0
TAGLINE_LNS_STATION_USE_DEV_MTLS ?= 1

TAGLINE_WEB_DIR := $(CURDIR)/web
TAGLINE_WEB_DIST_DIR := $(TAGLINE_WEB_DIR)

# build.zig lives here; the Zig sources live in src/ (passed via -Dsrc-dir).
ZIG_BUILD = env \
	ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
	ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
	zig build -Dsrc-dir=$(TAGLINE_SRC_DIR)/
# Keep verification builds isolated from stale default Zig linker caches.

.PHONY: clean cleanup ci tagline-web-build tagline-web-lint tagline-web-format tagline-web-format-check tagline-platform-admin-deploy tagline-host-check-deps tagline-host-build tagline-host-run tagline-host-test tagline-host-ci tagline-idl-gen tagline-idl-check tagline-thrift-example tagline-thrift-package tagline-sdk-js tagline-sdk-js-test tagline-game-test tagline-game-build tagline-game-e2e tagline-game-bench tagline-game-deploy tagline-host-outbox-bench tagline-host-watch tagline-lns-init tagline-lns-udp-run tagline-lns-station-dev-certs tagline-lns-basic-station-run tagline-release-build tagline-gcp-plan tagline-gcp-apply tagline-gcp-deploy tagline-gcp-functions-deploy

cleanup:
	@rm -rf \
		"$(CURDIR)/.zig-cache" \
		"$(CURDIR)"/.zig-* \
		"$(CURDIR)/zig-out" \
		"$(CURDIR)/zig-pkg" \
		"$(TAGLINE_WEB_DIR)/node_modules" \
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

tagline-web-build:
	@test -f "$(TAGLINE_WEB_DIR)/login.html" || { \
		echo "Web login page missing: $(TAGLINE_WEB_DIR)/login.html"; \
		exit 1; \
	}
	@cd "$(TAGLINE_WEB_DIR)" && bun run build:css
	@echo "Using web assets from $(TAGLINE_WEB_DIR)"

tagline-web-lint:
	@cd "$(TAGLINE_WEB_DIR)" && bun run lint

tagline-web-format:
	@cd "$(TAGLINE_WEB_DIR)" && bun run format

tagline-web-format-check:
	@cd "$(TAGLINE_WEB_DIR)" && bun run format:check

tagline-platform-admin-deploy: tagline-host-check-deps
	@cd functions && env ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" zig build
	@cd "$(TAGLINE_DIR)" && \
		TAGLINE_URL="$(TAGLINE_API_ORIGIN)" \
		TAGLINE_ADMIN_USER="$(TAGLINE_ADMIN_USER)" \
		TAGLINE_ADMIN_PASS="$(TAGLINE_ADMIN_PASS)" \
		web/functions/platform-admin/deploy.sh

tagline-host-run: tagline-host-check-deps tagline-web-build
	@mkdir -p "$(OUTPUT_BASE)/tagline-host"
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		if [ -S "$(TAGLINE_LNS_RPC_UNIX)" ] && [ -f "$(TAGLINE_LNS_OPERATOR_KEY_FILE)" ]; then \
			export TAGLINE_LNS_RPC_UNIX="$(TAGLINE_LNS_RPC_UNIX)"; \
			export TAGLINE_LNS_RPC_API_KEY="$$(cat "$(TAGLINE_LNS_OPERATOR_KEY_FILE)")"; \
		fi; \
		printf '==> DB: %s\n==> Web assets: %s\n' \
			"$(OUTPUT_BASE)/tagline-host/tagline.db" \
			"$(TAGLINE_WEB_DIST_DIR)" && \
		env \
			TAGLINE_ADMIN_USER=$(TAGLINE_ADMIN_USER) \
			TAGLINE_ADMIN_PASS=$(TAGLINE_ADMIN_PASS) \
			TAGLINE_HTTP_PORT=$(TAGLINE_HTTP_PORT) \
			TAGLINE_DB_PATH="$(OUTPUT_BASE)/tagline-host/tagline.db" \
			TAGLINE_FRONTEND_PATH="$(TAGLINE_WEB_DIST_DIR)" \
			TAGLINE_LOG_DIR="$(OUTPUT_BASE)/tagline-host/logs" \
			TAGLINE_LNS_RPC_UNIX="$${TAGLINE_LNS_RPC_UNIX:-}" \
			TAGLINE_LNS_RPC_API_KEY="$${TAGLINE_LNS_RPC_API_KEY:-}" \
			TAGLINE_LNS_DB_PATH="$(TAGLINE_LNS_DB)" \
			TAGLINE_LNS_JOIN_DB_PATH="$(TAGLINE_LNS_JOIN_DB)" \
			TAGLINE_LNS_STATION_CERT_DIR="$(TAGLINE_LNS_DIR)" \
			TAGLINE_LNS_STATION_CERT_SCRIPT="$(TAGLINE_DIR)/scripts/tagline-lns-station-dev-certs.sh" \
			ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
			ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
			zig build run -Doptimize=Debug -Dsrc-dir=$(TAGLINE_SRC_DIR)/

tagline-lns-init: tagline-host-check-deps
	@mkdir -p "$(TAGLINE_LNS_DIR)"
	@chmod 0700 "$(TAGLINE_LNS_DIR)"
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) run -Doptimize=Debug -- lns init \
			--db "$(TAGLINE_LNS_DB)" \
			--operator-key-file "$(TAGLINE_LNS_OPERATOR_KEY_FILE)"

tagline-lns-udp-run: tagline-lns-init
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) run -Doptimize=Debug -- lns serve \
			--dev \
			--db "$(TAGLINE_LNS_DB)" \
			--join=in-process --join-db "$(TAGLINE_LNS_JOIN_DB)" \
			--rpc-unix "$(TAGLINE_LNS_RPC_UNIX)" \
			--udp-listen "$(TAGLINE_LNS_UDP_LISTEN)"

tagline-lns-station-dev-certs:
	@command -v openssl >/dev/null 2>&1 || { echo "openssl is required to create local Station mTLS certificates."; exit 1; }
	@TAGLINE_LNS_DIR="$(TAGLINE_LNS_DIR)" \
		TAGLINE_LNS_STATION_PUBLIC_URI="$(TAGLINE_LNS_STATION_PUBLIC_URI)" \
		TAGLINE_LNS_STATION_GATEWAY_EUI="$(TAGLINE_LNS_STATION_GATEWAY_EUI)" \
		TAGLINE_LNS_STATION_TLS_CERT="$(TAGLINE_LNS_STATION_TLS_CERT)" \
		TAGLINE_LNS_STATION_TLS_KEY="$(TAGLINE_LNS_STATION_TLS_KEY)" \
		TAGLINE_LNS_STATION_REGENERATE_MTLS="$(TAGLINE_LNS_STATION_REGENERATE_MTLS)" \
		./scripts/tagline-lns-station-dev-certs.sh

ifeq ($(TAGLINE_LNS_STATION_USE_DEV_MTLS),1)
tagline-lns-basic-station-run: tagline-lns-init tagline-lns-station-dev-certs
else
tagline-lns-basic-station-run: tagline-lns-init
endif
	@test -n "$(TAGLINE_LNS_STATION_PUBLIC_URI)" || { echo "Set TAGLINE_LNS_STATION_PUBLIC_URI (for example wss://tagline.test:8443)."; exit 1; }
	@test -f "$(TAGLINE_LNS_STATION_TLS_CERT)" || { echo "Station TLS certificate is missing: $(TAGLINE_LNS_STATION_TLS_CERT)"; exit 1; }
	@test -f "$(TAGLINE_LNS_STATION_TLS_KEY)" || { echo "Station TLS key is missing: $(TAGLINE_LNS_STATION_TLS_KEY)"; exit 1; }
	@test -n "$(TAGLINE_LNS_STATION_MUX)" || { echo "Set TAGLINE_LNS_STATION_MUX to the Station mux EUI."; exit 1; }
	@test -f "$(TAGLINE_LNS_STATION_CLIENT_CA)" || { echo "Station client CA is missing: $(TAGLINE_LNS_STATION_CLIENT_CA)"; exit 1; }
	@test -f "$(TAGLINE_LNS_STATION_CLIENT_MAP)" || { echo "Station client certificate map is missing: $(TAGLINE_LNS_STATION_CLIENT_MAP)"; exit 1; }
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) run -Doptimize=Debug -- lns serve \
			--dev \
			--db "$(TAGLINE_LNS_DB)" \
			--join=in-process --join-db "$(TAGLINE_LNS_JOIN_DB)" \
			--rpc-unix "$(TAGLINE_LNS_RPC_UNIX)" \
			--udp-listen "$(TAGLINE_LNS_UDP_LISTEN)" \
			--station-listen "$(TAGLINE_LNS_STATION_LISTEN)" \
			--station-public-uri "$(TAGLINE_LNS_STATION_PUBLIC_URI)" \
			--station-tls-cert "$(TAGLINE_LNS_STATION_TLS_CERT)" \
			--station-tls-key "$(TAGLINE_LNS_STATION_TLS_KEY)" \
			--station-mux "$(TAGLINE_LNS_STATION_MUX)" \
			--station-client-ca "$(TAGLINE_LNS_STATION_CLIENT_CA)" \
			--station-client-map "$(TAGLINE_LNS_STATION_CLIENT_MAP)"

tagline-host-test: tagline-host-check-deps
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) test -Doptimize=Debug \
			$(if $(TAGLINE_TEST_FILTER),-Dtest-filter="$(TAGLINE_TEST_FILTER)")

# Generate Zig code from the Thrift IDL in idl/. Every build does this
# too, in its cache; this writes the same code to output/idl for reading.
tagline-idl-gen: tagline-host-check-deps
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) idl-gen --prefix "$(OUTPUT_BASE)" && \
		echo "Generated Zig code in $(OUTPUT_BASE)/idl"

tagline-idl-check:
	@$(MAKE) --no-print-directory -C "$(CURDIR)/idl" check

# The example is a project of its own, so this checks that the thrift package
# works for one that depends on it.
tagline-thrift-example: tagline-host-check-deps
	@mkdir -p .zig-local-cache .zig-global-cache/tmp
	@cd "$(CURDIR)/thrift/examples/calculator" && env \
		ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
		ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
		zig build run

# The committed thrift package as an archive that `zig fetch` accepts.
THRIFT_VERSION = $(shell sed -n 's/.*\.version = "\(.*\)".*/\1/p' "$(CURDIR)/thrift/build.zig.zon")

tagline-thrift-package:
	@mkdir -p "$(OUTPUT_BASE)"
	@git -C "$(CURDIR)" archive --format=tar.gz --prefix="thrift-$(THRIFT_VERSION)/" \
		-o "$(OUTPUT_BASE)/thrift-$(THRIFT_VERSION).tar.gz" HEAD:thrift
	@echo "$(OUTPUT_BASE)/thrift-$(THRIFT_VERSION).tar.gz"

# The JavaScript SDK (sdk/js) with the modules generated from idl/, as a
# package that npm can install.
NODE ?= node
SDK_JS_BUILD = cd "$(CURDIR)/sdk/js" && env \
	ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
	ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
	zig build

tagline-sdk-js: tagline-host-check-deps
	@mkdir -p .zig-local-cache .zig-global-cache/tmp
	@$(SDK_JS_BUILD) --prefix "$(OUTPUT_BASE)/sdk/js"
	@echo "Built the JavaScript SDK in $(OUTPUT_BASE)/sdk/js"

tagline-sdk-js-test: tagline-host-check-deps
	@command -v "$(NODE)" >/dev/null 2>&1 || { echo "Node.js is required for the JavaScript SDK tests; install it or set NODE."; exit 1; }
	@mkdir -p .zig-local-cache .zig-global-cache/tmp
	@$(SDK_JS_BUILD) test -Dnode="$(NODE)"

BUN ?= bun
TAGLINE_GAME_E2E = $(addprefix tagline-game-e2e-,planet battle conquest fleet restart chat bots standing people diplomacy rounds admin browser)
.PHONY: $(TAGLINE_GAME_E2E)
TAGLINE_LNS_E2E = $(addprefix tagline-lns-e2e-,class-a class-b class-c schemas)
.PHONY: tagline-lns-e2e $(TAGLINE_LNS_E2E)

# The game (game/README.md): its rules, then the whole of it on servers of its
# own, and a load benchmark. The last two need the programs of
# tagline-game-build.
tagline-game-test:
	@command -v "$(BUN)" >/dev/null 2>&1 || { echo "bun is required for the game's tests; install it or set BUN."; exit 1; }
	@cd game && "$(BUN)" run test

tagline-game-build: tagline-host-check-deps
	@mkdir -p .zig-local-cache .zig-global-cache/tmp
	@$(ZIG_BUILD) -Doptimize=ReleaseSafe --prefix "$(OUTPUT_BASE)/game/build"
	@cd functions && env ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" zig build

# Each file has a server of its own, so they run side by side.
tagline-game-e2e: tagline-game-build
	@$(MAKE) --no-print-directory -j4 $(TAGLINE_GAME_E2E)

$(TAGLINE_GAME_E2E): tagline-game-e2e-%:
	@cd game && TAGLINE_BIN="$(OUTPUT_BASE)/game/build/bin/tagline" "$(BUN)" test "./e2e/$*.test.js"

tagline-game-bench: tagline-game-build
	@cd game && TAGLINE_BIN="$(OUTPUT_BASE)/game/build/bin/tagline" "$(BUN)" bench/load.js $(TAGLINE_GAME_BENCH_ARGS)

# Downlinks of each device class from a real network server to a simulated
# gateway, and payload schemas through its API. Each file has a server of its own, so they run side by side.
tagline-lns-e2e: tagline-host-build
	@command -v "$(BUN)" >/dev/null 2>&1 || { echo "bun is required for the LNS end-to-end tests; install it or set BUN."; exit 1; }
	@$(MAKE) --no-print-directory -j4 $(TAGLINE_LNS_E2E)

$(TAGLINE_LNS_E2E): tagline-lns-e2e-%:
	@TAGLINE_BIN="$(TAGLINE_DIR)/zig-out/bin/tagline" "$(BUN)" test "./src/app/lns/e2e/$*.test.js"

# TAGLINE_URL, TAGLINE_ADMIN_USER and TAGLINE_ADMIN_PASS name the server.
tagline-game-deploy:
	@game/deploy.sh $(TAGLINE_GAME_DEPLOY_ARGS)

tagline-host-outbox-bench: tagline-host-check-deps
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		$(ZIG_BUILD) outbox-bench -Doptimize=ReleaseSafe -- $(TAGLINE_OUTBOX_BENCH_ARGS)

ci: tagline-host-ci

tagline-host-ci: tagline-host-check-deps tagline-idl-check tagline-thrift-example tagline-sdk-js-test tagline-game-test tagline-host-test tagline-lns-e2e
	@cd "$(TAGLINE_DIR)" && \
		mkdir -p .zig-local-cache .zig-global-cache/tmp && \
		env \
			ZIG_LOCAL_CACHE_DIR="$(CURDIR)/.zig-local-cache" \
			ZIG_GLOBAL_CACHE_DIR="$(CURDIR)/.zig-global-cache" \
		zig fmt --check build.zig src uv os async lorawan compat argv thrift thrift-uv dbstore kvstore sdk/js functions/build.zig functions/tools && \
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
			TAGLINE_FRONTEND_PATH="$(TAGLINE_WEB_DIST_DIR)" \
			TAGLINE_LOG_DIR="$(OUTPUT_BASE)/tagline-host/logs" \
			./scripts/watcher.sh

# --- Google Cloud deployment (see docs/guides/deploy-on-google-cloud.md) ---
TAGLINE_GCP_TF_DIR := $(CURDIR)/deploy/gcp/terraform
TAGLINE_GCP_TF = env GOOGLE_OAUTH_ACCESS_TOKEN="$$(gcloud auth print-access-token)" \
	terraform -chdir="$(TAGLINE_GCP_TF_DIR)"

tagline-release-build:
	@./scripts/build-release-linux.sh

tagline-gcp-plan:
	@$(TAGLINE_GCP_TF) init -input=false >/dev/null && $(TAGLINE_GCP_TF) plan -input=false

tagline-gcp-apply:
	@$(TAGLINE_GCP_TF) init -input=false >/dev/null && $(TAGLINE_GCP_TF) apply -input=false

tagline-gcp-deploy:
	@./scripts/deploy-gcp.sh $(TAGLINE_RELEASE)

tagline-gcp-functions-deploy:
	@./scripts/deploy-gcp-functions.sh
