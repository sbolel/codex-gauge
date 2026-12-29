# Codex Gauge

A minimal, native macOS menu bar app for monitoring Codex subscription quota and intentionally redeeming available reset credits. The compact status bar shows a tiny gauge and the *lowest reported remaining percentage* as a number without a percent sign across the Codex quota windows; the popover shows each window, the regular reset time, available reset credits and their expiration dates, current plan, and freshness. `?` indicates the last known value is stale; `!` indicates included usage is blocked even if a window shows capacity.

> Codex Gauge is designed for a single trusted macOS login. Anyone using your unlocked session can start a reset request. Use separate logins on shared Macs and lock your screen when you step away.

<!-- markdownlint-disable MD033 -->
<p align="center">
  <img src="docs/images/codex-gauge-preview.png" width="480" alt="Codex Gauge macOS menu bar preview showing 64 percent weekly quota remaining, reset time, an available reset credit and the refresh controls.">
</p>
<!-- markdownlint-enable MD033 -->

*Rendered preview of the native popover with sample account data.*

## Build & launch

Requirements: macOS 14+, Swift 5.10+, a signed-in Codex CLI (Homebrew `/opt/homebrew/bin/codex` or `/usr/local/bin/codex`, or `~/.local/bin/codex`).

```sh
make test
make install
open "$HOME/Applications/Codex Gauge.app"
```

For later rebuilds, run `./scripts/build-app.sh`, quit the running app, then replace the installed app with `.build/Codex Gauge.app` in Finder. The script intentionally never overwrites an existing installation.

If upgrading from the former Codex Quota app, quit it and move the old bundle out of your Applications folder before installing Codex Gauge. The bundle identifier is unchanged, so the saved reset-authentication preference carries over. Do not run both copies at once.

Read-only terminal verification (no GUI):

```sh
"$HOME/Applications/Codex Gauge.app/Contents/MacOS/CodexQuota" --check
```

## Use a reset credit

Check the credit name, position and expiration for the signed-in Codex account, then choose **Use…** or **Retry…** beside it. Press Return when that button is focused. Using a credit is irreversible.

