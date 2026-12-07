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

lint: ## shellcheck the installer
	shellcheck -x -S style install/*.sh install/cloud/*.sh

install-check: ## Render every manifest install/recess-up.sh would apply, with no host or cluster (Linux, network)
	install/test-render.sh
