# Pre-publication checklist

Making a repository public exposes more than its current working tree. Review the following before changing visibility or publishing a release. This checklist is for the maintainer, not an automatic publication action.

## Prevent accidental disclosures

- Run `make tools` to install the locked development and security tools, then `make install-hooks` to enable the repository-local staged secret scan and Conventional Commit message validator. The installer refuses to replace an existing hook configuration. Contributors must opt in in their own clones; local hooks are bypassable, so CI scanning is still required.
- Keep `.env`, credential files, signing material, and other private local files untracked. Commit only placeholder-only example files. `.gitignore` is not a substitute for scanning already-tracked files.
- Use environment variables or an appropriate secret manager for credentials. For GitHub Actions, use scoped repository or environment secrets only where actually needed; prefer GitHub's short-lived, least-privilege token. Never put secrets or raw signed-in Codex account responses in source, test fixtures, documentation, build arguments, logs, PRs, or release artifacts. Codex Quota itself does not require separate application credentials.
- Do not allowlist findings merely to get a green scan. Investigate potential matches privately.

## Audit the repository and its history

- Confirm that every remote branch and tag to be published is represented in the locally scanned refs. Fetch authorized refs and review the differences; the default branch alone is not sufficient.
- Run `make -k scan-secrets`. Gitleaks checks all locally reachable Git history, Git commit/tag messages, and the unignored working tree; TruffleHog performs a second Git-history scan with online verification disabled. Both suppress secret values in output. No scanner is proof that the repository is free of secrets.
- Manually review historical versions of the design notes, plans, fixtures and images across all intended refs. Check filenames, metadata and rendered content for private identifiers, credentials, local paths and account details. Cleaning the current files leaves earlier versions in Git history. Resolve any remaining exposure privately before publication. History changes require separate approval.
- Run `make audit-scanner-test` before an authenticated audit. The pinned scanner must produce a fresh empty JSON array for a harmless fixture. The audit passes only the minimum environment to the scanner and rejects missing reports, inconsistent exit codes and incomplete or duplicate inventory records.
- Run `make audit-remote` using an authorized GitHub CLI identity. It reads PR/issue titles, descriptions, comments, reviews, release metadata, available Actions logs and downloadable artifacts, and inventories GitHub attachment links. It marks unavailable logs, expired artifacts, and unreviewed attachments as gaps instead of declaring them clean. It does not follow arbitrary links or verify credentials externally.
- For an account that is not the active GitHub CLI login, select an already authorized owner account for only the command without changing the global login:

  ```sh
  GH_TOKEN="$(gh auth token -u sbolel)" make audit-remote
  ```

  Do not echo or share that token. Set `AUDIT_REPO=owner/repo` only to audit another repository you are authorized to access.

- Manually review any attachments, images, binary documents, release assets and artifact contents that text scanners cannot inspect reliably, including screenshot metadata. Confirm inaccessible or expired items were never public, or resolve the gap. If automation finds a potential secret, stop publication and review it privately.
- If a credential has ever been committed, rotate or revoke it before publication. History rewriting and removing remote artifacts or logs require a separate, explicitly authorized remediation plan; deleting a current file does not remove prior exposures.

## Verify release readiness

- Run `make -k prepublish` to run quality, security, workflow policy and remote audit targets. Resolve failures, gaps, and unreviewed findings before proceeding.
- Confirm the repository Actions allowlist permits the pinned `jdx/mise-action` version (or `jdx/mise-action@*` with GitHub's mandatory full-SHA pinning and the repository's 24-hour policy). Keep GitHub-owned actions enabled and do not allow all third-party actions.
- Review the actual GitHub CI and Workflow Policy checks for the exact candidate revision; a local green run does not establish a remote green run. Require the trusted workflow policy status and CI checks in the main-branch ruleset, configure private vulnerability reporting when available, and review the [security policy](../SECURITY.md) and [Code of Conduct](../CODE_OF_CONDUCT.md).
- Verify that [Actions event policies](https://docs.github.com/en/actions/concepts/about-actions-policies) permit the reviewed `pull_request_target` policy workflow for public PRs. Require the expected status publisher for `workflow-policy/immutable-pins`, an up-to-date branch, and owner review of workflow and policy changes. Recheck these controls after any visibility transition. Confirm that a PR targeting `main` is evaluated by the protected base checker for its current head. A different target must never publish that status.
- Check the release ZIP and checksum. Avoid publishing machine-specific configuration or unreviewed images; ad-hoc signing is not notarization.
- Before distributing binaries, run `make archive-check` to build in fresh staging, validate the bundle layout, verify the ZIP checksum and compare the extracted, signature-checked bundle with the original. This is a local packaging check. Separately verify protected tag creation on the approved main revision, provenance and the actual downloaded artifact. The current ad-hoc signature and same-job checksum provide no independent publisher identity. Plan Developer ID signing, hardened runtime and notarization separately for direct distribution.
- Explicitly approve the repository visibility change and any release publication only after the checks above are complete. Neither `make prepublish` nor the release-build workflow changes repository visibility or publishes a release.

## Semantic versioning

- Run `make release-plan` after fetching the intended main branch and release tags using the authorized Git identity. The command reads committed local main, not an uncommitted working copy or a feature branch. The manually dispatched **Release Plan** workflow provides the same read-only calculation from GitHub main.
- Semantic-release calculates a stable SemVer from release tags and Conventional Commits, and generates release notes for review. It uses the official semantic-release analyzer and release-note generator with pinned SemVer, and only reads Git history. The full semantic-release runner is intentionally not installed: its default publishing plugins bring in unnecessary, currently vulnerable dependencies. No remote is contacted and no tag, GitHub release or npm publication is created. The developer-only npm dependencies are pinned by `package-lock.json`; the explicit peer-dependency configuration prevents auto-installing the unused publishing runner.
- Until a release tag exists, semantic-release proposes the first release as `v1.0.0` if there is a release-triggering commit. The package manifest uses the `0.0.0-semantic-release` placeholder; the checked-in local build baseline in `VERSION` is not a release tag. Only establish a different initial baseline tag after verifying and explicitly approving the corresponding historical release.
- After reviewing the plan, complete the checklist above and confirm release authorization. A maintainer may then create the approved stable version tag on the exact reviewed main revision and push it. The **Release Build** workflow creates a version-matching macOS bundle, ZIP and SHA-256 checksum as artifacts; review and explicitly publish these separately if desired. No workflow publishes assets automatically. Local untagged builds use the version in `VERSION`.
