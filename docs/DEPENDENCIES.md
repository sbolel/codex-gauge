# Dependency maintenance

The [Dependabot configuration](../.github/dependabot.yml) checks GitHub Actions, SwiftPM packages, and npm release tooling weekly. The Swift executable has no third-party runtime dependencies. Changes to development tools should remain separate from application features.

- Swift and npm routine patch updates wait one day, minor updates three days, and major updates seven days. Actions use a three-day cooldown because per-SemVer cooldowns are not supported for that ecosystem.
- Compatible related versions are grouped; major and third-party action changes remain separately reviewable. Security fixes are not included in routine version groups.
- GitHub's repository settings must keep the dependency graph, Dependabot alerts, and Dependabot security updates enabled. Security updates are event-driven, independent of the weekly schedule and version-update cooldown.
- No Dependabot PR is automatically approved or merged. Review the dependency, changelog, provenance, permissions and CI results before merging.

## GitHub Actions updates

Dependabot understands release-tag comments beside pinned action SHAs, but it does not maintain this repository's custom [action lock](../.github/actions-lock.json). An action update is intentionally blocked by the policy until its lock entry is updated.

1. Review the proposed upstream release, changelog, commit and permissions.
2. Keep the exact 40-character commit SHA and matching release-tag comment in every affected workflow or action.
3. Replace the old action SHA and release tag in `.github/actions-lock.json`. Remove obsolete entries only if the old pin is no longer referenced. Do not trust a tag or SHA supplied by the PR without verifying it against the upstream release.
4. Run `make policy-test`, `make policy` and the normal checks. The trusted policy independently resolves the release to its commit and requires a published stable release at least 24 hours old, including security updates.
5. Commit the lock change to the update branch, then require the trusted policy status and CI to pass on the final PR revision.

If an urgent security fix is released less than 24 hours ago, review the exposure and mitigate safely while the enforced policy ages. Do not weaken or bypass the release gate.

## Other tooling

mise-managed tool versions and their lockfiles are not part of Dependabot's supported package ecosystems. Review these periodically, verify upstream releases and checksums, keep source/tool lockfiles in sync, and run the full quality and security suite. npm release tooling is covered through its package manifest and lockfile, not the mise tool inventory.

See GitHub's [Dependabot configuration reference](https://docs.github.com/en/code-security/reference/supply-chain-security/dependabot-options-reference) for supported options and [security update configuration](https://docs.github.com/en/code-security/how-tos/secure-your-supply-chain/secure-your-dependencies/configure-security-updates) for repository settings.
