.PHONY: build vhttpd prod build-prod build-db prepare-build-src deps-core deps-vjsx deps-db deps-full doctor demo-vslim demo-ai demo-symfony demo-laravel demo-wordpress package-wp-plugin psr-matrix test test-fast test-php test-e2e test-inproc test-codexbot test-codexbot-fast test-codexbot-lifecycle test-profile-codexbot test-all
.PHONY: lint-safety check-build-gc test-build-gc
.DEFAULT_GOAL := build

ROOT := $(CURDIR)
SRC_DIR := $(ROOT)/src
VHTTPD_BIN ?= $(ROOT)/vhttpd
V_CC ?= cc
VPHP_V_GC ?= boehm
VPHP_V_GC_STRIPPED := $(strip $(VPHP_V_GC))
RESOLVED_VPHP_V_GC := $(if $(filter-out auto,$(VPHP_V_GC_STRIPPED)),$(VPHP_V_GC_STRIPPED),boehm)
override V_GC_FLAG := -gc $(RESOLVED_VPHP_V_GC)
V_TLS_BACKEND ?= openssl
ifeq ($(V_TLS_BACKEND),openssl)
V_TLS_FLAGS := -d use_openssl
else
V_TLS_FLAGS := -d mbedtls_client_read_timeout_ms=120000
endif
# Prefer project modules over same-named standard-library modules (e.g. config).
# Keep stdlib and isolated dependencies in the explicit search path.
V_MODULE_PATH ?= $(SRC_DIR)|$(abspath $(VJSX_DIR)/..)|@vlib|@vmodules
ifeq ($(V_TLS_BACKEND),openssl)
V_OPENSSL_OVERLAY := $(shell python3 "$(ROOT)/scripts/prepare-v-openssl.py")
ifneq ($(V_OPENSSL_OVERLAY),)
V_OPENSSL_FLAGS := -d vhttpd_openssl_context
V_OPENSSL_MODULE_PREFIX := $(V_OPENSSL_OVERLAY)|
endif
endif
ifndef V_UPLOAD_OVERLAY
V_UPLOAD_OVERLAY := $(shell python3 "$(ROOT)/scripts/prepare-v-upload.py")
endif
ifeq ($(V_UPLOAD_OVERLAY),)
$(error Failed to stage V upload support)
endif
V_MODULE_FLAGS = -d vhttpd_upload $(V_OPENSSL_FLAGS) -path "$(V_UPLOAD_OVERLAY)|$(V_OPENSSL_MODULE_PREFIX)$(V_MODULE_PATH)"
V_FLAGS ?= $(V_TLS_FLAGS) -enable-globals
ifeq ($(WITH_HY2),1)
V_FLAGS += -d vhttpd_hy2
endif
ifeq ($(WITH_PASSKEYS),1)
V_FLAGS += -d passkeys
endif
ifeq ($(WITH_VAULT),1)
V_FLAGS += -d managed_vault
endif
# V development builds reopen $embed_file paths at runtime. All server
# entry points must carry their assets, even after staging is removed.
V_PROD_FLAGS ?=
override V_RUNTIME_FLAGS := -prod
V_NOCACHE_FLAGS ?= -nocache
WITH_DB ?= 1
VJSX_DIR ?= $(ROOT)/.deps/vjsx
VJS_QUICKJS_PATH ?= $(shell VJS_QUICKJS_WORK_ROOT="$(ROOT)" "$(VJSX_DIR)/scripts/ensure-quickjs.sh")
VJSX_FLAGS ?= -d build_quickjs -d vjsx_sqlite
V_TEST_FLAGS ?= $(V_NOCACHE_FLAGS) $(V_DB_FLAGS)
V_ENV = VJS_QUICKJS_PATH="$(VJS_QUICKJS_PATH)"

BUILD_STAGE_ROOT := $(ROOT)/tmp/vbuildsrc
BUILD_STAGE_DIR := $(BUILD_STAGE_ROOT)

ifeq ($(WITH_DB),1)
V_DB_FLAGS := -d enable_db
else
V_DB_FLAGS :=
endif

# Auto-discover test files so new *_test.v files under src/ are picked up automatically.
# Unit tests: exclude inproc (heavy) and db (needs network) tests.
# Top-level tests can run as files; sub-module tests must run by directory so V
# includes their sibling module files instead of compiling a naked test file.
FAST_TEST_FILES := $(shell find $(SRC_DIR) -maxdepth 1 -name '*_test.v' \
	! -name 'inproc_*' \
	! -name 'db_*')
FAST_TEST_MODULE_DIRS := $(shell find $(SRC_DIR) -mindepth 2 -name '*_test.v' \
	! -name 'inproc_*' \
	! -name 'db_*' \
	-exec dirname {} \; | sort -u)

PHP_TEST_FILES := $(shell find $(ROOT)/php/package/tests -name '*_test.php' | sort)

