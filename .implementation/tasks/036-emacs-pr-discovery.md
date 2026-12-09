# 036 — PR discovery via gh/glab

Slice 6 of `docs/emacs.md` §7. `sky-eye-review-pullreq`: base/head from the
PR/MR of the current branch (`gh pr view --json …` / `glab mr view --output
json`), and its title/description passed to `sky-eye analyze --context-file`.
Depends on 032. Pause first to verify both CLIs are logged in and their JSON
fields (see the doc's "to verify" list).
