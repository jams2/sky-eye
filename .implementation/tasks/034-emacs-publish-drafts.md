# 034 — Publish Emacs comments to GitLab/GitHub as drafts

Slice 5 of `docs/emacs.md` §8. `sky-eye-publish-function` plus
`sky-eye-forge.el`: GitLab draft notes first, GitHub pending review second, via
`glab api` / `gh api` (no forge or ghub dependency). Local ledger of record id to remote draft id; once-only in this task.
Lines outside the PR's diff fall back to a top-level draft with `file:line`.

Pause before coding: resolve the "to verify" list in the doc (GitLab position
for deleted lines and ranges, GitHub old-side multi-line, jj head commit). Needs
real sandbox projects on both forges to verify, so no network calls are made in
tests; payload builders are pure functions with fixture tests.