TEST_V_FILES_FROM_GOALS := $(filter %.v,$(MAKECMDGOALS))
TEST_PHP_FILES_FROM_GOALS := $(filter %.php,$(MAKECMDGOALS))
TEST_FILES_FROM_GOALS := $(strip $(TEST_V_FILES_FROM_GOALS) $(TEST_PHP_FILES_FROM_GOALS))
ifneq ($(filter test test-fast,$(MAKECMDGOALS)),)
ifneq ($(TEST_V_FILES_FROM_GOALS),)
FAST_TEST_FILES := $(TEST_V_FILES_FROM_GOALS)
FAST_TEST_MODULE_DIRS :=
endif
endif
ifneq ($(filter test test-php,$(MAKECMDGOALS)),)
ifneq ($(TEST_PHP_FILES_FROM_GOALS),)
PHP_TEST_FILES := $(TEST_PHP_FILES_FROM_GOALS)
endif
endif
ifneq ($(TEST_FILES_FROM_GOALS),)
.PHONY: $(TEST_FILES_FROM_GOALS)
endif

# In-proc vjsx tests (non-codexbot).
INPROC_TEST_FILES := $(shell find $(SRC_DIR) -name 'inproc_*_test.v' \
	! -name '*codexbot*')

# Codexbot in-proc tests (full suite).
CODEXBOT_TEST_FILES := $(shell find $(SRC_DIR) -name 'inproc_*codexbot*_test.v')

# Codexbot lifecycle only.
CODEXBOT_LIFECYCLE_TEST_FILES := $(shell find $(SRC_DIR) -name '*codexbot_lifecycle_test.v')

# Codexbot fast suite (excludes lifecycle).
CODEXBOT_FAST_TEST_FILES := $(shell find $(SRC_DIR) -name 'inproc_*codexbot*_test.v' \
	! -name '*codexbot_lifecycle_test.v')

# A long-running host requires GC. Missing GC libraries must fail compilation,
# never silently produce an executable that accumulates native allocations.
# Keep this check on build staging only, so diagnostic test settings stay usable.
check-build-gc:
	@case '$(RESOLVED_VPHP_V_GC)' in \
		boehm) ;; \
		*) echo 'vhttpd runtime builds require Boehm GC; use VPHP_V_GC=boehm. GC-disabled builds are not supported.' >&2; exit 1 ;; \
	esac

test-build-gc:
	@python3 $(ROOT)/scripts/ci/test_build_gc.py

.PHONY: check-build-vjsx
check-build-vjsx: check-build-gc
ifeq ($(V_TLS_BACKEND),openssl)
	@test -n '$(V_OPENSSL_OVERLAY)' || { echo 'Could not prepare the V OpenSSL server context module' >&2; exit 1; }
endif
	@VJSX_DIR="$(VJSX_DIR)" bash $(ROOT)/scripts/ensure-vjsx.sh >/dev/null

.PHONY: verify-v-pin
verify-v-pin:
	@python3 $(ROOT)/scripts/ci/verify_v_pin.py v $(ROOT)/scripts/ci/toolchain.env

prepare-build-src: check-build-vjsx verify-v-pin
	@rm -rf $(BUILD_STAGE_ROOT)
	@mkdir -p $(BUILD_STAGE_DIR)
	@if command -v rsync >/dev/null 2>&1; then \
		rsync -a --exclude='*_test.v' --exclude='*_test_support.v' --exclude='test_*.v' --exclude='inproc_vjsx_executor_codexbot_helpers.v' $(SRC_DIR)/ $(BUILD_STAGE_DIR)/; \
	else \
		cp -R $(SRC_DIR)/. $(BUILD_STAGE_DIR)/; \
		find $(BUILD_STAGE_DIR) -name '*_test.v' -delete; \
		find $(BUILD_STAGE_DIR) -name '*_test_support.v' -delete; \
		find $(BUILD_STAGE_DIR) -name 'test_*.v' -delete; \
		find $(BUILD_STAGE_DIR) -name 'inproc_vjsx_executor_codexbot_helpers.v' -delete; \
	fi

ifeq ($(WITH_HY2),1)
	@mkdir -p "$(BUILD_STAGE_DIR)/vjsx"
	@git -C "$(VJSX_DIR)" archive HEAD | tar -xf - -C "$(BUILD_STAGE_DIR)/vjsx"
	@cd "$(BUILD_STAGE_DIR)/vjsx" && patch -s -p1 < "$(ROOT)/scripts/patches/vjsx-fetch-selector.patch"
endif

# Production imports must use the staged tree, where test helpers are removed.
build prod: V_MODULE_PATH = $(BUILD_STAGE_DIR)|$(abspath $(VJSX_DIR)/..)|@vlib|@vmodules

build: prepare-build-src
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_DB_FLAGS) $(V_GC_FLAG) $(V_RUNTIME_FLAGS) -o $(VHTTPD_BIN) $(BUILD_STAGE_DIR)
	@python3 $(ROOT)/scripts/ci/verify_gc_runtime.py $(VHTTPD_BIN)
	@python3 $(ROOT)/scripts/ci/verify_runtime_assets.py "$(VHTTPD_BIN)" "$(VJSX_DIR)"

