# project-optimizer

[![CI](https://github.com/dean815/claude-project-optimizer/actions/workflows/ci.yml/badge.svg)](https://github.com/dean815/claude-project-optimizer/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

> [!IMPORTANT]
> This repo is archived and stays at 0.8.2. project-optimizer is now developed in
> [claude-quartermaster](https://github.com/dean815/claude-quartermaster). That repo is
> private for now, so the link may not open for you. This copy still installs and works,
> but it gets no more updates.

Brings new project directories to a well-configured baseline. The first time
Claude Code runs in a directory, the plugin offers to onboard it — tuning which
plugins and MCP servers load, writing or improving `CLAUDE.md`, checking directory
organization, and verifying GitHub configuration.

It always proposes a plan first and changes nothing without approval.

## How it works

```
SessionStart hook  ──▶  record lookup    ──▶  not onboarded here?
   (read-only)              (~/.claude/)              │
                                                      ▼
                                          one-line offer, injected as context
                                                      │
                             ┌────────────────────────┼──────────────────┐
                             ▼                        ▼                  ▼
                        /onboard                  /skip              ignored
                             │                (declined/snoozed)   (nothing happens)
                             ▼
                   scan ─▶ classify ─▶ interview ─▶ plan ─▶ approve ─▶ apply
```

The hook is strictly read-only: it never creates, modifies, or deletes anything.
Only the skills write, and only after approval.

## Components

| Component | Purpose |
|---|---|
| `hooks/hooks.json` | Registers the SessionStart hook |
| `scripts/session-start.sh` | Read-only offer. Silent for known or noise directories |
| `scripts/scan-project.sh` | Deterministic project scan, emits JSON |
| `scripts/archive-preflight.sh` | Inventories every store holding project state; reports what archiving would destroy |
| `scripts/registry.sh` | Reads and writes each project's record |
| `scripts/lib-record.sh` | Maps a directory to its record file; shared by the hook and `registry.sh` |
| `skills/onboard/` | Scan, interview, plan, apply |
| `skills/audit/` | Read-only gap report; batch mode ranks many projects |
| `skills/archive/` | Retire a project without orphaning its state |
| `skills/skip/` | Records a directory as declined or snoozed |
| `references/` | Archetypes, plugin scoping, CLAUDE.md template, GitHub checklist, layout checks, standing-workflow checklist format — shared by `onboard` and `audit` |

## Usage

```bash
/project-optimizer:onboard                    # onboard the current directory
/project-optimizer:onboard --area github      # only the GitHub checks
/project-optimizer:onboard --area surfaces    # only the cloud and multi-machine checks
/project-optimizer:onboard --area agents      # only the multi-agent instruction layout
/project-optimizer:audit                      # read-only gap report
/project-optimizer:audit --batch ~/claude     # rank every project under a root
/project-optimizer:archive                    # inventory, plan, then ask
/project-optimizer:archive --plan-only        # plan and stop, no prompt
/project-optimizer:skip                       # snooze the offer here (7 days)
/project-optimizer:skip never                 # never offer here again
```

The scripts run standalone too:

```bash
bash scripts/scan-project.sh ~/some/project           # full scan, includes GitHub
bash scripts/scan-project.sh ~/some/project --no-github
bash scripts/registry.sh list                          # every recorded project
bash scripts/registry.sh remove ~/some/project         # make the offer return
```

## What it covers

**Plugins and MCP servers** — writes a project-scoped `.claude/settings.json`
enabling what the project needs and disabling what it does not, judged from what
`claude plugin list` shows is installed. The plugin ships no list of plugin names. Your global setup
is never modified. MCP scoping matters more than plugin scoping: an MCP server
contributes full tool schemas to context, a plugin contributes a short description.

**Instruction files** — reads `CLAUDE.md`, `AGENTS.md`, the files they import and
`.claude/rules/` as one set, so a `CLAUDE.md` that only imports another file is not
mistaken for an empty one. Creates one where missing, using a template built around a single
test: would Claude get this wrong otherwise? Where a `CLAUDE.md` already exists, it
delegates to the `claude-md-management` plugin's `claude-md-improver` rather than
rewriting.

**Directory organization** — checks root clutter, scratch files, missing standard
directories, oversized tracked files, and `.gitignore` adequacy. Proposes moves;
never deletes.

**GitHub** — four categories: repo basics (description, topics, license, README),
hygiene files (`.gitignore`, no tracked secrets), collaboration config (branch
protection, PR and issue templates, CODEOWNERS), and automation (CI, Dependabot,
secret scanning).

**Agents** — a project is set up for more than one coding agent by default.
`AGENTS.md` is the shared source, read directly by Codex and Antigravity, and
`CLAUDE.md` imports it and keeps only what Claude Code alone understands. Changes
are additive: the agent already in use loads the same instructions afterwards.
The scan also gives a best-effort read of which agents have worked on a project.
See [references/agents.md](references/agents.md).

**Surfaces** — a project is rarely used from one place. Onboarding asks where it
mainly lives and where else it runs: a second machine, cloud sessions, scheduled
runs, an agent runner. A cloud session gets only what is committed and pushed, so
the scan reports what one would be missing: no remote, unpushed commits, Claude
config that is not in git, and MCP servers and plugins that exist only in your own
setup. See [references/surfaces.md](references/surfaces.md).

**Standing workflows** — your own checklist of what every project should be joined
to: an issue tracker, an agent runner, a shared instruction file. The plugin ships
no list. Write yours once as `workflows.json` and every scan checks each project
against it. See [references/workflows.md](references/workflows.md).

**Archiving always plans first.** A dry run is the default posture, not a flag:
every invocation inventories, plans, and presents before asking what to do. Dry
runs against real projects caught four cases where a project was about to be
called safe on evidence that did not support it — stale remote-tracking refs
trusted, in-sync branches flagged as local-only, a blocker asserting uniqueness
it had not verified, and only `origin` being checked when a backup remote held
the history.

**Archiving** — the reverse direction. A project holds state in several places:
working directory, conversation history (`~/.claude/projects/`, which nothing
else copies), the memory notes kept inside it, the folder's entry in Claude's own
config, git worktrees, the GitHub repo, any outside system your checklist
joins it to, and this plugin's registry.
Deleting the directory orphans the rest. `archive` inventories all of them,
reports what would be lost — unpushed commits, stashes, local-only branches,
worktrees with unsaved work, untracked credential files — and works in an order
where nothing is removed before its content is confirmed safe elsewhere.

Conversation history is located by the `cwd` recorded inside each transcript. The
encoded directory name cannot be reversed: hyphens in a project name are
indistinguishable from path separators.

## Trigger behavior

The hook fires broadly by design — better to offer once too often than to miss a
new project. It stays silent only for:

- The home directory itself, `~/Downloads`, `~/Desktop`, `~/.Trash`, `~/.claude`
- `/tmp`, `/private/tmp`, and system temp paths
- `node_modules`, `vendor`, `.venv`
- Session starts that are not a new session: compaction, `/clear`, a fork
- Cloud sessions, where nothing recorded would survive
- Any directory already recorded as `optimized`, `declined`, or actively `snoozed`

A git worktree is treated as its parent project: the offer names the parent, and
recording the parent silences every worktree of it.

The offer is one line and always asks before doing anything. Ignoring it costs
nothing — the session continues normally.

## State

One file per project in `~/.claude/project-optimizer/records/`, named after the
project folder:

```json
{
  "version": 2,
  "name": "thing",
  "remote": "github.com/you/thing",
  "status": "optimized",
  "archetype": "mcp-server",
  "updated": "2026-07-28T16:25:54Z",
  "snoozeUntil": 0,
  "answers": { "primaryLocation": "this-machine", "surfaces": ["cloud"] },
  "machines": {
    "my-laptop": { "path": "/Users/you/code/thing", "applied": true, "at": "2026-07-28T16:25:54Z" }
  }
}
```

Nothing is written into your projects to track them. The record lives only here.

`answers` is what you told onboarding about the project. A later run starts from
those and does not ask again.

### More than one machine

The folder name is the project's identity, so the same project on two machines
shares one record wherever the folder sits on each. To share records, sync the
state directory with whatever you already use, or point `PROJECT_OPTIMIZER_HOME`
at a folder that syncs. The plugin does no syncing of its own.

Sync the `records/` folder: one small file per project, each written atomically.
With Syncthing, give that folder an `.stignore` containing `*.json.*`, so the
temporary files from those writes stay on the machine that made them. If two
machines change one record at the same moment, Syncthing keeps the other version
as a `*.sync-conflict-*` file; the plugin only reads the record without that
suffix.

- A project onboarded on one machine gets **one** offer on the other. Onboarding
  there loads the first machine's choices and applies only the per-machine parts.
- A decline or a snooze applies to the project, on every machine.
- Two different projects with the same folder name are told apart by git remote.
- Without sync, each machine simply keeps its own records and asks once.

A `registry.json` from a version before 0.6.0 is moved into records the first
time a skill reads or writes a record, and kept as `registry.json.migrated`.
When a record for the same project already exists, for example one synced from
another machine, the two are merged: a machine that onboarded the project is
marked as applied, an onboarding or a decline beats a snooze, and between an
onboarding and a decline the newer one wins.

Statuses: `optimized` (done), `declined` (never ask again), `snoozed` (ask again
after `snoozeUntil`). Writes are atomic, and an unreadable record is set aside
and replaced rather than causing failures.

Set `PROJECT_OPTIMIZER_HOME` to relocate all state. The test suite uses this to
sandbox itself; without it, tests write fixtures into the real registry.

Your standing-workflow checklist, if you write one, lives in the same directory as
`workflows.json`. Start from `references/workflows.example.json`.

## Safety guarantees

- The SessionStart hook never writes anything
- No file is created or modified before an explicit approval
- Nothing is ever deleted — removal is always proposed, never performed
- No `git commit`, `push`, or history rewrite unless directly asked
- Repository visibility is never changed as a routine step
- Tracked secrets are reported, never auto-remediated: they need rotation first,
  and removing them from history is the user's decision
- Credentials are never written into any file, including `.mcp.json` and examples
- Archiving never touches Claude's state for a folder while a Claude session is
  running in it, and never purges before the copy is verified
- Archiving never deletes a GitHub repo (`gh repo archive` only), never deletes a
  project in an issue tracker, never `rm -rf`s a worktree, and never removes an original
  before verifying the copy

## Requirements

- `jq` — required by all three scripts
- `git` — for repository detection
- `gh`, authenticated — optional; GitHub checks are reported as skipped without it

## Installation

```
/plugin install project-optimizer --marketplace dean815/claude-project-optimizer
```

Local testing:

```bash
claude --plugin-dir /path/to/claude-project-optimizer
```

Plugin changes, including hooks, load at session start. Restart Claude Code after
editing hook configuration.

## Notes

Project-scoped `enabledPlugins` takes effect on the **next** session, not the
current one. Verify the intended set is active after restarting.
