# Plan 034 — Publish Emacs comments to GitLab/GitHub as drafts

Implements task 034 against `docs/emacs.md` §8. Reprioritised ahead of export:
writing a comment once is the main pain. **Status: built (`emacs/sky-eye-forge.el`). Decisions below were agreed with the
user; the marker/ledger-plist/reply-write-back ideas for pulling replies later
were deliberately left out.**

## Verified so far

- `gh` is logged in on github.com (scopes repo, read:org, gist). `glab` is
  logged in on `git.torchbox.com` (the work GitLab); gitlab.com has no token.
  Read calls (`glab mr list`) work. Both are v-current (glab 1.135.0).
- **GitLab** (docs.gitlab.com/api/draft_notes, /discussions):
  - `POST /projects/:id/merge_requests/:iid/draft_notes` with `note` and a
    `position` hash: `position_type=text`, `base_sha`, `start_sha`, `head_sha`
    (from the MR's latest `/versions` entry: `base_commit_sha`,
    `start_commit_sha`, `head_commit_sha`), `old_path`, `new_path`.
  - Line target: added line → `new_line` only; removed line → `old_line` only;
    **unchanged (context) line → both `old_line` and `new_line`**; multi-line →
    `position[line_range][start|end]` each with `line_code`
    (`<sha1 of path>_<old>_<new>`), `type` (`new`/`old`, omitted for unchanged)
    and `old_line`/`new_line`.
  - Drafts are visible only to the author until published.
  - **Submitting a review** (the web UI's summary + Comment / Request changes /
    Approve dialog) maps onto
    `POST …/draft_notes/bulk_publish` with `note` (the summary), `internal`,
    `reviewer_state` (`reviewed` = Comment, `requested_changes` = Request
    changes) and `ids` (publish only ours; an empty list publishes none and only
    sets the state/summary). **Approve is separate**:
    `POST …/merge_requests/:iid/approve` (optional `sha` guard), called after
    the publish. Request changes needs permission (Premium+ to block merging);
    GitLab falls back to `reviewed` and returns 204 with no warning, so the
    result is read back from the MR's reviewer state.
  - `git.torchbox.com` runs GitLab **19.6.2**, which documents these parameters.
    My earlier claim that GitLab has no summary field was wrong.
  - Wrong SHAs hit a known GitLab bug (issue 296829), so SHAs come only from the
    MR's latest version.
  - `glab mr note draft create` exists but is EXPERIMENTAL, so use `glab api`.
- **GitHub** (docs.github.com/rest/pulls/reviews):
  - `POST /repos/:o/:r/pulls/:n/reviews` with no `event` creates a PENDING
    review; `comments[]` take `path`, `body`, `line`, `side` (LEFT = deletion,
    RIGHT = addition/context), `start_line`, `start_side`; `commit_id` pins the
    commit (defaults to the PR's latest).
  - **Only one pending review per user per PR**, and the REST create-comment
    endpoint makes a *submitted* standalone comment, not a pending one.
    Appending to an existing pending review needs GraphQL
    (`addPullRequestReviewThread`), so a second publish is the hard case.
  - Submitting is `POST …/reviews/:id/events`; we never call it: the user
    submits in the web UI.

## Design

- `emacs/sky-eye-forge.el`. Pure builders (fixture-tested, no network):
  - `sky-eye-forge-gitlab-draft (record mr-refs line-info)` → draft-note body;
  - `sky-eye-forge-github-review (records head-sha)` → review body.
  Thin shell layer that calls `glab api` / `gh api` with `--input -` JSON.
- **Record → location.** Records carry `(file side line end-line)`. Context-line
  anchoring needs both line numbers, so the builder looks each line up in the
  session's hunks (`oldLine`/`newLine` are there). This is only valid when the
  session range equals the MR's range:
  - **Guard:** before publishing, compare the session's `head` with the
    MR/PR head SHA and the session `base` with the MR's merge base
    (GitLab `diff_refs`, GitHub PR `base.sha` via merge-base). Mismatch →
    refuse with a message naming both, and suggest `sky-eye-review-pullreq`
    (task 036) which uses the PR's own range. This also guarantees every
    comment line is inside the MR diff, so no diff parsing in Elisp.
- **Which forge, host and project (configurable).** Every `glab api` / `gh api`
  call passes `--hostname` and an explicit, URL-encoded project path, never the
  CLIs' defaults or `:fullpath` placeholders (glab's default host here is
  `gitlab.com`, and ssh aliases make the remote URL unreliable). Resolution
  order, first hit wins:
  1. `sky-eye-forge-target`, a plist `(:forge gitlab|github :host "…" :project
     "group/repo")`, meant for `.dir-locals.el` per project; any key may be
     omitted and falls through.
  2. `sky-eye-forge-host-alist`, mapping a remote's hostname (or ssh alias) to
     `(FORGE . API-HOST)`, e.g. `(("gitlab-work" gitlab . "git.torchbox.com"))`;
     set once globally.
  3. The defaults: remote `sky-eye-forge-remote` (default `origin`) parsed from
     its URL (ssh `git@host:path.git`, `ssh://`, `https://`); host
     `github.com` → github, anything else → gitlab with that host.
  Then `glab auth status --hostname H` / `gh auth status --hostname H` is checked
  up front and a not-logged-in host is reported before anything is sent.
