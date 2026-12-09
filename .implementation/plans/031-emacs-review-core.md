# Plan 031 — Emacs interface, slice 1

Implements task 031 against `docs/emacs.md` (design agreed with the user).
No server, schema or API changes; no new dependencies. The package is a pure
client of what spec §9.2/§10/§16a.2 already provide.

## Files

- `emacs/sky-eye.el` — package entry, customisation group, commands.
- `emacs/sky-eye-render.el` — session JSON → chapter file text, and the
  inverse (gutter parse). Pure functions, no buffers: this is where the tests
  concentrate.
- `emacs/sky-eye-test.el` — ERT tests and a small fixture session JSON.
- `docs/emacs.md` — update to match reality as decisions firm up.

## Rendering (sky-eye-render.el)

- `sky-eye-render-chapter (chapter)` → string: header (title, narrative),
  then per file slice a file heading and its hunks. Each line is
  `<old> <new> | <type char><text>` with fixed-width, right-aligned numbers
  and blanks where a side has no number (docs/emacs.md §3).
- Output depends only on the chapter, so the file is idempotent; skip the
  write when the content is unchanged so mtime and annotate's checksum fast
  path stay stable.
- `sky-eye-render-target (text beg end)` → target plist: parse the gutter of
  the first and last line of the region. Side is `new` unless the first line
  is a deletion. Region start inside the header or a file heading → error.
  End line clamps to the last line of the first file (the design's span rule).
- Hunk header lines (`@@ ... @@`) have no gutter numbers; a region that
  starts there resolves to the first numbered line below it.

## Session access

- Read with `json-parse-buffer` (plist/alist, arrays as lists); locate the
  repo root with `project-root`/`vc-root-dir` and the session at
  `.sky-eye/<id>.json`.
- Create: `url-retrieve-synchronously` POST to `http://127.0.0.1:<port>/api/sessions`
  with the `X-Sky-Eye` header (spec §4.2). Port from the §16a.2 probe over the
  exported scan range; if nothing answers, spawn detached `sky-eye serve` and
  poll briefly.
- Refs completion from `GET /api/refs`.

## Buffers

- Overview: `tabulated-list-mode`; columns title, files, lines, viewed,
  comments, mark. The comment count calls
  `sky-eye-annotations-function`; when unset, the column shows `-`.
- Chapter mode derives from `diff-mode`, read-only, visits the rendered file;
  `n`/`p`/`N`/`P`/`v`/`c` as in docs/emacs.md §4. Attention marks via margin
  `display` text properties applied on open (never written to the file, so
  the file stays deterministic).
- Viewed sidecar: `.sky-eye/emacs/<sessionId>/viewed.eld`, a list of
  `(chapterId . files)`; written on each toggle.

## Annotation interface

Four `defcustom`s of type `function`, all defaulting to nil
(docs/emacs.md §5). `c` signals `user-error` with a hint when
`sky-eye-annotate-function` is unset. Backend errors propagate unwrapped.

## What could break

- Gutter parse and the file-boundary clamp are the fiddly parts: tabs in
  source text, empty added lines, `\ No newline` markers, deleted/added whole
  files, binary slices (render a stub line; not annotatable).
- Chapter text containing something that looks like a gutter. The parser only
  trusts the first line of a rendered line, so source text can't spoof it.
- `diff-mode` assumes real diffs and may mis-fontify the gutter form; if so,
  derive from `special-mode`/`prog-mode` and apply faces ourselves. Decide at
  implementation, note in learnings.
- Server discovery duplicates the CLI's probe: keep the scan range in one
  place by reading the exported constant's value from the docs, not copying
  it silently. Flag if the two drift.

## Tests

ERT, run with `emacs -Q --batch -l emacs/sky-eye-test.el -f ert-run-tests-batch-and-exit`:

- render → parse round trip across a fixture chapter covering modify, add,
  delete, multi-file, no-newline marker (one table-driven test).
- Region → target: add line, del line, multi-line span, span across the first
  file's end (clamp), region in header (error).
- Idempotence: rendering twice yields identical text.

Network, `diff-mode` and tabulated-list code are verified by the manual
recipe, not unit tests.

## Manual recipe

1. In a repo with a feature branch, `M-x sky-eye-review`, pick base/head.
2. Overview lists chapters; `RET` opens one; `n`/`p` step; `v` marks viewed.
3. Set the four variables to an adapter, annotate a region, restart Emacs,
   reopen: annotation and viewed state are still there.

## Unknowns to settle with the user before coding

- None blocking. The `emacs/` layout (single file vs the split above) is a
  judgement call; the split keeps pure logic testable.
