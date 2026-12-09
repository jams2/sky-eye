# 032 — `sky-eye analyze` and the async Emacs client

Slice 2 of `docs/emacs.md`. Supersedes the HTTP/server-discovery code written
for task 031.

- Node: a stateless `sky-eye analyze --base X --head Y [--skip-analysis]`
  that runs the existing pipeline (build session + analyse, spec §8, §16) and
  prints the session JSON on stdout. It starts no server, binds no port, opens
  no browser and writes no session file. (`--context-file`, for PR context, is
  added by task 036.)
- Emacs: `sky-eye-review` runs it with `make-process`, async, with a mode-line
  progress indicator; the package stores its own copy at
  `.sky-eye/emacs/<sessionId>/session.json` and no longer reads or writes the
  web app's sessions.
- Re-running for a range that already has a copy asks before replacing it, so a
  prefix argument is never a silent no-op (the task 031 bug).
- Remove `sky-eye--request`, server discovery/start and `sky-eye-port-range`.

Done when: `M-x sky-eye-review` and `C-u M-x sky-eye-review` work with no server
running, stay responsive during analysis, and a node test covers `analyze`'s
output shape.
