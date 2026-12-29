# Release pipeline runbook

The pipeline defaults to read-only. **Leave the repository variable `GAUGE_RELEASE_PUBLISH` unset** until the maintainer separately approves activation. Use **Release Pipeline → Run workflow → main** to prepare a review artifact. Only an enabled push to protected `main` can invoke the publisher.

## Artifacts and trust boundary

- The release run waits for the existing CI workflow in the same run. On an enabled main push, the publisher also checks all four named CI jobs and GitHub's commit signature before it mints a write token.
- Preparation checks out the exact workflow SHA with a read-only token and verifies the action pin policy. It uses the locked release planner and rebuilds the test ZIP. On macOS it checks the extracted bundle layout, version, contents, signature and ZIP checksum before uploading the reviewed bytes.
- A separate read-only macOS job checks out the same SHA, recomputes the version and notes from trusted history with the locked planner, and compares the exact manifest bytes. It validates the ZIP layout, bundle identifier and version, thin ARM64 executable, ad-hoc signature, and asset checksums. The publisher matches the downloaded bytes to this job's digests before minting any App token. It runs the reviewed inline workflow script and treats downloaded material strictly as data.
- The source release contains GitHub's source archives and the two prepared assets. The ZIP filename identifies the macOS architecture and says `adhoc-test`. It uses neither Developer ID signing nor notarization.
- The first tag is `v1.0.0` if proposed by the locked planner. The pipeline uses the [reviewed first-release copy](release-notes-v1.0.0.md). Review the exact first candidate and history using the [publication checklist](PUBLISHING.md) before activation. Subsequent notes come from the locked planner, which uses the latest reachable stable tag. Preparation requires a published immutable release for the preceding tag.

## Configuration for a later approved activation

1. Create a dedicated private publisher App with only repository **Contents: Read and write** and GitHub's required **Metadata: Read**. Create a separate private configuration reader App with only repository **Administration: Read** and **Metadata: Read**. Install both for this repository only. Record the publisher's numeric App ID for the creation ruleset. The configuration reader has no tag bypass. Use separate fixture Apps and keys in a disposable test repository.
2. Create a `release` environment with exactly the `main` deployment branch, no tags, and no bypass. Store the publisher's client ID and private key as environment variable `GAUGE_RELEASE_APP_CLIENT_ID` and secret `GAUGE_RELEASE_APP_KEY`. Store the reader's client ID and private key as environment variable `GAUGE_RELEASE_CONFIG_APP_CLIENT_ID` and secret `GAUGE_RELEASE_CONFIG_APP_KEY`. Keep keys out of shell history, the checkout and CI logs. The owner can choose environment reviewers for activation testing. Routine automated releases require an environment without a per-release manual review gate.
3. Configure two active tag rulesets. Both target `Tag` and include all tag names (`~ALL`) with no exclusions.

   | Ruleset | Restrictions | Bypass |
   | --- | --- | --- |
   | Freeze all tags | Restrict updates and deletions | Empty |
   | Release App creates tags | Restrict creation | Only the dedicated App, using its numeric ID with `Integration` and `always` |

   The App exception belongs solely to the creation ruleset. A lightweight `vMAJOR.MINOR.PATCH` tag points to the exact GitHub-verified signed commit. Keep all existing main branch restrictions, approvals and required checks.

4. Enable immutable releases and read back the effective setting as an authorized admin. Verify both tag rulesets, their bypass actors, the environment branch filter, both App installations, the repo Actions policy and the candidate SHA. The workflow reads the effective setting with the configuration reader before minting the Contents write token, before release mutations, and at the final publication gate. Missing permission, an unavailable setting, or a disabled setting blocks the write.
5. Review the source, notes and artifact at the exact candidate SHA. Set `GAUGE_RELEASE_PUBLISH=true` only after explicit activation approval. Enabling the variable alone creates no release. Test the configuration in the disposable repository first.

[GitHub environment controls](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments) · [Ruleset API](https://docs.github.com/en/rest/repos/rules) · [Immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)

## Disposable repository acceptance

Use a private fixture repository, repository-only fixture Apps, and a synthetic feature commit signed using a disposable identity GitHub recognizes. Run the same workflow with these fixtures and repository-scoped test settings. Keep the production variable disabled.

- With publishing disabled, dispatch on `main`. Verify one version-matched artifact and no publisher job. Check that an ordinary push with publication disabled skips the release pipeline.
- Verify feature-branch and fork PR runs cannot prepare or publish releases. Deliberately fail a same-run CI job and verify publish is skipped. Verify a branch other than `main` and a tag cannot access the `release` environment.
- Confirm ordinary repository writers and a workflow token cannot create any tag. Enable publication only in the fixture. Verify a signed `main` push produces `v1.0.0` at its exact SHA, a published immutable release, the reviewed notes, and the advertised ZIP and checksum. Compare the published asset digests and verify the downloaded bundle. Confirm even the App cannot move or delete the fixture tag.
- Use controlled failures in an isolated fixture copy before draft creation, after the first asset, and before final publication. Retry the failed job with its original preparation artifact. Verify the matching draft resumes, matching assets are preserved, and a mismatched tag, draft body, or asset fails without replacement. Verify an exact immutable publication is accepted on retry.
- Check that validly checksummed non-ZIP bytes, a renamed Intel ZIP, and substituted version or notes fail independent review. Disable the fixture's immutability setting or revoke reader permission and verify the write token is never minted. Advance fixture main, change an uploaded asset, or disable immutability just before the final readback and verify the draft stays unpublished.
- Verify the SHA and check evidence for every publish job. Record scope, run links, retry evidence and effective settings for owner review.

## Retry and stop conditions

Push runs are serialized and do not cancel a running publisher. GitHub's default single pending slot can replace an older queued run with a newer one. The new run recalculates from protected main history, and each write checks that its source SHA is still the tip. Manual preparation is read-only and runs in a separate concurrency group.

For a transient failure, use **Re-run failed jobs** on the same run while the original artifact is available. The publisher accepts only its exact tag, matching draft metadata and exact asset digests. It stops on a changed main tip, a different draft, an unexpected asset or a conflicting tag. It does not retarget tags, replace assets, or alter existing releases. The tag freeze means even the release App cannot remove a premature tag. Stop and get separate maintainer approval if the artifact expired, the original asset bytes cannot be recovered, main advanced during an incomplete release, or settings drifted.

The final gate re-reads the draft, assets, tag, effective immutability and main tip before the publish request. GitHub exposes those reads and publication as separate API calls. A change after its last successful read can still race the publish request. Keep the tag freeze active, restrict release mutations to the publisher during activation, and record any unexpected publication state for owner review.

Disable future publication by unsetting the variable. Check for an active publisher before changing settings. If an immutable release needs correction, review and publish a new version.
