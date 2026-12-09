# Plan 033 — Emacs real-file chapter view

Implements task 033 against `docs/emacs.md` §3–5. Builds on 032 (async
client, own store, overview). Emacs-only; no Node, schema or API changes.

## Shape

A chapter is no longer a rendered buffer. Opening one:

1. checks the head is checked out and warns when a slice's file differs from
   head (`git diff --quiet HEAD -- <file>`; skipped for jj);
2. visits each slice's real file and turns on `sky-eye-view-mode` (a minor
   mode) in it;
3. shows the side panel (narrative, hunk list) and jumps to the first hunk.

Slices with no head-side file (deleted, binary) get a small generated
read-only file, `.sky-eye/emacs/<id>/<chapterId>-<n>.slice`, shown the same
way, so they stay commentable.

## Files

- `emacs/sky-eye-view.el` (new): the pure planner and the overlay code.
- `emacs/sky-eye.el`: current-chapter state, panel, open/step commands,
  annotation function variables, `c`, target resolution.
- `emacs/sky-eye-test.el`: fixture tests for the planner and target clamp.

## The planner (pure)

`sky-eye-view-plan (slice)` → plist from a slice's hunks, no buffers:

- `:ranges`, the visible new-side line ranges, one per hunk (first to last
  new-side line among its context/added lines), merged when they touch;
- `:added`, the list of added new-side line numbers;
- `:ghosts`, an alist from anchor line to the deleted lines `(old-line . text)`
  removed just before it. The anchor is the next new-side line after the run;
  a run at the end of a hunk with none after it anchors one past the last line.

Everything the overlay code draws derives from this, so it is testable on
fixtures.

## Overlays (sky-eye-view-mode)

All overlays carry `sky-eye-view` so disabling the mode removes them cleanly.
None touch buffer text, so files stay unmodified and annotation anchors stay
valid.

- **Fold:** each gap between visible ranges (and before the first / after the
  last) gets one overlay with a `display` string `... N unchanged lines ...`.
  `C-c C-z` toggles the folds off and on to read surrounding code.
- **Added lines:** an `:extend t` overlay with `diff-added` face; the left
  margin shows `+`.
- **Marks:** the attention glyph (`!`, `~`, `.`, or a custom name's initial)
  goes in the same two-column left margin; the strongest mark wins.
- **Ghost lines:** a zero-length overlay at the anchor line's start with a
  `before-string` of the deleted lines in `diff-removed` face, prefixed `-`.
  The overlay keeps the deleted lines in a property for the picker below.

## Navigation and keys

A minor-mode map (real files must keep plain letters free), all under `C-c C-`:
`n`/`p` hunk next/previous (across the chapter's files), `f`/`b` next/previous
chapter, `v` toggle viewed, `z` toggle folds, `o` overview, `c` annotate.
The panel buffer has `RET` to jump to the hunk at point. Viewed state and the
overview are unchanged from 032.

## Panel

`*sky-eye chapter*`, a side window (right, 40 columns): `n/N` position, viewed
flag, title, narrative, then every slice with its status marker and its hunks
(`f.ts:10-24`). Deleted and binary slices appear here too, so a deletion is
never invisible.

## Annotation interface

The four function variables from the design (§5) land here:
`sky-eye-annotation-setup-function`, `-annotate-function`,
`-annotations-function`, `-annotation-list-function`.

- `c` calls the annotate function with `(buffer beg end target)`; the setup
  function runs when the mode turns on in a buffer.
- Target: `:session :chapter :file :side :line :end-line`. In a real file the
  side is `new` and the lines come from buffer line numbers; `:end-line` clamps
  to the hunk range containing the start (the "stay in the first file/hunk"
  rule). In a generated slice file the lines come from the file's own gutter
  and the side is `old`.
- **Ghost lines are not selectable** (they are overlay text, point can never
  sit on them), so `C-u c` on a line that has ghosts first asks which deleted
  line, then calls the annotate function over the anchor line with
  `:side old` and the chosen `:line`. The user's adapter carries that through
  (annotate.el: an `old:N` initial tag).
- `sky-eye-target-for-region (buffer beg end)` is exported for backends'
  `annotations-function`: it recovers file, side, lines and the owning chapter
  for an existing annotation's region.

## What could break

- **Margins:** `left-margin-width` is per window and is reset when a buffer is
  shown in a new window; the mode re-applies it on `window-configuration-change`.
- **Overlay stacking:** the ghost overlay sits at the fold overlay's end
  boundary, which `display` replacement excludes; verified in a batch test with
  a gap immediately before a ghost anchor.
- **End-of-file ghosts:** a deletion at end of file anchors past the last line;
  the overlay goes at `point-max` with a leading newline when the file has no
  trailing newline.
- **Modified buffers:** if the file buffer is modified, line numbers drift;
  the mode refuses to apply and says so.
- **jj:** working-copy head, drift check skipped; untested here (`jj` absent).

## Tests

- Planner fixture test: modified hunk with context, a pure-deletion hunk, an
  end-of-hunk deletion, two hunks that merge, an added file.
- Target test: a span clamped to its hunk, and a generated-slice line resolving
  to `:side old`.
- Overlay behaviour (folds, ghosts, margins) is checked by a batch drive
  against a scratch repo and a manual recipe, not unit tests.

## Manual recipe

1. In the scratch repo (modified file, deleted file, added file): `M-x
   sky-eye-review`, `RET` a chapter.
2. The file shows only its hunks, added lines tinted, deletions as red ghost
   lines, folds between; the panel lists every slice including the deleted one.
3. `C-c C-n`/`C-c C-p` move between hunks and files; `C-c C-z` unfolds.
4. `c` on a line calls the annotate function; `C-u c` on a line with ghosts
   asks which deleted line.
5. `C-c C-f` moves to the next chapter and clears the previous file's overlays.
