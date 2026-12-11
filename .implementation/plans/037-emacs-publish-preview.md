# Plan 037 — Publish preview buffer

Agreed with the user in conversation; the decisions are the design below.

## Behaviour

`sky-eye-publish` opens `*sky-eye publish*` instead of asking `y-or-n-p`.

- Header line: target (host, project, `!N`/`#N`, title) and the key bindings.
- Entries are `file:line` plus the comment text (with replies when
  `sky-eye-publish-include-replies`), in diff file order. Selected ones are
  `[x]`, unselected `[ ]`.
- A "Skipped" section lists comments left out by default, tagged
  `already published elsewhere` or `outside this diff`, dimmed. The same
  toggle puts one in (an outside-diff comment goes up as a general note naming
  `file:line`, as `C-u` did). `C-u` is removed.
- Keys: `n`/`p` entry, `d` toggle, `RET` visit the comment's file and line,
  `g` refresh, `C-c C-c` post drafts, `C-c C-s` post then submit, `C-c C-k`
  or `q` cancel.
- Refresh re-reads comments and the ledger and keeps toggles by comment id.
- Posting re-runs the checks and re-reads the comments; if the list changed
  since it was drawn it refreshes and refuses, so nothing unseen is posted.
- Checks that refuse publishing (already submitted, another request's ledger,
  pending review already on GitHub) run before the buffer opens and again on
  post.
- No second prompt: the buffer is the confirmation. `C-c C-c` just posts;
  `C-c C-s` continues into `sky-eye-submit`.

## Code (emacs/sky-eye-forge.el)

- `sky-eye-forge--preflight` (the checks and target lookup, returns a plist),
  `sky-eye-forge--candidates` (fresh records and a skip reason per id),
  `sky-eye-forge--post-drafts` (the posting body of the old command).
- `sky-eye-publish-mode` (derived from `special-mode`) holds the state in
  buffer-locals: root, session id, toggle overrides, shown (id . text) list.
- Builders (`sky-eye-forge-gitlab-draft`, `-github-review`) are untouched.

## Tests

One ert test for `--candidates` (skip reasons, ledger exclusion) and one for
the buffer (default selection, toggle, refresh keeps toggles, `n`/`p`). No
network: preflight and posting are not exercised.

## Docs

`docs/emacs.md` §5 (prefix argument paragraph) and the publish section.
