import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { planRelease, stableVersion } from "../../release-plan.mjs";

test("release preparation binds the plan to a commit and resumes only its matching tag", async () => {
  const directory = await mkdtemp(join(tmpdir(), "gauge-release-resume-"));
  const git = (...args) => execFileSync("git", args, {
    cwd: directory,
    env: { ...process.env, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" },
    encoding: "utf8",
  }).trim();
  try {
    git("init", "-q", "-b", "main");
    git("config", "user.name", "Release Test");
    git("config", "user.email", "fixture@example.invalid");
    git("commit", "--allow-empty", "-qm", "feat: initial feature");
    const commit = git("rev-parse", "HEAD");
    git("commit", "--allow-empty", "-qm", "docs: update guide");
    await assert.rejects(planRelease(directory, "refs/heads/main"), /exact release commit/);
    assert.equal((await planRelease(directory, commit)).version, "1.0.0");
    git("tag", "v1.0.0", commit);
    assert.equal(await planRelease(directory), null);
    assert.equal((await planRelease(directory, commit)).version, "1.0.0");
    git("tag", "v9.0.0", commit);
    await assert.rejects(planRelease(directory, commit), /Multiple stable tags/);
    git("tag", "-d", "v1.0.0");
    await assert.rejects(planRelease(directory, commit), /does not match the planned version/);
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});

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
    const tracked = join(directory, "tracked.txt");
    const untracked = join(directory, "untracked.txt");
    const snapshot = async () => ({
      head: git("rev-parse", "HEAD"),
      refs: git("for-each-ref", "--format=%(refname) %(objectname)"),
      status: git("status", "--porcelain=v1", "--untracked-files=all"),
      remote: git("remote", "-v"),
      index: git("ls-files", "--stage"),
      tracked: await readFile(tracked, "utf8"),
      untracked: await readFile(untracked, "utf8"),
    });
    const commit = (...messages) => {
      git("commit", "--allow-empty", "-q", ...messages.flatMap(message => ["-m", message]));
      return git("rev-parse", "HEAD").slice(0, 7);
    };
    const assertPlan = async (version, lines) => {
      // Use deterministic plain text state to verify no Git or file writes.
      await writeFile(tracked, "modified but not committed\n");
      await writeFile(untracked, "untracked but not removed\n");
      const before = await snapshot();
      const plan = await planRelease(directory);
      assert.deepEqual(await snapshot(), before);
      if (version === null) {
        assert.equal(plan, null);
        return;
      }
      assert.equal(plan.version, version);
      assert.match(plan.notes, /^## \d+\.\d+\.\d+ \(\d{4}-\d{2}-\d{2}\)\n/);
      assert.equal(
        plan.notes.replace(/^(## \d+\.\d+\.\d+ )\(\d{4}-\d{2}-\d{2}\)/, "$1(DATE)"),
        [`## ${version} (DATE)`, "", ...lines, ""].join("\n"),
      );
      // Local issue links are allowed; generated cross-repository issue
      // links and compare links are forbidden. No external requests are needed.
      assert.doesNotMatch(plan.notes, /https?:\/\/[^\s)]+\/compare\//);
      for (const url of plan.notes.matchAll(/https?:\/\/[^\s)]+\/issues\/[^\s)]+/g)) {
        assert.match(url[0], /^https:\/\/github\.com\/sbolel\/codex-gauge\/issues\/\d+$/);
      }
    };

    git("init", "-q", "-b", "main");
    git("config", "user.name", "Release Test");
    git("config", "user.email", "fixture@example.invalid");
    git("config", "commit.gpgsign", "false");
    git("remote", "add", "origin", "https://fixture.invalid/gauge.git");
    await writeFile(tracked, "committed baseline\n");
    git("add", "tracked.txt");
    const initial = commit("feat: initial feature");
    const baseline = git("rev-parse", "HEAD");
    await t.test("initial release", () =>
      assertPlan("1.0.0", ["### Features", "", `* initial feature ${initial}`]));
    assert.equal(git("tag", "--list"), "");
    git("reset", "--hard", baseline);
    git("tag", "v0.1.7");
    // Choose the highest reachable stable version, not an unrelated or
    // prerelease tag, even when all stable tags share the same commit.
    git("tag", "v0.1.6");
    git("tag", "v9.0.0-rc.1");
    git("switch", "-qc", "other");
    commit("feat: unrelated feature");
    git("tag", "v99.0.0");
    git("switch", "-q", "main");

    const scenarios = [
      ["patch", ["fix: repair feature"], "0.1.8", ([hash]) =>
        ["### Bug Fixes", "", `* repair feature ${hash}`]],
      ["minor", ["feat: new feature"], "0.2.0", ([hash]) =>
        ["### Features", "", `* new feature ${hash}`]],
      ["bang breaking change", ["feat!: breaking behavior"], "1.0.0", ([hash]) =>
        ["### ⚠ BREAKING CHANGES", "", "* breaking behavior", "", "### Features", "", `* breaking behavior ${hash}`]],
      ["footer breaking change", [["feat: change format", "BREAKING CHANGE: old data removed."]], "1.0.0", ([hash]) =>
        ["### ⚠ BREAKING CHANGES", "", "* old data removed.", "", "### Features", "", `* change format ${hash}`]],
      ["documentation only", ["docs: explain feature"], null],
      ["chores only", ["chore: housekeeping"], null],
      ["mixed highest bump", ["fix: repair", "feat: new feature", "feat!: change format"], "1.0.0", ([fix, feat, major]) =>
        ["### ⚠ BREAKING CHANGES", "", "* change format", "", "### Features", "", `* change format ${major}`,
          `* new feature ${feat}`, "", "### Bug Fixes", "", `* repair ${fix}`]],
      ["local and cross-repo issue references", ["fix: repair feature (#42 and other/project#7)"], "0.1.8", ([hash]) =>
        ["### Bug Fixes", "", `* repair feature ([#42](https://github.com/sbolel/codex-gauge/issues/42) and other/project#7) ${hash}, references other/project#7`]],
      ["cross-repo breaking change text", [["feat: change format", "BREAKING CHANGE: see other/project#7."]], "1.0.0", ([hash]) =>
        ["### ⚠ BREAKING CHANGES", "", "* see other/project#7.", "", "### Features", "", `* change format ${hash}`]],
    ];
    for (const [name, messages, version, expected] of scenarios) {
      await t.test(name, async () => {
        git("reset", "--hard", baseline);
        const hashes = messages.map(message => commit(...[message].flat()));
        await assertPlan(version, expected?.(hashes));
      });
    }
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});