**Reset authentication is on by default.** macOS asks for device-owner approval each time. The app requests a fresh check with Touch ID reuse disabled. macOS may offer Touch ID, your login password or Apple Watch. Apple Watch behavior in Codex Gauge still needs manual verification. If you cancel or macOS cannot authenticate you, the app leaves the credit untouched and quota stays readable. [Apple's device-owner authentication documentation](https://developer.apple.com/documentation/LocalAuthentication/LAPolicy/deviceOwnerAuthentication)

Open **Settings** with the gear in the popover. **Turn Off…** requires its own macOS approval. **Turn On** takes effect immediately. With authentication off, choose the credit and hold the reset control for 1.5 seconds with the pointer or with Space while it has focus. Releasing early or leaving the selection cancels the hold. **Review keyboard or VoiceOver confirmation** offers a separate review and confirmation step without a hold. Escape dismisses Settings or cancels a pending selection first; otherwise, it closes the popover.

Before submitting, the app rechecks the account, unique credit ID, type, availability and expiration on the same CLI connection. After a confirmed reset, the quota bars move to the next reported values. With Reduce Motion on, the bars update immediately. Missing or conflicting details can disable redemption while quota and the credit count remain visible.

If the response is lost, check **Usage & billing** before taking further action. A changed count alone cannot establish which operation succeeded. While the app is running, each unresolved attempt retains its own key in memory. **Retry…** requires a new deliberate approval and reuses that key. Another credit starts a separate attempt. Warnings follow the corresponding account through refreshes and account switches.

Quitting discards the retry keys and identities. After a restart, read your quota and verify any unresolved operation in **Usage & billing** before using a credit again. Refresh and `--check` are read-only.

The app saves only the authentication preference. This control applies to Codex Gauge. Someone with access to your login can change local preferences directly or use your signed-in ChatGPT app or Codex CLI independently.

## How it works

Every five minutes (and on manual refresh), a short-lived `codex app-server` instance performs `initialize`, `initialized`, and `account/rateLimits/read` over stdio, then exits. No model turns, credential file access by this application, token-count estimates, external dependencies, or app telemetry. Quota is read in memory and isn't persisted. Errors keep the previous value marked stale. Local builds are ad-hoc signed and not notarized; this repository provides source for an independently maintained app. It is not affiliated with or endorsed by OpenAI. Launch at login is not enabled by default; add the app in System Settings if wanted.

## Limitations

Install the CLI from a trusted source. The app checks the executable and its directories for ownership by the current user or root, permits macOS admin-group directory writes, and resolves Homebrew links. These checks cannot authenticate the publisher. The child receives a restricted search path, home and temporary directories, locale and any configured `CODEX_HOME`. Shell initialization scripts, custom tool paths and unrelated environment variables are excluded.

The RPC session has a shared 20-second launch and I/O deadline, a 1 MiB receive budget and up to 400 ms for child termination. A timeout after submission leaves the outcome uncertain. No further reset is sent automatically.

The account method is exposed by the installed Codex app-server protocol; compatibility may change with CLI updates. The app displays account-level percentages, not an exact number of prompts or API billing credits. A reported reset time is not a promise of availability before the next successful read. A separate account login in another environment may report a different quota.

## Desktop usage link

The menu uses the installed ChatGPT desktop app's supported `codex://settings/account` link rather than opening a browser. That app version exposes Account settings as a deep-link destination but not the separate Usage & billing route. Choose Usage & billing in the desktop settings sidebar.

## Development checks

The production app is dependency-free. Development tooling is pinned in `mise.toml`, `mise.lock`, `.mise/locks/`, and `package-lock.json`. [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) is the single pinned Swift formatter and lint tool, with whitespace and layout rules in `.swiftformat`. Install [mise](https://mise.jdx.dev/) for the pinned formatting, Markdown, workflow and security tools:

```sh
make tools
make test          # XCTest, no sign-in needed
make coverage      # source coverage, 90% minimum for core + state logic
make lint          # Swift, Markdown, GitHub workflow YAML
make format        # apply Swift formatting
make policy-test   # offline workflow-pin and commit policy regression tests
make release-test  # semantic-release regression tests in synthetic Git repos
make release-plan  # calculate the next version and notes without publication
make build         # local signed macOS bundle
make install       # install under ~/Applications if no installation exists
make archive-check # clean, temporary ZIP build and extraction check
make audit-scanner-test # verify the pinned scanner with a harmless local fixture
make check         # lints, policy tests, coverage and build
make -k security   # Grype, Trivy, npm audit, Gitleaks and TruffleHog
make policy        # live GitHub release/tag verification, read-only
make ci            # all quality, security and workflow policy checks
```

Tests exercise synthetic account responses, fake subprocesses and state transitions. They never consume a real reset credit or use an authenticated account. Coverage reports include **all production source files**; the 90% gate applies to `QuotaCore` and `QuotaStore`, not native view rendering or application startup, which require separate UI tests. A sanitized aggregate report is written to `.build/coverage/source-coverage.json`.

## Continuous integration and release builds

- **CI:** Swift formatting, tests, coverage and macOS bundle build; Markdown and workflow lint; Grype and Trivy filesystem and npm lockfile advisory scans (including development dependencies; high/critical findings fail); Gitleaks and TruffleHog scan Git history, commit/tag messages, and current non-ignored files with secret values withheld. TruffleHog never verifies candidates online. Scanner databases are refreshed as needed from public sources.
- **Workflow Policy:** all remote actions and reusable workflows must use a full commit SHA recorded in `.github/actions-lock.json`. The checker verifies that the corresponding upstream stable release tag resolves to that exact commit and was published at least 24 hours ago. It fails closed if the release cannot be verified. For pull requests, the trusted base checker fetches and verifies the candidate Git tree through the GitHub API, materializing policy metadata as data and other regular files as empty placeholders; it never checks out or executes candidate code in the privileged workflow. A separate job with only `statuses: write` permission publishes `workflow-policy/immutable-pins` on the exact PR head SHA. Local actions/reusable workflows are recursively checked by the policy.
- **Conventional Commits:** new non-merge commits and PR titles are checked by CI. The repository-local commit-msg hook checks messages before committing. The first push checks all non-merge commits, including the root.
- **Release Plan:** manually dispatched on main or run locally via `make release-plan`. Official semantic-release analyzer and release-note plugins calculate versions from read-only local Git history; fixes/performance changes produce patches, features produce minors, and breaking changes produce majors. Documentation-only commits don't require a release. No tags, pushes, or releases are created. See [release readiness](docs/PUBLISHING.md).
- **Release Build:** manually triggered or a stable version tag (`vX.Y.Z`), with the tag overriding the local `VERSION` for the bundle and ZIP name. Requires CI and policy checks to succeed, then builds an ad-hoc-signed ZIP with SHA-256 checksum as a workflow artifact. It does not publish a release or notarize the binary.
- **Release Pipeline:** prepares a versioned source release and verifies an optional ad-hoc-signed macOS test ZIP on `main`. The [release runbook](docs/RELEASE_PIPELINE.md) describes the separate activation and configuration required before the publisher can run.

To actually block noncompliant merges after these workflows are on the default branch, require the CI checks and the `workflow-policy/immutable-pins` status in a GitHub branch ruleset and require owner review of workflow changes. The policy workflow does not itself configure repository settings. When updating Actions, update the lock manifest alongside the SHA and run `make policy` after the 24-hour window.

## Publishing and secret prevention

Run `make install-hooks` to enable the staged, default-rule Gitleaks scan and Conventional Commit message validation for the local clone. Review the [pre-publication checklist](docs/PUBLISHING.md) and run `make -k prepublish` before changing repository visibility. The prepublication audit requires an authorized GitHub CLI identity and will report unresolved gaps.

## Contributing and License

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [AGENTS.md](AGENTS.md). For private vulnerability reporting, see [SECURITY.md](SECURITY.md).

Licensed under the [MIT License](LICENSE.md).
