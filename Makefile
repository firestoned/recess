# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# Recess is a documentation site, and the one-host installer (install/). Every CI step is a
# target here; .github/workflows only install tools and call make.

.DEFAULT_GOAL := docs

.PHONY: help docs docs-serve docs-media docs-clean lint install-check

help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_.-]+:.*## / {printf "  %-12s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

docs: ## Build the documentation site into docs/site (MkDocs, strict): needs poetry
	cd docs && poetry install --no-interaction --quiet && poetry run mkdocs build

docs-serve: ## Serve the documentation with live reload at http://127.0.0.1:8000
	cd docs && poetry install --no-interaction --quiet && poetry run mkdocs serve --livereload

# The recordings are Theatre's: `make record` in a firestoned/theatre checkout makes them.
THEATRE ?= ../theatre
docs-media: ## Copy Theatre's demo recordings into docs/media (THEATRE names its checkout)
	cp $(THEATRE)/docs/media/agentsandbox.gif $(THEATRE)/docs/media/admin.gif $(THEATRE)/docs/media/kubernetes.gif docs/media/

docs-clean: ## Remove the built site and the docs' virtualenv
	rm -rf docs/site docs/.venv

<<<<<<< ours
lint: ## shellcheck the installer
	shellcheck -x -S style install/*.sh install/cloud/*.sh

install-check: ## Render every manifest install/recess-up.sh would apply, with no host or cluster (Linux, network)
	install/test-render.sh
=======
# ----- Secret scanning (gitleaks) ------------------------------------------------
#
# The same gate as bindy's: `make gitleaks` scans the whole git history (CI runs it on
# every pull request and push to main, .github/workflows/gitleaks.yaml), and
# `make install-git-hooks` makes every commit scan its staged changes first. gitleaks is
# pinned by version AND by the SHA-256 of each platform's download, installed into
# GITLEAKS_DIR: no sudo, nothing unverified. Bump the version and all four digests together
# (they are in the release's gitleaks_<version>_checksums.txt).
GITLEAKS_VERSION             ?= 8.30.1
GITLEAKS_SHA256_linux_x64    ?= 551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
GITLEAKS_SHA256_linux_arm64  ?= e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080
GITLEAKS_SHA256_darwin_x64   ?= dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709
GITLEAKS_SHA256_darwin_arm64 ?= b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5
GITLEAKS_DIR      ?= $(CURDIR)/target/tools
GITLEAKS_PLATFORM := $(shell uname -s | tr '[:upper:]' '[:lower:]')_$(patsubst x86_64,x64,$(patsubst aarch64,arm64,$(shell uname -m)))
GITLEAKS          ?= $(GITLEAKS_DIR)/gitleaks-$(GITLEAKS_VERSION)
GITLEAKS_FLAGS    ?= --no-banner --redact --verbose --config .gitleaks.toml --gitleaks-ignore-path .gitleaksignore

.PHONY: gitleaks gitleaks-install gitleaks-staged install-git-hooks

gitleaks-install: ## Install gitleaks GITLEAKS_VERSION into GITLEAKS_DIR, checked against its pinned SHA-256
	@[ -x "$(GITLEAKS)" ] || { \
	  sha="$(GITLEAKS_SHA256_$(GITLEAKS_PLATFORM))"; \
	  [ -n "$$sha" ] || { echo "gitleaks-install: no pinned digest for $(GITLEAKS_PLATFORM)" >&2; exit 1; }; \
	  tgz="gitleaks_$(GITLEAKS_VERSION)_$(GITLEAKS_PLATFORM).tar.gz"; \
	  tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	  curl -sSLf --retry 3 --retry-all-errors --retry-delay 2 -o "$$tmp/$$tgz" \
	    "https://github.com/gitleaks/gitleaks/releases/download/v$(GITLEAKS_VERSION)/$$tgz" && \
	  { command -v sha256sum >/dev/null && sum="sha256sum" || sum="shasum -a 256"; \
	    echo "$$sha  $$tmp/$$tgz" | $$sum -c - >/dev/null; } && \
	  tar -xzf "$$tmp/$$tgz" -C "$$tmp" gitleaks && \
	  mkdir -p "$(GITLEAKS_DIR)" && install -m 0755 "$$tmp/gitleaks" "$(GITLEAKS)" && \
	  echo "gitleaks $(GITLEAKS_VERSION) installed in $(GITLEAKS_DIR)"; }

gitleaks: gitleaks-install ## Scan the whole git history for secrets (.gitleaks.toml, .gitleaksignore)
	@$(GITLEAKS) git $(GITLEAKS_FLAGS) .

gitleaks-staged: gitleaks-install ## Scan only the staged changes for secrets (what the pre-commit hook runs)
	@$(GITLEAKS) git $(GITLEAKS_FLAGS) --pre-commit --staged .

install-git-hooks: ## Install the pre-commit hook that runs gitleaks on the staged changes
	@hooks=$$(git rev-parse --git-path hooks); \
	  top=$$(cd "$$(git rev-parse --git-common-dir)/.." && pwd); \
	  hook="$$hooks/pre-commit"; target="$$top/scripts/pre-commit-gitleaks.sh"; \
	  if [ -e "$$hook" ] && [ "$$(readlink "$$hook")" != "$$target" ]; then \
	    echo "install-git-hooks: $$hook already exists and is not this hook; not replacing it" >&2; exit 1; \
	  fi; \
	  mkdir -p "$$hooks" && ln -sf "$$target" "$$hook" && \
	  echo "pre-commit hook installed: $$hook -> scripts/pre-commit-gitleaks.sh (bypass: git commit --no-verify)"
>>>>>>> theirs
