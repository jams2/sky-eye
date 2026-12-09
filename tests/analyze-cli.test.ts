// `sky-eye analyze` (spec §16b): the one new behaviour is stateless output —
// pure JSON on stdout, no session file written. The pipeline itself is
// covered at its own layer. Spawns the real CLI at the integration boundary.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawnSync } from "node:child_process";
import type { Session } from "../src/types.ts";

const git = (repo: string, ...args: string[]) =>
  execFileSync("git", ["-C", repo, ...args], { encoding: "utf8" });

test("analyze prints only the session JSON and persists nothing", () => {
  const repo = fs.mkdtempSync(path.join(os.tmpdir(), "sky-eye-analyze-"));
  git(repo, "init", "-b", "main");
  git(repo, "config", "user.email", "test@example.com");
  git(repo, "config", "user.name", "Test");
  fs.writeFileSync(path.join(repo, "a.txt"), "one\ntwo\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-m", "base");
  git(repo, "checkout", "-q", "-b", "feature");
  fs.writeFileSync(path.join(repo, "a.txt"), "one\nTWO\nthree\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-m", "head");

  const bin = path.join(import.meta.dirname, "..", "bin", "sky-eye.js");
  const run = spawnSync(
    process.execPath,
    [...process.execArgv, bin, "analyze", "--base", "main", "--head", "feature", "--skip-analysis"],
    { cwd: repo, encoding: "utf8", env: { ...process.env, XDG_CONFIG_HOME: repo } },
  );
  assert.equal(run.status, 0, run.stderr);

  const session = JSON.parse(run.stdout) as Session; // throws on any stdout noise
  assert.match(session.id, /^[0-9a-f]{40}\.\.[0-9a-f]{40}$/);
  assert.equal(session.chapters.length, 1);
  assert.equal(session.chapters[0].files[0].file, "a.txt");

  const stored = fs.existsSync(path.join(repo, ".sky-eye"))
    ? fs.readdirSync(path.join(repo, ".sky-eye")).filter((f) => f.endsWith(".json"))
    : [];
  assert.deepEqual(stored, []);
  assert.match(fs.readFileSync(path.join(repo, ".gitignore"), "utf8"), /\.sky-eye/);
});
