# sky-eye

A local code review helper: turns a git/jj branch diff into a chaptered,
PR-style review — two-column diff split into readable ~50–100-line chapters
with narrative overviews, per-line attention marks, and content-anchored
comments that survive rebases. Runs entirely on your machine; no GitHub/GitLab
API, no auth, no server deployment.

## Install (local, no npm publish)

Requirements: **Node ≥ 22.6** and **git** (and/or **jj**) on PATH.

From a clone of this repo (anywhere on the target machine):

```sh
git clone git@github.com:MadhavM-117/sky-eye.git
cd sky-eye
npm run build        # bundles the frontend into src/public/dist
npm install -g .     # installs the `sky-eye` binary globally
```

Or straight from the remote in one step (npm packs it the same way — run
`npm run build` inside a clone first, or `dist/` won't be included):

```sh
npm install -g git+ssh://git@github.com/MadhavM-117/sky-eye.git
```

Updating: `git pull && npm run build && npm install -g .`

## Usage

```sh
cd your-project        # any git or jj repo
sky-eye                # detects the repo, starts the server, opens the browser
```

Not inside a repo → sky-eye exits with an error and no browser is opened.
All state lives in `.sky-eye/` inside the reviewed repo (session JSON,
config, logs) — never in the sky-eye install.

## Agent review loop

For driving a review from an AI coding session (any harness that can run a
shell), sky-eye has a small CLI loop: the agent — which knows *why* the
change was made — authors the chapter narratives and attention marks, you
review in the browser and submit, and the agent blocks until your comments
come back:

```sh
sky-eye review start [--base <ref>]     # create the session, print a JSON chapter TOC
sky-eye review narrate <id> --from <file|->   # bulk-write narratives + marks; opens the browser
sky-eye review wait <id> [--timeout N] [--json]  # block until the human submits the review
```

- `start` ensures a server for this repo is running (probing the same port
  range as `serve`, spawning one detached if needed) and does **not** open
  the browser yet. Without `--base` it uses the repo's default base; stdout
  is `{ sessionId, url, port, chapters: [...] }`. Re-running `start` on the
  same base..head clears the previous review round.
- `narrate` reads `{ "narratives": [{ "chapterId", "text" }], "marks"?:
  [{ "chapterId", "marks": [{ "file", "side", "line", "mark" }] }] }` from
  the given file (or stdin) and applies it as one atomic update, then opens
  the browser at the session.
- `wait` prints the session URL and re-prints it every ~30s, then blocks
  until you click **Submit review**. Default waits forever; `--timeout N`
  seconds exits with code 2 on timeout. Output is the submitted comments in
  readable text (`--json` for machine-readable). An empty submit means the
  review passed.

Agent-written marks are appended (`markSource: "agent"`) and never silently
discarded: chapters carrying them join the same confirm gate as edited
narratives on rerun/rechunk.

## Configuration

A ready-to-copy sample with all AI features enabled lives at
[`docs/config.sample.json`](docs/config.sample.json) (plain JSON — `"//"`
keys are comments; sky-eye ignores unknown keys).

Config is per-repo: `<repo>/.sky-eye/config.json` (inside the ignored
folder — keys never land in git/jj), optionally layered over a machine-wide
`~/.config/sky-eye/config.json` (`$XDG_CONFIG_HOME` respected) for defaults
and secrets you don't want to copy into every repo — the repo file wins per
field. Missing file or missing keys never block anything: LLM-powered
features are simply skipped and you get the purely local experience
(rule-based marks, "unanalyzed" chapters).

```jsonc
{
  // LLM tasks: `defaults` + per-task overrides (later keys win).
  "defaults": { "provider": "openai", "apiKey": "...", "model": "...", "baseUrl": "..." },
  "tasks": {
    "narrate":  { "model": "..." },   // chapter narratives + LLM attention marks
    "classify": { "model": "..." },   // per-line attention marks (LLM pass)
    "chunk":    { "model": "..." }    // semantic chapter grouping
  },

  // Second, separate classifier pass (built-in backends or exec hook).
  "classifier": {
    "builtin": "openrouter",          // OpenRouter decision-model API
    "model": "typesafe/jev-1.14",
    "apiKey": "...",                  // or env OPENROUTER_API_KEY, or llm defaults.apiKey
    "baseUrl": "https://openrouter.ai/api",
    "instructions": "...",            // per-line question override
    "criteria": { "risk": "..." },    // mark NAME → criteria description
    "timeoutMs": 30000,
    "fallback": true,                 // rules marks survive a failed run
    "debug": false                    // full request/response into classifier.log
  },

  // Extend the built-in rule-pass buckets (globs).
  "classifyRules": { "safePaths": [], "focusPaths": [] },

  // Chapter sizing.
  "review": { "targetLines": 75, "maxLines": 200 }
}
```

### LLM task options

Per task (`defaults` merged with `tasks.<name>`):

| Option      | Meaning                                                          | Default                     |
| ----------- | ---------------------------------------------------------------- | --------------------------- |
| `provider`  | `openai` (OpenAI-compatible), `anthropic` (native Messages API), or `claude-code` (runs each task through the `claude` CLI in print mode — uses your Claude subscription via `claude auth login`, no tokens in config) | `openai`                    |
| `apiKey`    | API key sent with the request                                    | —                           |
| `claudePath` | `claude-code` only: absolute path to the `claude` binary        | `claude` on `PATH`          |
| `model`     | Model name. **A task with no `model` is skipped.**               | —                           |
| `baseUrl`   | API base URL                                                     | `https://api.openai.com/v1` (openai) / `https://api.anthropic.com` (anthropic) |
| `command`   | Custom exec adapter instead of an API: shell command, request JSON on stdin, expects `{ "text": "..." }` on stdout. Wins over `provider`. | —      |
| `timeoutMs` | Per-call timeout                                                 | `120000`                    |

When `narrate` and `classify` resolve to the same adapter (same provider +
baseUrl + model after merging), they share one request; otherwise two calls.

### OpenRouter (OpenAI-compatible)

OpenRouter speaks the OpenAI chat-completions protocol, so it needs only
`baseUrl` + `model` + `apiKey`:

```jsonc
{
  "defaults": {
    "provider": "openai",
    "baseUrl": "https://openrouter.ai/api/v1",
    "apiKey": "sk-or-...",
    "model": "anthropic/claude-sonnet-4.5"
  }
}
```

Tip: put the key and baseUrl in `defaults` and pick models per task — e.g.
a fast model for `narrate`/`classify`, and `chunk` on the same model. If the
key is unset here, the classifier pass also falls back to the
`OPENROUTER_API_KEY` environment variable.

### Anthropic (native API)

Uses Anthropic's native `/v1/messages` endpoint:

```jsonc
{
  "defaults": {
    "provider": "anthropic",
    "apiKey": "sk-ant-...",
    "model": "claude-sonnet-4-5"
  }
}
```

No `baseUrl` needed for the public API; set it only for a proxy/gateway.

### Claude subscription (`claude-code` provider)

The `claude-code` provider runs each LLM task through the `claude` CLI in
print mode, so Claude **subscriptions** (Pro/Max) work via your existing
Claude Code login — no tokens in config, no expiry, refresh and rate-limit
handling done by the CLI:

```jsonc
{
  "defaults": {
    "provider": "claude-code",
    "model": "claude-sonnet-4-5"
  }
}
```

Requires the `claude` binary on `PATH` (or `claudePath` in the task config)
and a one-time `claude auth login`. API-key users and gateways should use
`provider: "anthropic"` instead.

**Migration:** `provider: "claude"` (the `@anthropic-ai/sdk` client, removed)
no longer exists — switch to `claude-code` for subscriptions or `anthropic`
for API keys. The `authToken` key and the `ANTHROPIC_AUTH_TOKEN` /
`CLAUDE_CODE_OAUTH_TOKEN` env vars were only read by it and are gone;

### Built-in classifier via OpenRouter's decision API

Separate from the LLM task above — a lightweight per-line decision-model pass:

```jsonc
{
  "classifier": {
    "builtin": "openrouter",
    "model": "typesafe/jev-1.14",
    "apiKey": "sk-or-..."        // or OPENROUTER_API_KEY env, or defaults.apiKey
  }
}
```

Everything else (`instructions`, `criteria`, `timeoutMs`, `fallback`,
`debug`) is optional — see the schema above.

To call typesafe's own API instead of going through OpenRouter, use the
`typesafe` backend (`POST https://api.typesafe.ai/v1/systemone`):

```jsonc
{
  "classifier": {
    "builtin": "typesafe",
    "model": "jev-1.14.0",       // optional; this is the default
    "apiKey": "..."              // or TYPESAFE_API_KEY env, or defaults.apiKey
  }
}
```

### What each LLM feature does

- **narrate** — a short narrative paragraph per chapter, generated eagerly
  when a session is built. Without it, chapters show as "unanalyzed".
- **classify (LLM)** — per-line attention marks beyond the rule pass.
  Without it you still get rule-based marks (test files, lockfiles, security
  keywords, etc.).
- **chunk** — semantic chapter grouping instead of the size-based heuristic.
- **classifier** — a second per-line pass that can override rule marks
  (never narrative/LLM marks).

### Analysing without a server

```sh
sky-eye analyze --base main --head HEAD [--skip-analysis]
```

Prints the analysed session JSON on stdout and exits: no server, no session
file. Progress goes to stderr. Meant for other clients (see `docs/emacs.md`).

### Checking your config

```sh
sky-eye check-config
```

Pings every configured LLM task (tasks sharing one adapter are pinged
once) and sends a synthetic one-line request through the classifier
backend; `classifyRules` / `review` are reported as parsed. Missing parts
show as *skipped* — matching runtime behavior; a configured part that
fails (bad key, dead endpoint, missing credentials) exits non-zero.
Read-only: writes nothing.

## Development

```sh
npm install
npm run build   # esbuild → src/public/dist
npm run check   # tsc --noEmit
npm test        # node --test tests/
```

Server code runs via Node's native type stripping (`node src/main.ts`) —
no build step for the server itself.
