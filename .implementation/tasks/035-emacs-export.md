# 035 — Emacs Markdown export

Slice 4 of `docs/emacs.md` §6. `sky-eye-export-review` builds Markdown from the
backend's records plus the session JSON: header (repo, `base..head` commit ids,
date), per chapter title/narrative, per comment `path:line`, side, quoted diff
lines with context, text, author, replies, state. Prefix argument: all versus
open only. Output to a buffer, with options to save or copy.

Done when: an export of a session with open, resolved, replied and ghost-line
comments reads correctly with no access to the author's Emacs; the renderer is a
pure function with a golden test.
