# sky-eye — Emacs interface (design note)

Status: design agreed, not yet binding. Fold the decisions into
`docs/spec.md` and update this file to match reality.

An Emacs front end for the same chaptered review the web app shows: create a
review, step through its chapters, comment on the diff with the user's
annotation package, and export the result to hand to another person or agent.

## 1. Goals and non-goals

Goals:

- Create and step through a review entirely inside Emacs.
- Comment on any region of a chapter's diff with a pluggable annotation
  backend (the author's annotate.el is the first, but is not shared or
  required).
- Publish the comments to the pull/merge request as draft (pending) review
  comments, so they are written once. GitLab first, GitHub second.
- Export a self-contained review for a human or an agent.

Non-goals:

- Syncing comments with the sky-eye web UI. A review done in Emacs lives in
  Emacs (and, once published, on the forge).
- A built-in annotation backend. The package ships none.
- Re-implementing chunking, classification or narration in Elisp, for now.
- Forge's own comment support: forge has no inline review comments and the
  maintainer closed the request as not planned (magit/forge#75, 2026-09-22).
  The `gh` and `glab` CLIs supply PR discovery, auth and the API calls.

## 2. Division of labour

The Node side owns everything that needs the VCS CLIs or the LLM: building the
diff, chunking it into chapters, marks, narratives. The Emacs package owns
presentation, comments and publishing.

- **Analyse:** `sky-eye analyze --base X --head Y` (a new, stateless
  subcommand) prints the analysed session JSON on stdout and exits: no server,
  no ports, no browser, nothing persisted by Node. The package runs it with
  `make-process`, asynchronously, with a progress indicator in the mode line.
  A prefix argument asks for the full LLM pipeline, otherwise rules-only.
- **Store:** the package keeps its own copy of the session under
  `.sky-eye/emacs/<sessionId>/session.json`, separate from the web app's
  `.sky-eye/<sessionId>.json`. Re-running analyse for a range that already has a
  copy asks before replacing it, so the prefix argument is never silently a
  no-op.
- **Local state:** viewed state and the publish ledger (section 8) are sidecar
  files beside the session copy. Viewed state is per file (`viewed.eld`: the
  viewed files of each chapter); a chapter counts as viewed when all its files are,
  as in the web app.

## 3. Views

Head must be checked out (git or jj working copy); the package refuses
otherwise, and checks the working-tree file against the session's head
before drawing anything, warning when it has drifted.

### 3.1 Real-file view (default)

A chapter opens the real file at head, so syntax highlighting, eglot, xref and
file-attached annotation backends all work.

- Unchanged regions are folded away with `invisible` overlays (with a `...`
  marker, as hideshow does), leaving each hunk's range and context lines.
- Added lines are marked with `+` in the left margin; a `diff-added` tint is off by
  default (`sky-eye-view-highlight-additions`) so syntax highlighting and the active
  region stay readable. Deleted ghost lines are always tinted. Attention marks go in the margin too.
- Removed lines are ghost lines: `before-string` overlays in `diff-removed`
  face at the point where they were removed. They are display-only, not buffer
  text, so they cannot be annotated directly. A comment made on a ghost line
  anchors to the next real line and records `:side old` with the old line
  number.
  Only the first `sky-eye-view-max-ghost-lines` (6) of a block are drawn, followed by
  a `... N more deleted lines` line, because Emacs cannot scroll partway into one
  tall string (a 76-line block made the scroll wheel and `C-v` stall); `C-c C-d`
  shows the whole block in another window.
- A chapter spans files, so a side window shows the narrative, a hunk list
  (`2/5`, `f.ts:10-24`) and the viewed toggle. `n`/`p` jump between hunks
  across the chapter's files; chapter stepping has its own keys.
- A slice with no head-side file (a wholly deleted file, a binary file) has
  nothing to open; it uses the generated view below, shown beside the real
  files. The side window lists every slice with its status (`D g.txt`), so
  deletions are always visible.

### 3.2 Generated slice file (deleted and binary files only)

Each chapter is rendered to a real, deterministic file, for example
`.sky-eye/emacs/<sessionId>/<chapterId>.chapter`, and visited read-only. The
content is a pure function of the chapter, and the chapter id is a content
hash (spec §8), so re-rendering is idempotent and annotations survive an Emacs
restart. A rechunk or refresh that changes a chapter produces a new file.
The file is only rewritten when its text changed.

The `.chapter` extension maps to `sky-eye-chapter-mode` through
`auto-mode-alist`, so a chapter reopened by a backend (for example from an
annotation list) gets the same keys and faces. The session and chapter ids are
recovered from the file path.

Real files, not synthetic buffers, because most annotation packages (annotate.el
included) key annotations to `buffer-file-name`.

Each diff line carries a gutter with both line numbers:

    src/chunker.ts
      12  14 |  context
      13     | -removed
          15 | +added

The gutter makes a region resolvable to `(file, side, line)` from the text
alone: no text properties, no sidecar index. It also keeps exact-text anchors
unambiguous.

The major mode derives from `special-mode` and borrows `diff-mode`'s faces;
`diff-mode` itself keys on lines starting with `+`/`-`, which the gutter form
never does. A header
shows the chapter title, narrative and `n/N`. Attention marks (`focus`,
`glance`, `safe`) show in the margin.

## 4. Buffers and commands

- `sky-eye-review`: prompt for base and head (completing from the repo's
  branches and recent commits), run `sky-eye analyze`, show the overview. For git
  the default base is the merge base of HEAD with the default branch (not that
  branch's tip), because that is what a merge/pull request diffs against and what
  publishing (§8) requires.
  On a branch with a pull request, `sky-eye-review-pullreq` takes both from it
  (section 7).
- Overview (`tabulated-list-mode`): one row per chapter in review-reading order
  with title, files, changed lines, viewed state (`yes`, `N/M` or empty) and
  strongest attention mark. `RET` opens the chapter, `v` toggles the whole
  chapter's viewed state, `Q` quits the review.
- Chapter files are real files in `sky-eye-view-mode`, a minor mode, so plain
  letters stay free for editing. Keys, all under `C-c C-`: `n`/`p` next and
  previous hunk (across the chapter's files), `f`/`b` next and previous chapter,
  `v` toggle viewed for this file, `S-v` (`C-c C-S-v`) for the whole chapter, `z`
  fold or unfold the unchanged regions, `d` show all deleted lines above this line, `x` hide or show every deleted line
  (`sky-eye-view-hide-deleted` sets the default), `o` overview, `w` reopen the side panel, `c` comment on the region or
  line (`C-u C-c C-c` picks a deleted line, see §5), `q` quit the review.
- The side panel `*sky-eye chapter*` (visual lines) shows the position, title,
  narrative, and every file with its status, a `[x]`/`[ ]` viewed box and its
  hunks; files and hunks are buttons that open in the code window, never the
  panel's own window. The code window is tracked: the first one is the window that
  was selected, and every link, hunk jump, chapter step and `o` reuses it, closing
  any other non-panel windows, so the layout stays code | panel even if you split
  the frame in between. The file and hunk the selected buffer is showing are
  highlighted and the panel scrolls to follow. In the panel, `v` toggles the file on
  the line, `V` the whole chapter, and `q` quits.
- `sky-eye-open-session` lists stored reviews newest first as `head → base  subject
  [N chapters, age]` (branch names where the review was made from names, else the
  head commit's subject; a review started from a merge request is labelled
  `!1605 Title`, remembered in `meta.eld`). Identical descriptions are told apart by
  their short range.
- Quitting (`sky-eye-quit`) removes the chapter views, closes the panel and the
  overview and kills generated slice buffers. Stored reviews and viewed state are
  kept; `sky-eye-open-session` reopens one.
- A binary change does not appear in any chapter (the diff parser drops it), so
  it is not reviewable here.

## 5. Annotation interface

The package never touches a backend's storage. It resolves a region to a
target and calls function variables (`defcustom`, type `function`):

- `sky-eye-annotation-setup-function`: `(buffer)`. Called for each buffer a
  chapter shows (real files and generated slice files); the annotate.el adapter
  enables `annotate-mode` here.
- `sky-eye-annotate-function`: `(buffer beg end target)`. Bound to `C-c C-c`.
  `target` is a plist: `:session :chapter :file :side :line :end-line`. A comment
  on a deleted line arrives with `:side old` and `:line` the deleted line's number,
  while `beg`/`end` are the real line it is anchored to (ghost lines are overlay
  text, so point cannot sit on one). `C-u C-c C-c` asks which deleted line.
- `sky-eye-annotations-function`: `(chapter-or-nil)`. Returns records:
  `(:id :chapter :file :side :line :end-line :text :author :state :replies)`.
  `:state` is `open` or `resolved`; `:replies` is an optional list of
  `(author . text)`. The backend maps its own states onto these.
  `sky-eye-target-for-region` returns the location fields (and the owning
  chapter) for an existing annotation's region, so a backend need not
  re-derive them. Annotations live on the real source files, which the user may
  annotate for other reasons too, so a backend should tag the ones it creates
  here and filter on that tag (the annotate.el adapter uses a `sky-eye` tag, plus
  `old:N` for a deleted line).
- `sky-eye-annotation-list-function`: `()`. Optional; opens the backend's own
  browser (annotate.el: `annotate/list-project-annotations`).

Adapters live in the user's config. Nothing in the package names annotate.el.

Annotations belong to files, not to a review, so a comment made during one review is
still open when the next review of the same files is published. `sky-eye-publish`
therefore skips comments already published from any review of the repository (read
from every ledger) and comments whose lines are outside this review's diff; it says
how many. They are listed in the publish buffer (§8) under "Skipped" and can be
switched on there; an outside-the-diff comment then goes up as a general note.

Publishing resolves records against the review's own repository, not the repository
of the annotated file, and drops any record whose file is not in it (it reports how
many), because the backend holds annotations from every project.

## 6. Export

`sky-eye-export-review` builds Markdown from the records plus the session
JSON, so the backend never needs to know about hunks. It is meant for a reader
with no access to the author's Emacs, human or agent.

- Header: repo name, `base..head` as resolved commit ids, export date.
- Per chapter: title and narrative, then its comments in diff order.
- Per comment: `path:line` and side (new side by default), the quoted diff
  lines with a few lines of context, the comment text and author, replies as a
  quoted thread, state on the heading.
- A prefix argument chooses all comments versus open only. Output goes to a
  buffer, with options to save to a file or copy to the kill-ring.

JSON export can be added later if an agent loop wants it.

## 7. Starting a review from a pull request

`sky-eye-review-pullreq` reviews the merge/pull request that contains the
checked-out commit, using the forge's own range: its **merge base** to its head.
That is what the forge diffs, and what publishing (§8) requires. It is not the
target branch's tip, which can be ahead of the merge base (an integration branch
that has moved on, or a stacked request): a review based on the tip includes the
reverse of the target's newer commits and its line numbers do not match the
forge's.

- The request is found from the checked-out commit through the forge's API
  (`glab api` / `gh api`, via the target resolution in §8), preferring the one
  whose head is exactly that commit. The checked-out commit must be the request's
  head, else the command says what to fetch and check out.
- An existing review of the same range is reopened; a prefix argument runs the
  full LLM pipeline.
- Auth is whatever the CLIs are logged in with, so there is no forge or ghub
  dependency.
- `sky-eye-publish` offers to open the right review when its range check fails
  only on the base.
- Passing the request's title and description to `sky-eye analyze` as prompt
  context is not done yet (it needs `--context-file`, §16b of the spec).

## 8. Publishing to the forge

`sky-eye-publish-function` is a function variable like the annotation ones:
`(session records)`. The package ships `sky-eye-forge.el` with GitLab and
GitHub implementations (calling `glab api` and `gh api`). Payload builders are
pure functions.

Which forge, host and project to use is configurable, because one user may work
against several GitLab hosts (a company instance and gitlab.com) and ssh host
aliases hide the real host. Every call passes `--hostname` and an explicit
project path; the CLIs' defaults are never relied on. Resolution, first hit wins:

- `sky-eye-forge-target`: a plist `(:forge :host :project)`, intended for a
  project's `.dir-locals.el`; omitted keys fall through.
- `sky-eye-forge-host-alist`: remote host or ssh alias to `(FORGE . API-HOST)`.
- Defaults: the remote named by `sky-eye-forge-remote` (`origin`); `github.com`
  is GitHub, any other host is GitLab on that host.

The chosen host must be logged in (`glab auth status --hostname`, `gh auth status
--hostname`); this is checked before anything is sent, and the publish
confirmation names the host, project and MR/PR.

Records already carry `(file, side, line, end-line, text)`, the shape both APIs
take. Comments become **drafts** in a pending review:

- **GitLab:** draft notes on the merge request (text `position` with the
  diff refs from the MR's versions; `new_line`/`old_line`, and a line range for
  multi-line), then published in bulk when the user submits.
- **GitHub:** a review created without an `event`, which stays pending, with
  `comments[]` (`path`, `line`, `side`, `start_line`, `start_side`, `body`) and
  the head `commit_id`.

`sky-eye-publish` first opens a publish buffer listing the comments to post
(`file:line` and text, in diff order) instead of prompting. `d` toggles one in
or out, `n`/`p` step between them, `RET` visits it, `g` re-reads the comments
(keeping toggles), `C-c C-c` creates the drafts, `C-c C-s` creates them and goes
on to submit, `C-c C-k`/`q` cancels. Comments published elsewhere or outside the
diff sit in a "Skipped" section, off by default. The checks that refuse to
publish run before the buffer opens and again on posting; posting also refuses,
after refreshing, if the comments changed since the list was drawn. The drafts
are created by `sky-eye-publish`; nothing is visible to others until the
review is submitted, either in the web UI or with `sky-eye-submit`. Submitting
asks for a summary (a commit-message-style buffer) and an action, as the forges'
own dialogs do:

- **GitLab:** `bulk_publish` with `note` (summary) and `reviewer_state`
  (`reviewed` for Comment, `requested_changes`), publishing only our drafts;
  Approve is a separate `approve` call.
- **GitHub:** `POST …/reviews/:id/events` with `event` (COMMENT, REQUEST_CHANGES,
  APPROVE) and `body`.

Replies on a comment are not sent unless `sky-eye-publish-include-replies` is
set; then they are appended to the draft as a quoted thread.

The user can also look the drafts over and submit in the web UI instead. A local ledger
maps each record id to its remote draft id, so repeated publishes do not
duplicate; the first version is once-only, with edits and replies left for
later.

Both APIs reject comments on lines outside the PR's diff. Chapters show only
hunk lines plus context, so that is rare; anything else falls back to a
top-level draft comment with `file:line` in the text.

## 9. Decisions

- **Head checked out only.** No worktree handling.
- **Pending-review drafts are acceptable.** Nothing is posted straight away.
- **No forge or ghub dependency.** `gh`/`glab` provide the PR and the API.
- **GitLab first, GitHub second.**
- **Sessions in Emacs are the package's own copies** (section 2); the web
  app's sessions are never written.
- **Spans crossing a file boundary are clamped to the first file.** A region
  that runs past the end of its first file in a chapter resolves to that file's
  last line; `:end-line` never leaves the file in `:file`.
- **Backend errors are surfaced as-is.** Overlapping comments and any other
  refusal from the backend reach the user unchanged; the package does not
  retry or translate them.
- **Distribution:** this repo, as `emacs/sky-eye.el`.

## 10. To verify before building

- That `gh` and `glab` are logged in for the repos in use, and the exact JSON
  fields `pr view` / `mr view` return.
- GitLab: draft-note `position` for a comment on a deleted line, and for a
  multi-line range; behaviour when `head_sha` is stale.
- GitHub: `line`/`side` semantics for a multi-line comment on the old side.
- jj: a working-copy head has no commit id the forge knows; publishing needs
  the pushed bookmark's commit.

## 11. Slices

1. Prototype (task 031), discarded: kept under
   `.implementation/prototypes/emacs-031/` as reference until task 033 lands.
2. Done (task 032): `sky-eye analyze` and the async, store-owning client.
3. Done (task 033): real-file view with ghost deletions, the side panel and the
   annotation interface.
4. Publish drafts to GitLab, then GitHub, through `glab api`/`gh api` (task 034;
   reprioritised ahead of export).
5. Export (task 035).
6. Done (task 036, core): `sky-eye-review-pullreq`. Remaining: PR title/description
   as analysis context.
