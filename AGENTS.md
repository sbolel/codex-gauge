# Contributor Guide for Coding Agents

## Scope and Project Layout

Codex Gauge is a small native macOS menu bar app. It is a Swift package, targets macOS 14+, and uses SwiftUI for the popover and AppKit for the compact status item. Avoid adding dependencies unless they solve a concrete problem.

- `Sources/QuotaCore/`: account quota and reset-credit models, presentation calculations, and bounded JSON-RPC subprocess transport.
- `Sources/CodexQuota/`: the native status item, SwiftUI menu, observable model, and read-only command-line diagnostic.
- `Tests/QuotaCoreTests/`: XCTest coverage, including fixture-based decoding and local fake-server tests.
- `scripts/build-app.sh`: reproducible local app bundle and ad-hoc signing.
- `Makefile`, `mise.toml`, `mise.lock`: pinned local/CI development tools, checks and build targets.
- `.github/workflows/`, `.github/actions-lock.json`, `scripts/ci/`: CI, release artifact build, and fail-closed workflow policy.

Read [README.md](README.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [SECURITY.md](SECURITY.md) before changing behavior. Inspect the working tree and preserve existing changes.

## Development and Verification

- Run `make test` from the package root. Run `make release-test` for release-tooling changes and `make release-plan` to calculate the next stable version without publishing. Add or update XCTest coverage for every behavior change, including relevant error paths. Run `make coverage` and keep core/state-management line coverage at least 90%; report native UI/startup coverage separately.
- Use `make format` for whitespace-only SwiftFormat layout, then run `make check` for source/Markdown/workflow lint, policy regression tests, coverage, and the app build. `make tools` installs locked development tools with mise. `make build` produces `.build/Codex Gauge.app`.
- Do not require a real signed-in account for unit tests. Mock account responses and the app-server connection; do not make real reset purchases or redemptions in any automated check.
- A live `--check` invocation is strictly read-only and may be used only when appropriate to verify account reading. Never print raw JSON-RPC responses or credentials.
- Run `make -k security` for Grype, Trivy, npm audit, Gitleaks and offline TruffleHog scans; never suppress findings merely to get a green check. Use `make policy` for workflow changes. Pin external actions to full commit SHAs with exact release-tag lock entries; upstream releases must be at least 24 hours old. Never execute candidate PR code in the `pull_request_target` policy workflow. Keep the registered local staged secret hook enabled; never bypass a failing scanner. Follow [docs/PUBLISHING.md](docs/PUBLISHING.md) before public visibility or releases.
- For UI changes, verify the status item's dimensions, light/dark appearance, menu layout, and accessibility when available. Report unverified checks rather than claiming success.

## Security and Product Invariants

- `account/rateLimits/read` is the source of quota information. Do not estimate from token logs or assume that an elapsed reset timestamp means 100% availability. Keep stale, empty, malformed, and blocked states distinct.
- Polling, opening the menu, and `--check` must never mutate account state. Require a deliberate credit selection followed by fresh device-owner authentication by default. Require separate device-owner authentication to turn that protection off. After an explicit opt-out, require a continuous hold or the accessible review and confirmation flow for each redemption. Preflight the current account and exact credit ID, availability, and expiration on the same connection before submission. Never retry a redemption automatically; ambiguous attempts must reuse the same idempotency key if deliberately retried.
- Keep account and credit identities in memory only. Never inspect or copy credential files, record raw hidden identifiers, expose private account data in logs or fixtures, or add telemetry or unrelated permissions.
- Keep CLI subprocesses bounded, terminate only owned processes, and do not kill or reconfigure the user's existing Codex app or daemon.
- Preserve the compact status bar, zero app-controlled outer padding, accessible text, and the existing five-minute refresh behavior unless a task explicitly changes those requirements.

## Pull Requests and Commits

- Work in a short-lived, descriptively named branch from the latest `main` when preparing a PR. Keep one writer per working tree and keep changes focused.
- Follow [Conventional Commits](https://www.conventionalcommits.org/): `<type>(<optional scope>): <description>`. Use `feat`, `fix`, `docs`, `test`, or `chore` where appropriate; mark breaking changes with `!` or a `BREAKING CHANGE:` footer.
- Sign commits in accordance with [CONTRIBUTING.md](CONTRIBUTING.md). Run the full tests, report real results, and include a concise description and verification notes in PRs.
- Do not commit, push, publish releases, change repository visibility, edit account configuration, or consume live reset credits unless specifically authorized by the maintainer. Do not overwrite existing local installations or unrelated files without authorization.
