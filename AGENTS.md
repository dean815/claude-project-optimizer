# project-optimizer

A Claude Code plugin that onboards new project directories. The SessionStart
hook offers onboarding once per directory; the skills do the work.

## Commands

| Task | Command |
|---|---|
| Load for testing | `claude --plugin-dir .` |
| Scan a project | `bash scripts/scan-project.sh <path> [--no-github]` |
| Inspect state | `bash scripts/registry.sh list` |
| Reset a directory | `bash scripts/registry.sh remove <abs-path>` |
| Run tests | `bash tests/run.sh` |

## Architecture

Three layers, deliberately separated:

- `scripts/session-start.sh` — the hook. **Read-only by contract.** Decides
  whether to offer, never what to change.
- `scripts/scan-project.sh` — all deterministic detection, emitted as JSON.
  Facts live here so skills spend questions only on what a script cannot know.
- `skills/*/SKILL.md` — judgment. Reasons over scan JSON, proposes, applies.

State lives outside the repo at `~/.claude/project-optimizer/records/`, one file
per project, named after the project folder so machines that sync the directory
share it. `scripts/lib-record.sh` maps a directory to its record file and is
sourced by both the hook and `registry.sh`: never duplicate that rule. Nothing
is ever written into a project to track it. `session-start.sh` and `registry.sh` must canonicalize
paths identically (`cd … && pwd`) or entries silently never match.

The standing-workflow checklist is the user's data, not the plugin's. It lives in
the same state directory as `workflows.json`; `scan-project.sh` evaluates it and
`references/workflows.md` documents the format. The repo carries a generic example
only.

`references/` is shared by the `onboard` and `audit` skills. Moving a file there
breaks both — update the `${CLAUDE_PLUGIN_ROOT}/references/…` pointers in each.

## Gotchas

- **Hook and plugin changes require a full Claude Code restart.** Editing
  `hooks/hooks.json` or the hook script has no effect on the running session.
- **`claude plugin update` compares the version string, not the commit.** With
  `version` unchanged it reports "already at the latest version" and installed
  copies stay pinned at the sha they were installed from, however many commits
  the source has moved. Bump `version` in BOTH `.claude-plugin/plugin.json` and
  `.claude-plugin/marketplace.json` (they must match) or a fix never reaches
  anyone who installed from the marketplace — including you.
- **The hook is silent in cloud sessions and on `fork`.** A cloud session
  (`CLAUDE_CODE_REMOTE=true`) discards its home directory, so nothing recorded
  there survives. `fork` (`/branch`, `--fork-session`, backgrounding a chat) is not
  a new session. Neither can be triggered headlessly; `tests/run.sh` feeds the
  hook both directly.
- **A machine's name must not come from the network.** On macOS, `hostname`
  follows DHCP and reverse DNS, so a machine can be renamed mid-session (one was
  renamed after a camera on its network), and its records then stop matching it.
  `po_host` in `lib-record.sh` prefers `scutil --get LocalHostName`. Use `po_host`
  for every machine name; never call `hostname` directly.
- **Records may be synced between machines by the user's own file-sync tool.**
  Several machines can write the same records folder. Keep every write atomic,
  never rewrite a record whose content would not change, and merge rather than
  overwrite when two machines' decisions meet (see `migrate_legacy`).
- **The scan's read of which agents were used is an opinion.** `agents.likelyUsed`
  comes from each agent's own session history and commit co-author lines, which
  are per machine and incomplete. It may inform a plan and must never decide one.
  Tests point the three history stores at empty folders with
  `PROJECT_OPTIMIZER_CLAUDE_DIR`, `_CODEX_DIR` and `_GEMINI_DIR`.
- **The scan reads names from the user's own config, never values.**
  `surfaces.cloud` lists MCP server and plugin names from `~/.claude.json` and
  `~/.claude/settings.json`. Tests redirect both with
  `PROJECT_OPTIMIZER_CLAUDE_JSON` and `PROJECT_OPTIMIZER_USER_SETTINGS`.
- SessionStart also fires on `compact` and `clear`. The hook filters on
  `.source`; without that filter the offer re-injects mid-task. Verified: the
  payload really does carry `source` (alongside `cwd`, `session_id`,
  `transcript_path`, `hook_event_name`), and `claude -p "/clear"` produces two
  SessionStart events — `startup` then `clear` — from which the hook emits
  exactly once. `resume` is deliberately allowed through; only `compact|clear`
  are suppressed.
- Reaching each source for testing: `startup` is any normal run, `resume` is
  `claude -c`, `clear` is `claude -p "/clear"`. **`compact` has no headless
  trigger** — `/compact` as a prompt yields only `startup`, and auto-compaction
  needs a full context window. It shares the `compact|clear` branch that `clear`
  exercises, so it is covered by construction rather than observed.
- macOS ships neither `timeout` nor `gtimeout` — `run_bounded` falls back to a
  watchdog. Do not assume `timeout` exists.
- BSD `xargs -I` truncates its constructed argument at 255 bytes, silently
  breaking probes on long paths. Prefer a `while read` loop.
- Plugin `hooks.json` uses the wrapped form (`{"description", "hooks": {…}}`),
  not the flat settings form. The plugin-dev schema validator only understands
  the flat form and will report a false failure. Verified correct at runtime:
  Claude Code logs `Read hooks.json for plugin project-optimizer (enabled=true)`.
- **`${CLAUDE_PLUGIN_ROOT}` is NOT set in the Bash tool's environment.** It is
  expanded upstream — in `hooks.json` command strings, and by the Skill tool when
  it injects a `SKILL.md`. So the variable form is correct *inside* skills and
  hooks, and broken anywhere it reaches a shell unexpanded. A command failing
  with `/scripts/…: No such file or directory` (note the leading slash) means the
  variable was empty, which in practice means the text came from reading a file
  rather than from skill injection. Use repo-relative paths in prose and docs.

## Do not

- **Never put anything personal in this repo.** It is public and has to work for
  anyone who installs it: no names, emails, machine names, private paths, team keys
  or one person's tooling. A check that only one user needs belongs in that user's
  own `workflows.json`. That includes plugin names: `references/plugin-scoping.md`
  describes kinds of plugin and reads the installed set at run time. `tests/run.sh` guards the obvious cases.

- **Never interpolate a filename into a command string.** Filenames from
  `git ls-files` are untrusted — a repo can contain `a"; rm -rf ~; echo ".txt`.
  Read them as data (`while IFS= read -r -d ''`) and quote every use. This was a
  real vulnerability in `scan-project.sh`; `tests/run.sh` guards it.
- Never let the hook write anything. Its read-only contract is what makes firing
  broadly acceptable.
- Never put `die`/`exit` in a function called from a command substitution — it
  kills only the subshell and the caller continues with an empty value.
