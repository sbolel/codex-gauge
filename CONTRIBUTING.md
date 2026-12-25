# Contributing to Codex Quota

Thank you for your interest in contributing to Codex Quota! Contributions to its reliability, security, accessibility, documentation, and small native UI are welcome.

## Code of Conduct

Everyone who participates in this project is expected to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## Issues

Before opening an [issue](https://github.com/sbolel/codex-quota-status/issues), check whether it has already been reported. Use a clear, concise title, follow any available issue template, and include the affected version or commit.

### Bug Reports

Include:

- What happened and what you expected to happen.
- Minimal steps to reproduce the issue.
- macOS, Swift/Xcode, and Codex CLI versions (`codex --version`), when relevant.
- Relevant screenshots or sanitized error messages, if helpful. Remove account IDs, credit IDs, email addresses, authentication details, and other private account information.

Report security vulnerabilities privately using [SECURITY.md](SECURITY.md), not a public issue. Do not consume real reset credits to reproduce a problem.

### Feature Requests

Describe the problem, the proposed behavior, and realistic use cases. If helpful, include mockups or examples and explain potential tradeoffs. Keep requests focused on the app's purpose as a lightweight quota monitor.

## Development Environment

Requirements: macOS 14 or newer, Swift 5.10 or newer, and an installed Codex CLI. The pinned development tools are managed with [mise](https://mise.jdx.dev/). A signed-in CLI is needed only for the optional live read-only check; automated tests use local fixtures and mock subprocesses and do not require an account.

```sh
make tools
make install-hooks
make test
make format
make lint
make build
```

The build script produces `.build/Codex Quota.app`, an ad-hoc-signed local bundle. To try it without replacing another installation:

```sh
open ".build/Codex Quota.app"
```

See the [README](README.md) for installation and the optional read-only `--check` command. Do not install over a running app. Local debugging should not involve spending a real reset credit.

## Pull Requests

This repository follows a trunk-based development model. Changes land on `main` through focused pull requests from short-lived feature branches.

1. Create a descriptive branch from the latest `main`.
2. Keep each change limited to one feature, bug fix, or documentation update.
3. Use [Conventional Commits](https://www.conventionalcommits.org/) syntax, such as `fix(quota): handle a missing reset window`, `feat(menu): show quota freshness`, or `docs: clarify installation`. The local commit-msg hook and CI enforce new commit headers and CI also checks the PR title for squash merges. Supported types are build, chore, ci, docs, feat, fix, perf, refactor, revert, style, and test. Use `!` or a `BREAKING CHANGE:` footer for breaking changes.
4. Sign commits using GPG or another [GitHub-supported commit signature](https://docs.github.com/en/authentication/managing-commit-signature-verification/signing-commits).
5. Rebase on the latest `main` if necessary, and run the complete test suite.
6. Open a pull request with a clear title and description, relevant issue references, and evidence of verification. For UI changes, include sanitized screenshots or a description of the visible change.
7. Request maintainer review and address feedback. A maintainer merges approved changes after the required checks pass.

## Coding Standards

- Prefer small, clear Swift types, descriptive names, and focused changes. Match the existing SwiftUI and AppKit implementation.
- Keep account parsing and CLI transport in `Sources/QuotaCore`; presentation and UI state belong in `Sources/CodexQuota`.
- Keep the tool lightweight and dependency-free where practical. Avoid unnecessary background processes, permissions, and dependencies.
- Preserve the security boundaries in [SECURITY.md](SECURITY.md), especially read-only polling, explicit reset confirmation, fresh account and credit checks, idempotency, and bounded subprocesses.
- Treat missing, stale, or malformed quota information as unavailable rather than inventing a percentage, expiration, or successful reset.

## Testing

Add or update XCTest coverage for every behavior change. Test protocol changes against fixtures or an isolated fake server; never redeem a real reset credit in a test. Exercise failure cases, including stale or missing data, timeouts, malformed responses, account changes, and ambiguous redemption outcomes.

Run `make check` before requesting review. This runs the linters, policy regression tests, coverage gate, and app build. If changing the workflows, run `make policy` to verify action pins and the 24-hour upstream release cooldown. For security-related changes, run `make -k security`. Keep the local staged secret scan enabled and resolve findings before committing. Never bypass a secret finding or commit a real credential; see the [pre-publication checklist](docs/PUBLISHING.md). For UI changes, verify the built app locally. A live quota check is optional and must remain read-only. Document any checks that could not be performed.

## Dependency maintenance

See [docs/DEPENDENCIES.md](docs/DEPENDENCIES.md) for review and cooldown rules. Development-only semantic-release tooling is pinned in the npm lockfile; install and test it through `make tools` and `make release-test`. Do not publish npm packages or use the release calculation to bypass release approval.

## Documentation

Keep instructions accurate, concise, accessible, and consistent with the actual Swift package. Update the README when installation, behavior, or limitations change. Do not include real account payloads, private logs, credentials, or personal filesystem paths in examples.

## Community

Use [GitHub Issues](https://github.com/sbolel/codex-quota-status/issues) for public questions, feedback, bugs, and feature requests. Respect other contributors, offer constructive feedback, and follow the [Code of Conduct](CODE_OF_CONDUCT.md). Thank you for helping maintain a useful and trustworthy project.
