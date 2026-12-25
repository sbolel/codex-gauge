import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { planRelease, stableVersion } from "../../release-plan.mjs";

test("strict stable SemVer excludes pre-releases, metadata and malformed versions", () => {
  assert.ok(stableVersion("1.2.3"));
  for (const value of ["v1.2.3", "1.02.3", "1.2", "1.2.3-alpha.1", "1.2.3+build", "garbage"]) {
    assert.equal(stableVersion(value), false, value);
  }
});

test("semantic-release calculates versions from isolated synthetic histories", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "quota-release-test-"));
  try {
    const git = (...args) => execFileSync("git", args, {
      cwd: directory,
      env: { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" },
      encoding: "utf8",
      stdio: ["ignore", "pipe", "inherit"],
    }).trim();
    git("init", "-q", "-b", "main");
    git("config", "user.name", "Release Test");
    git("config", "user.email", "fixture@example.invalid");
    git("commit", "--allow-empty", "-qm", "feat: initial feature");
    const baseline = git("rev-parse", "HEAD");
    assert.equal((await planRelease(directory)).version, "1.0.0");
    assert.equal(git("tag", "--list"), "");
    git("tag", "v0.1.7");
    // Choose the highest reachable stable version, not an unrelated or
    // prerelease tag, even when all stable tags share the same commit.
    git("tag", "v0.1.6");
    git("tag", "v9.0.0-rc.1");
    git("switch", "-qc", "other");
    git("commit", "--allow-empty", "-qm", "feat: unrelated feature");
    git("tag", "v99.0.0");
    git("switch", "-q", "main");
    const expectedTags = git("tag", "--list");

    for (const [message, expected] of [
      ["fix: repair feature", "0.1.8"],
      ["feat: new feature", "0.2.0"],
      ["feat!: breaking behavior", "1.0.0"],
      ["docs: explain feature", null],
    ]) {
      await t.test(message, async () => {
        git("reset", "--hard", baseline);
        git("commit", "--allow-empty", "-qm", message);
        const head = git("rev-parse", "HEAD");
        const result = await planRelease(directory);
        assert.equal(result?.version ?? null, expected);
        assert.equal(git("rev-parse", "HEAD"), head);
        assert.equal(git("tag", "--list"), expectedTags);
      });
    }
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});
