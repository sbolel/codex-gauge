#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";
import { analyzeCommits } from "@semantic-release/commit-analyzer";
import { generateNotes } from "@semantic-release/release-notes-generator";
import semver from "semver";
import manifest from "../package.json" with { type: "json" };

const root = fileURLToPath(new URL("..", import.meta.url));
const config = manifest.release;
if (manifest.private !== true || config?.branches?.length !== 1 ||
    config.branches[0] !== "main" || config.tagFormat !== "v${version}" ||
    config.preset !== "conventionalcommits" ||
    config.plugins?.length !== 2 ||
    config.plugins[0][0] !== "@semantic-release/commit-analyzer" ||
    config.plugins[1][0] !== "@semantic-release/release-notes-generator") {
  throw new Error("Unsupported release configuration; expected the read-only planner plugins.");
}
const env = {
  PATH: process.env.PATH,
  HOME: process.env.HOME,
  GIT_CONFIG_NOSYSTEM: "1",
  GIT_CONFIG_GLOBAL: "/dev/null",
  GIT_TERMINAL_PROMPT: "0",
};
const git = (cwd, ...args) => execFileSync("git", ["--no-pager", "--no-replace-objects", ...args], {
  cwd, env, encoding: "utf8", maxBuffer: 32 * 1024 * 1024,
  stdio: ["ignore", "pipe", "inherit"],
});

export function stableVersion(value) {
  return typeof value === "string" &&
    semver.valid(value) === value && semver.prerelease(value) === null &&
    !value.includes("+");
}

// Use the official semantic-release analyzer and release-notes generator rather
// than its full runner, which unconditionally installs unused publishing deps.
// Only read-only Git commands are permitted here; no remote or credentials.
export async function planRelease(source = root, releaseCommit) {
  if (releaseCommit !== undefined && !/^[a-f0-9]{40}$/.test(releaseCommit)) {
    throw new Error("Expected an exact release commit");
  }
  const main = git(source, "rev-parse", "--verify", `${releaseCommit ?? "refs/heads/main"}^{commit}`).trim();
  const tipTags = releaseCommit === undefined ? [] : git(source, "tag", "--points-at", main, "--list", "v*")
    .trim().split("\n").filter(tag => stableVersion(tag.slice(1)));
  if (tipTags.length > 1) throw new Error("Multiple stable tags point at the release commit");
  const versions = git(source, "tag", "--merged", main, "--list", "v*")
    .split("\n")
    .filter((tag) => tag.startsWith("v") && stableVersion(tag.slice(1)) && !tipTags.includes(tag))
    .map((tag) => tag.slice(1));
  const previous = semver.rsort(versions)[0];
  const lastRelease = previous
    ? {
        version: previous,
        gitTag: `v${previous}`,
        gitHead: git(source, "rev-parse", "--verify", `refs/tags/v${previous}^{commit}`).trim(),
      }
    : {};
  const range = previous ? `${lastRelease.gitHead}..${main}` : main;
  // Git's NUL-separated format preserves multiline commit bodies without shell parsing.
  const records = git(source, "log", "-z", "--format=%H%x00%B", range).split("\0");
  records.pop(); // trailing record separator
  if (records.length % 2 !== 0) throw new Error("Malformed commit records");
  const commits = [];
  for (let index = 0; index < records.length; index += 2) {
    if (!/^[0-9a-f]{40}$/.test(records[index])) throw new Error("Malformed commit SHA");
    commits.push({ hash: records[index], message: records[index + 1] });
  }
  // The analyzer normally logs whole commit bodies. Keep them out of logs.
  const context = { commits, cwd: root, logger: { log() {} } };
  const type = await analyzeCommits(config.plugins[0][1], context);
  if (!type) {
    if (tipTags.length) throw new Error("Existing release tag does not match a release plan");
    return null;
  }
  const version = previous ? semver.inc(previous, type) : "1.0.0";
  if (!stableVersion(version)) throw new Error("Unsupported release version");
  if (tipTags.length && tipTags[0] !== `v${version}`) {
    throw new Error("Existing release tag does not match the planned version");
  }
  // The conventionalcommits preset independently formats references embedded
  // in subjects and BREAKING CHANGE text, even with linkReferences disabled.
  // Keep the existing local issue links, but never generate a cross-repo URL.
  const notes = await generateNotes({
    ...config.plugins[1][1],
    presetConfig: {
      formatIssueUrl({ host, owner, repository, issue }, reference) {
        if (!/^\d+$/.test(reference.issue) ||
            (reference.owner && reference.owner.toLowerCase() !== owner.toLowerCase()) ||
            (reference.repository && reference.repository.toLowerCase() !== repository.toLowerCase())) {
          return "";
        }
        return `${host}/${owner}/${repository}/${issue}/${reference.issue}`;
      },
    },
  }, {
    ...context,
    lastRelease,
    nextRelease: { version, gitTag: `v${version}`, gitHead: main },
    // Metadata for formatting notes only; the plugin makes no API calls.
    options: { repositoryUrl: "https://github.com/sbolel/codex-gauge.git" },
  });
  return { version, notes, previous };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const plan = await planRelease();
    if (plan) {
      console.log(`Proposed next release: v${plan.version}\nNo tag or release was created.`);
      console.log("\nRelease notes (review for sensitive information before sharing):");
      console.log(plan.notes);
    } else {
      console.log("No new release is required. No tag or release was created.");
    }
  } catch {
    console.error("Unable to calculate a release plan; verify the locked tools, local main and tags.");
    process.exitCode = 1;
  }
}