- **Finding the MR/PR:** for the resolved forge/host/project, the open MR/PR
  whose source branch is the checked-out branch:
  `glab api --hostname H "projects/<enc>/merge_requests?source_branch=B&state=opened"`
  / `gh api --hostname H "repos/O/R/pulls?head=OWNER:B&state=open"`. More than one
  match → completing-read; none → error naming the branch.
- **Ledger:** `.sky-eye/emacs/<session>/published.eld`, an alist of
  record id → remote id (GitLab draft note id / GitHub review id), with the
  forge, project and MR/PR number so a ledger for another MR is ignored.
- **Two steps, matching both forges' model.**
  - `sky-eye-publish` creates the drafts (nothing visible to others).
  - `sky-eye-submit` submits the review: a summary buffer (commit-message style,
    `C-c C-c` to continue, empty = no summary), then an action prompt
    (Comment / Request changes / Approve). GitLab: `bulk_publish` with
    `ids` = our drafts from the ledger + `note` + `reviewer_state`, then
    `approve` if chosen. GitHub: `POST …/reviews/:id/events` with `event` and
    `body`. `sky-eye-publish` offers to continue straight into `sky-eye-submit`.
  - A summary never goes out with drafts alone, because on GitLab a position-less
    draft is just another comment, not the review summary.
- **Command (publish):** `sky-eye-publish` collects open (not resolved) records from
  `sky-eye-annotations-function`, drops already-published ones, shows a count
  and target (`3 comments → afc/afc-wagtail!1605`) and asks `y-or-n-p`, then
  posts. Reports remote ids; nothing is submitted/published.
- Replies are **not** sent by default (`sky-eye-publish-include-replies`, nil);
  when on, they are appended to the draft's text as a quoted thread. Neither
  forge can reply into a draft that does not exist yet.

## What could break

- GitHub second publish: **refuse** while a pending review exists, telling the
  user to submit or discard it (decided).
- **`glab` hangs after printing when run from a directory that is not a GitLab
  repo** (its post-command governance check, cached per directory in
  `~/.config/glab-cli/minder-prompt.json`, never completes). Seen here from
  `~/projects/sky-eye` (GitHub remote); from a GitLab clone it exits in <1s.
  So every `glab` call runs with `default-directory` = the repo root being
  reviewed, with a process timeout, and a hung process is killed (SIGKILL; it
  ignores SIGTERM).
- A comment on a line removed by a later rebase: guard above covers it by
  requiring the same head.
- Rate limiting on many comments: GitLab drafts are one call each; add a short
  pause only if a real 429 shows up.
- Wrong host: a repo whose remote is an ssh alias would silently hit
  `gitlab.com`; the up-front auth check plus the confirmation prompt (which names
  host and project) catch it.
- jj working-copy head has no commit the forge knows → refuse unless the
  pushed bookmark's commit equals the session head (not tested; `jj` absent).

## Tests

- Target resolution (pure): ssh/https/`ssh://` remote parsing, alias lookup,
  dir-local override precedence.
- Pure builders on fixtures: added / removed / context line, multi-line range on
  each side, file-level fallback, GitHub LEFT vs RIGHT and `start_side`.
- Ledger round-trip and "already published" filtering.
- Guard: mismatched head/base refuses.
- No network in tests. One manual end-to-end per forge (below).

## Manual verification

Targets (agreed): GitLab `git.torchbox.com/joshua.munn/agent-sandbox!1` (open,
`feature/agent-sandbox` → `main`; clone `~/projects/claude-sandbox`), GitHub
`jams2/py-svg-hush#14` (merged; head `da84009`, base `fe2ffd9`, both present
locally). Use throwaway `git worktree`s in `/tmp` for the heads, removed
afterwards, so the user's working trees are untouched. Drafts only, deleted
afterwards; confirm that GitHub accepts a pending review on a merged PR.


1. `M-x sky-eye-publish` on a branch with an MR → draft notes appear in the MR
   (visible only to you), on the right lines including a deleted line and a
   range.
2. Re-running publishes nothing new.
3. Clean up with `glab mr note draft delete` / discard the GitHub review.

## Verification result

Live, with throwaway `/tmp` worktrees and synthetic records (the user's annotate
database was not touched); every draft/pending review was deleted afterwards:

- **GitLab** `git.torchbox.com/joshua.munn/agent-sandbox!1`: target resolution,
  MR lookup by commit, range guard, confirmation, a single-line draft, a
  3-line range and the position-less fallback (`Makefile:9999`) all work; the
  resolved record is skipped; the ledger is written after each draft. GitLab
  echoed `line_code`s identical to the ones computed (`<sha1 path>_<old>_<new>`).
  This MR only adds files, so **removed and context lines are not verified on
  GitLab**.
- **GitHub** `jams2/py-svg-hush#14` (merged): a pending review accepts a merged
  PR; context, added, deleted (old side) and mixed ranges land on the right diff
  positions; the outside-the-diff record goes to `:extra` for the summary; a second
  publish is refused. For a pending review GitHub reports `position`/`diff_hunk`
  but null `line`/`side`/`start_line`, so a range's start is accepted but not
  visible until submitted.
- **Not verified live:** `sky-eye-submit` on either forge (it posts publicly),
  `reviewer_state` taking effect on GitLab 19.6.2, the request-changes fallback,
  approve, and jj.

Bugs found by the live runs: `nil` serialises as `{}` in `json-serialize`
(GitLab 400 on `old_line`), now omitted and covered by a serialised-output test;
a failure part-way used to orphan drafts, so the ledger is now written after
each draft and the error says how many exist.
