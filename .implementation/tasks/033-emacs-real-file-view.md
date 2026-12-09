# 033 — Emacs real-file chapter view

Slice 3 of `docs/emacs.md` §3.1. Make the real-file view the default and keep
the generated chapter file as the fallback.

- Open the real file at head (head must be checked out; verify the file against
  the session's head and warn on drift).
- Fold unchanged regions with `invisible` overlays; `diff-added` overlays and
  margin line numbers for added lines; ghost-line overlays for deletions.
- Side window: narrative, hunk list, viewed toggle; hunk-level `n`/`p` across
  the chapter's files.
- A comment on a ghost line anchors to the next real line with `:side old`.
- Slices with no head-side file (wholly deleted, binary) use a small generated
  read-only file shown beside the real files; the side window lists every slice
  with its status so deletions are always visible.

Done when: a chapter of modified, added and deleted-line hunks reads correctly in
the real file, comments land on the right lines (including ghost lines), and a
deleted file in the chapter is shown and commentable. Ghost-line placement and the fold ranges are pure
functions with fixture tests.
