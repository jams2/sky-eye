# Plan 032 — `sky-eye analyze` and the async Emacs client

Implements task 032 against `docs/emacs.md` §2. Replaces the discarded
prototype (task 031, `.implementation/prototypes/emacs-031/`); only ideas are
lifted from it, not files.

## Part A — Node: `sky-eye analyze`

### What exists

- `createSession` (store.ts:185) resolves refs, builds the diff, chunks, and
  ends with `writeSession`.
- `ensureAnalyzed` (analyze.ts:23) runs narrate/classify/ordering and ends with
  `persistSession`. `narrateChapter` and `orderChapters` already mutate the
  session in place without persisting; only the two wrappers write.

So no pipeline logic changes, only a seam for "don't persist".

### Changes

- `store.ts`: split `createSession` into `buildSession` (everything up to the
  session object, no write, no existing-session lookup) and the existing
  function, which calls it then writes. Behaviour of the HTTP route is
  unchanged.
- `analyze.ts`: split `ensureAnalyzed` into `analyzeSession` (mutates, returns
  the session, no write) and `ensureAnalyzed` (calls it, then persists).
  `analyzeSession` takes an optional `onProgress(done, total)` called after
  each chapter is narrated.
- `src/analyze-cli.ts`: `analyzeCommand(args, root, kind)`. Parses `--base`,
  `--head`, `--skip-analysis`; builds, analyses unless skipped, prints the
  session JSON on stdout. Everything else (progress as `progress <done>/<total>`
  lines, warnings, errors) goes to stderr; stdout carries only the JSON so a
  client can parse it blindly. Non-zero exit with a one-line stderr message on
  failure.
- `main.ts`: dispatch `analyze` next to `review`/`check-config`, before the
  server starts. It runs the ignore-file upkeep (see questions), but never
  `serve`.
- Docs: a short spec §16b for the subcommand and its stdout/stderr contract;
  README mention.

### Tests

- One integration test in the style of `review.test.ts`: temp git repo,
  base+head commits, spawn `analyze --skip-analysis`; assert stdout parses to a
  session with chapters, stderr carries no JSON, and no `.sky-eye/<id>.json` was
  written. (The no-persist guarantee is the only new behaviour; pipeline
  behaviour is already tested at its own layer.)

## Part B — Emacs: the new async client

Fresh `emacs/sky-eye.el` (single file for now; split when it earns it).

- `sky-eye-review`: prompt for base and head (completing over `git for-each-ref`
  branches and recent `git log`; jj equivalents when `.jj` is present), run
  `sky-eye analyze` with `make-process`, async, mode-line progress from the
  stderr `progress` lines. A prefix argument omits `--skip-analysis`.
- Store: the JSON is written to `.sky-eye/emacs/<sessionId>/session.json`
  by the package. An existing copy prompts before replacing, so a prefix
  argument is never a silent no-op (the 031 bug).
- Overview: `tabulated-list-mode`, columns title, files, `+/-`, viewed, mark;
  viewed state in `viewed.eld` (list of chapter ids), as in the prototype.
- `RET` opens the chapter's first file at its first hunk with a plain
  `find-file` and `goto-line`; folding, ghost lines, the side window and hunk
  navigation arrive in task 033. This keeps 032 usable on its own.
- `sky-eye-open-session`: reopen a stored session offline.
- The four annotation function variables and `c` are deferred to 033, where the
  real-file buffer defines the target.

## What could break

- stdout pollution: any `console.log` in the pipeline would corrupt the JSON.
  Guard: the CLI redirects `console.log` to stderr for the duration of the run.
- The analysis path may write `.sky-eye/logs/` (classifier runs, spec §16.5);
  that is existing behaviour and stays, hence the ignore upkeep.
- Long analyses: Emacs must stay responsive and survive the process dying
  (sentinel reports the stderr tail).

## Questions to settle before coding

- **Ignore-file upkeep in `analyze`.** The package creates `.sky-eye/emacs/`,
  so `.gitignore` should cover `.sky-eye/` as `serve` ensures (spec §6). My
  recommendation: `analyze` runs the same idempotent upkeep. It edits the user's
  `.gitignore` as a side effect, which `serve` already does, so this keeps the
  two entry points consistent.
- A new CLI subcommand is an additive contract change (process.md pause
  trigger): confirming it here.

## Manual recipe

1. In a repo with a feature branch: `sky-eye analyze --base main --head HEAD
   --skip-analysis | jq '.chapters | length'`; confirm no new session file under
   `.sky-eye/`.
2. `M-x sky-eye-review`, pick base/head; Emacs stays responsive; the overview
   appears; `RET` opens the first changed file at the hunk.
3. `C-u M-x sky-eye-review` on the same range prompts before replacing.
