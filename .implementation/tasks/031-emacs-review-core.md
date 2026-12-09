# 031 — Emacs interface, slice 1 (discarded prototype)

First slice of `docs/emacs.md` (§8 slice 1): create or reopen a review from
Emacs, list its chapters, and step through them in rendered chapter files
that any file-based annotation backend can annotate. Export (slice 2) and
create-with-progress / stale handling (slice 3) are later tasks.

Scope:

- `emacs/sky-eye.el` in this repo, no dependencies beyond Emacs built-ins.
- `sky-eye-review`: base/head prompt (completing from `GET /api/refs`),
  `POST /api/sessions`, server discovery per spec §16a.2.
- Session JSON read directly from `.sky-eye/<sessionId>.json`; the package
  never writes it.
- Chapter rendering to `.sky-eye/emacs/<sessionId>/<chapterId>.diff` with the
  line-number gutter, deterministic and idempotent (docs/emacs.md §3).
- Overview buffer (`tabulated-list-mode`) and chapter mode (`n`/`p`/`N`/`P`/`v`).
- Persistent local viewed state in a sidecar file.
- The four annotation function variables and the `c` command, with the
  region → `target` resolution from the gutter (docs/emacs.md §5, §7:
  spans clamp to the first file; backend errors surface as-is).

Out of scope: export, built-in backend, any write to sessions.

Done when: a user can create a review in Emacs, step through every chapter,
comment on a region through an adapter they supply, and restart Emacs without
losing annotations or viewed state. Test suite (ERT) plus a manual recipe in
the plan.
