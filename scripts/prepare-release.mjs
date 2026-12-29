import { appendFile, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { planRelease } from "./release-plan.mjs";

const [commit, directory, output] = process.argv.slice(2);
if (!/^[a-f0-9]{40}$/.test(commit) || !directory || !output) {
  throw new Error("Expected the exact release commit, payload directory and step output file");
}

const plan = await planRelease(undefined, commit);
if (plan) {
  const notes = plan.version === "1.0.0" && !plan.previous
    ? await readFile(new URL("../docs/release-notes-v1.0.0.md", import.meta.url), "utf8")
    : plan.notes.replace(/^(## [^\n]+) \(\d{4}-\d{2}-\d{2}\)$/m, "$1").trim() +
      "\n\nThe optional macOS ZIP is an ad-hoc-signed test archive. It uses neither Developer ID signing nor notarization.";
  await writeFile(join(directory, "release.json"), JSON.stringify({
    commit,
    version: plan.version,
    notes: notes.trim(),
  }), { flag: "wx" });
  await appendFile(output, `version=${plan.version}\nprevious=${plan.previous ?? ""}\n`);
}