vhttpd: build

prod: prepare-build-src
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_DB_FLAGS) $(V_GC_FLAG) $(V_RUNTIME_FLAGS) $(V_PROD_FLAGS) $(V_NOCACHE_FLAGS) -o $(VHTTPD_BIN) $(BUILD_STAGE_DIR)
	@python3 $(ROOT)/scripts/ci/verify_gc_runtime.py $(VHTTPD_BIN)
	@python3 $(ROOT)/scripts/ci/verify_runtime_assets.py "$(VHTTPD_BIN)" "$(VJSX_DIR)"

build-prod: prod

build-db:
	$(MAKE) build WITH_DB=1

deps-core:
	@./scripts/install_deps.sh core

deps-vjsx:
	@./scripts/install_deps.sh vjsx

deps-db:
	@./scripts/install_deps.sh db

deps-full:
	@./scripts/install_deps.sh full

doctor:
	@./scripts/doctor.sh

lint-safety:
	@bash $(ROOT)/scripts/lint_safety.sh

demo-vslim:
	@$(ROOT)/examples/run_demo.sh vslim

demo-ai:
	@$(ROOT)/examples/run_demo.sh ai

demo-symfony:
	@$(ROOT)/examples/run_demo.sh symfony

demo-laravel:
	@$(ROOT)/examples/run_demo.sh laravel

demo-wordpress:
	@$(ROOT)/examples/run_demo.sh wordpress

package-wp-plugin:
	@php $(ROOT)/scripts/package-wordpress-plugin.php

psr-matrix:
	@$(MAKE) -C $(ROOT)/../vphpx/vslim psr-matrix

SELECTED_TEST_TARGETS :=
ifneq ($(TEST_V_FILES_FROM_GOALS),)
SELECTED_TEST_TARGETS += test-fast
endif
ifneq ($(TEST_PHP_FILES_FROM_GOALS),)
SELECTED_TEST_TARGETS += test-php
endif

TEST_TARGETS := test-fast test-php
ifneq ($(TEST_FILES_FROM_GOALS),)
TEST_TARGETS := $(SELECTED_TEST_TARGETS)
endif

test: $(TEST_TARGETS)

.PHONY: bench-worker-scheduler
bench-worker-scheduler: check-build-vjsx
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) run $(ROOT)/bench/worker_scheduler.v

test-e2e:
	@bash $(ROOT)/tests/e2e/run.sh

test-fast: lint-safety test-build-gc
	@VJOBS="$${VJOBS:-2}" $(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) test $(FAST_TEST_FILES) $(FAST_TEST_MODULE_DIRS)

test-php:
	@set -e; for test_file in $(PHP_TEST_FILES); do \
		echo "==> php $${test_file}"; \
		php "$${test_file}"; \
	done

$(TEST_FILES_FROM_GOALS):
	@:

test-inproc:
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) test $(INPROC_TEST_FILES)

test-codexbot:
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) test $(CODEXBOT_TEST_FILES)

test-codexbot-fast:
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) test $(CODEXBOT_FAST_TEST_FILES)

test-codexbot-lifecycle:
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) test $(CODEXBOT_LIFECYCLE_TEST_FILES)

test-profile-codexbot:
	@/bin/zsh $(ROOT)/tools/profile_codexbot_tests.sh $(ROOT)

test-all:
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) test $(SRC_DIR)

.PHONY: test-protocol test-protocol-feishu check-protocol-codex
# No provider credentials or live messages are needed for these checks.
test-protocol:
	@node --test $(ROOT)/examples/codexbot-app-ts/tests/*.test.mjs $(ROOT)/tests/protocol/*.test.mjs
	@$(MAKE) test src/codex/handshake_test.v src/feishu/protocol_test.v src/protocol_diagnostics/diagnostics_test.v

check-protocol-codex:
	@node $(ROOT)/tests/protocol/check-codex-schema.mjs

PROTOCOL_DRIVER ?= $(ROOT)/.runtime/protocol-tests/feishu-codec

test-protocol-feishu:
	@mkdir -p $(dir $(PROTOCOL_DRIVER))
	$(V_ENV) v -cc $(V_CC) $(VJSX_FLAGS) $(V_MODULE_FLAGS) $(V_FLAGS) $(V_TEST_FLAGS) -o $(PROTOCOL_DRIVER) $(ROOT)/tests/protocol/feishu_codec_driver.v
	@node $(ROOT)/tests/protocol/check-feishu-codec.mjs $(PROTOCOL_DRIVER)

.PHONY: vault-stream test-vault-stream
vault-stream:
	@mkdir -p bin
	v -o bin/vault-stream tools/vault-stream

test-vault-stream: vault-stream
	sh tools/vault-stream/test.sh bin/vault-stream
