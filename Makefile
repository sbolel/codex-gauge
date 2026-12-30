SHELL := /bin/bash
.DEFAULT_GOAL := help

SWIFT ?= swift
SWIFTFORMAT ?= mise exec swiftformat -- swiftformat
RUBY ?= ruby
PYTHON ?= python3
MARKDOWNLINT ?= markdownlint-cli2
ACTIONLINT ?= actionlint
GRYPE ?= grype
TRIVY ?= trivy
GITLEAKS ?= gitleaks
TRUFFLEHOG ?= trufflehog
AUDIT_REPO ?= sbolel/codex-gauge
SWIFT_FLAGS ?= --disable-sandbox
# Coverage floor can be increased as tests are added.
COVERAGE_MIN ?= 90

.PHONY: help tools test coverage lint lint-source lint-docs lint-workflows format audit-scanner-test archive-check \
        build install check ci policy policy-test security scan-grype scan-trivy scan-node scan-secrets scan-history scan-worktree report-coverage prepublish audit-remote install-hooks release-tools release-plan release-test

help:
	@printf '%s\n' \
	  'make tools          Install pinned development tools using mise' \
	  'make test           Run Swift XCTest tests (mocked account/reset data)' \
	  'make coverage       Run tests with coverage and enforce core/state line floor' \
	  'make lint           Lint Swift, Markdown and workflow YAML' \
	  'make format         Format Swift sources and tests' \
	  'make build          Build the local ad-hoc signed macOS app' \
	  'make install        Build and install the app if no installation exists' \
	  'make archive-check  Verify a clean build and ZIP round trip without installation' \
	  'make policy-test    Test workflow policy offline' \
	  'make policy         Verify action SHAs, release tags and 24h cooldown via GitHub' \
	  'make security       Run Grype, Trivy, npm audit, Gitleaks and TruffleHog' \
	  'make prepublish     Full checks plus private GitHub publication audit' \
	  'make audit-remote   Scan GitHub PR metadata, logs and accessible artifacts' \
	  'make audit-scanner-test  Verify pinned scanner on an offline clean fixture' \
	  'make install-hooks  Enable the repo-local secret and commit-message hooks' \
	  'make release-tools  Install locked semantic-release development dependencies' \
	  'make release-plan   Calculate next SemVer release from local main (no publication)' \
	  'make release-test   Test release calculation against synthetic Git histories' \
	  'make check          Local quality checks, coverage and app build' \
	  'make ci             All quality, security and workflow checks'

tools:
	mise install --locked
	$(MAKE) release-tools

release-tools:
	npm ci --legacy-peer-deps --ignore-scripts --no-audit --no-fund

release-plan:
	node scripts/release-plan.mjs

release-test:
	node --test scripts/ci/tests/test_release_plan.mjs

test:
	$(SWIFT) test $(SWIFT_FLAGS)

coverage:
	$(SWIFT) test $(SWIFT_FLAGS) --enable-code-coverage
	$(MAKE) report-coverage

report-coverage:
	$(PYTHON) scripts/ci/report_coverage.py --root . --report "$$($(SWIFT) test $(SWIFT_FLAGS) --show-codecov-path)" --minimum $(COVERAGE_MIN)

lint: lint-source lint-docs lint-workflows

lint-source:
	$(SWIFTFORMAT) Package.swift Sources Tests --config .swiftformat --lint --cache ignore

lint-docs:
	$(MARKDOWNLINT)

lint-workflows:
	$(ACTIONLINT) -color

format:
	$(SWIFTFORMAT) Package.swift Sources Tests --config .swiftformat --cache ignore

build:
	./scripts/build-app.sh

install:
	./scripts/build-app.sh --install

archive-check:
	./scripts/build-app.sh --check-archive

policy-test:
	$(RUBY) scripts/ci/tests/test_workflow_policy.rb
	$(RUBY) scripts/ci/tests/test_policy_inputs.rb
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s scripts/ci/tests -p 'test_*.py'

policy:
	$(RUBY) scripts/ci/workflow_policy.rb --root .

scan-grype:
	$(GRYPE) dir:. --fail-on high --exclude './.git/**' --exclude './.build/**' --exclude './.swiftpm/**' --exclude './node_modules/**' --exclude './dist/**'

scan-trivy:
	$(TRIVY) fs --include-dev-deps --scanners vuln,misconfig,secret --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .git,.build,.swiftpm,node_modules,dist .

scan-node:
	npm audit --package-lock-only --audit-level=high --ignore-scripts --legacy-peer-deps

scan-history:
	$(PYTHON) scripts/ci/gitleaks_scan.py --scanner $(GITLEAKS) --root .
	$(PYTHON) scripts/ci/trufflehog_history.py --scanner $(TRUFFLEHOG) --root .

scan-worktree:
	$(PYTHON) scripts/ci/scan_worktree.py --scanner $(GITLEAKS)

audit-scanner-test:
	$(PYTHON) -B scripts/ci/tests/audit_scanner_contract.py

scan-secrets: audit-scanner-test scan-history scan-worktree

security: scan-grype scan-trivy scan-node scan-secrets

check: lint policy-test release-test coverage build

ci: check policy security

# Never toggle repository visibility automatically. A clean scan is only part of review.
prepublish: ci audit-remote

audit-remote:
	$(PYTHON) scripts/ci/prepublish_remote_audit.py --repo "$(AUDIT_REPO)"

install-hooks:
	@current="$$(git config --get core.hooksPath || true)"; \
	if [[ -n "$$current" && "$$current" != .githooks ]]; then echo "Existing hooksPath: $$current; refusing to replace it" >&2; exit 1; fi; \
	if [[ -z "$$current" ]]; then for hook in pre-commit commit-msg; do if [[ -e "$$(git rev-parse --git-path hooks/$$hook)" ]]; then echo "Existing $$hook hook; refusing to replace it" >&2; exit 1; fi; done; fi; \
	git config --local core.hooksPath .githooks; \
	echo "Enabled repository-local pre-commit and commit-msg hooks"
