---
name: onboard
description: This skill should be used when the user asks to "onboard this project", "onboard this repo", "optimize this project", "set up this project for Claude", "run project onboarding", "get this repo properly configured", or accepts the first-session onboarding offer emitted by the project-optimizer SessionStart hook. Scans the project, interviews only about what cannot be detected, then proposes a plan covering plugin/MCP scoping, CLAUDE.md, directory organization, GitHub configuration, and the user's own checklist of standing workflows. Use the audit skill instead when the user only wants a report and no changes.
argument-hint: "[path] [--area plugins|claude-md|layout|github|agents|surfaces] [--plan-only]"
allowed-tools: Read, Write, Edit, Bash, Glob, Grep, AskUserQuestion, Skill
---

# Project Onboarding

Bring a project directory to a well-configured baseline across seven areas: which
plugins and MCP servers load, instruction-file quality, directory organization,
GitHub configuration, the coding agents that work on it, every surface it is used
from, and the user's own standing workflows.

**The governing rule: propose a complete plan, change nothing until the user
approves it.** No file is written, no `gh` mutation is issued, and no registry
entry is recorded before explicit confirmation.

## Invocation

Default the project path to the current working directory when no path argument
is given, and use an **absolute** path everywhere. A project's record is named
after its folder, and the scripts work that out from the path they are given, so a
wrong or relative path records the wrong project. When the offer came from the hook, reuse the exact path
the hook printed rather than re-deriving it. When the hook says the session is
in a **worktree**, the path it printed is the parent repository — use that. Never
onboard a worktree directory itself; it is a scratch copy, and a record keyed to it
silences nothing for the project.

Planning first is the default and is not optional — the governing rule above is
the whole posture, and there is no flag that skips to acting.

- `--area <name>` — run only that area's checks and ask only that area's questions
- `--plan-only` — present the plan and stop without asking. For comparing
  several projects before deciding

Approval here is deliberately plain text rather than `AskUserQuestion`, unlike
the `archive` skill: an onboarding plan is a list of many small independent
items, and compressing it into four options discards the per-item detail the
user needs. Archive's choices are coarse dispositions, so structured options fit
there and not here.

## Workflow

### 1. Scan before asking

Run the deterministic scan first. It establishes most facts without spending a
question:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh" "<project-path>"
```

Pass `--no-github` to skip network calls when GitHub is out of scope or `gh` is
unavailable. Read the resulting JSON in full before proceeding.

Interpret the GitHub block carefully — three states, not two:

- `checked: false` — the probe did not run. **Unknown.**
- `reachable: false` — `gh` ran but the call failed or timed out. **Unknown**,
  not "no repo". Do not propose `gh repo create` against a repo that may exist.
- `exists: false` with reason `not a git repo` or `git repo has no remote` — the
  repo genuinely does not exist.

If the output has a top-level `error` key, stop and report it. Both scripts
require `jq`; proceeding without it produces guesses rather than facts.

### 2. Classify the archetype

Match the scan against the profiles in
`${CLAUDE_PLUGIN_ROOT}/references/archetypes.md`, following its stated
classification order. Each archetype carries a recommended plugin set, MCP
posture, CLAUDE.md skeleton, expected layout, and GitHub rigor level. The scan
emits `stack.hasBin` (separates `cli-tool` from `library`), `stack.hasDataDir`,
and `layout.sourceFiles` / `docFiles` / `contentFiles` specifically to
discriminate between them.

State the inferred archetype and let the user correct it, rather than asking them
to pick from a blank list. When signals are genuinely ambiguous, offer the two
best candidates.

**Three archetypes end the workflow early.** Recognizing them is the single
highest-value step here, because the hook fires in every unregistered directory
and many of those are not projects at all:

| Classification | Signal | Response |
|---|---|---|
| `empty` | `contentFiles == 0` | Nothing to onboard. Say so, offer `skip`. Stop. |
| `context-workspace` | `sourceFiles == 0` | Notes, not code. Offer `skip`, or at most a two-sentence CLAUDE.md. Stop. |
| `experiment` | Few commits, no README, no remote, scratch-shaped name | Smallest useful change set, or `skip` with a snooze. |

In each case say plainly why the full workflow does not apply. Do not assemble a
seven-area plan whose items are mostly "not applicable" — that wastes the user's
review attention and makes the tool feel indiscriminate.

Note that **absence of git is not itself a signal** of any of these. A directory
with `docker-compose.yml` and a few shell scripts is infrastructure that simply
was never initialized; classify it normally and propose `git init`.

### 3. Interview

Onboarding runs once per project, so cover every base. **There is no limit on
the number of questions.** The limit is on what may be asked: only what the scan
and the existing record cannot answer.

First read the existing record:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh" get "<absolute-path>"
```

Anything under `answers` was given before, possibly on another machine. Show it
as the default and ask for one confirmation. Do not ask those questions again.

**Onboarded on another machine.** When `appliedElsewhere` lists a machine and
`appliedHere` is false, this project was already onboarded there and the record
came across with the user's synced state. Do not start over:

- Skip every question the record answers. Ask only what is new on this machine.
- Present the recorded choices (archetype, answers, waived checks) as the plan's
  starting point, for one confirmation.
- Most of the work is already done, because shared config arrived through git.
  Plan only what is per machine: local settings, personal instruction files, and
  any standing-workflow check that fails here.
- If the user does not want it applied on this machine at all, invoke
  `project-optimizer:skip`. It marks this machine only.

Use `AskUserQuestion`, up to four questions per round, in as many rounds as it
takes. Ask in this order, and skip any the scan or the record already settles:

**Where it lives** (see `${CLAUDE_PLUGIN_ROOT}/references/surfaces.md`)

1. **Primary location** — where this project mainly lives and gets worked on:
   this machine, another machine, cloud sessions, or several equally. Name this
   machine using `surfaces.current.host`.
2. **Other surfaces** — everywhere else it is used: a second machine, cloud
   sessions, scheduled or headless runs, an agent runner that picks up issues.
   Allow several answers.
3. **What the cloud needs** — only when cloud is among the answers. Which of the
   `surfaces.cloud.userOnlyMcpServers` and `userOnlyPlugins` this project depends
   on. Most are irrelevant; let the user pick.

**Which agents** (see `${CLAUDE_PLUGIN_ROOT}/references/agents.md`)

4. **Agents used so far** — which coding agents have actually worked on this
   project: Claude Code, Codex, Antigravity, another. Allow several. Put the
   scan's read first as the suggested answer, taken from `agents.likelyUsed` and
   `agents.signs`, and say what it is based on. This is a question about history.
   Every project is set up for several agents whatever the answer.

**Who it is for**

5. **Audience and lifespan** — throwaway experiment, personal tool, or something
   others will use. Drives GitHub rigor and how deep the instructions go.
6. **Visibility** — stays private, or will be public. Decides whether license,
   topics, README quality and secret scanning matter. Skip when the repo is
   already public.

**How it is set up**

7. **Shared or personal config** — should Claude settings for this project be
   committed, so collaborators, other machines and cloud sessions get them, or
   kept in local files only. Skip for a private single-surface project: local.
8. **Credentials** — which environment variables or secrets the project needs,
   and where they are kept. Names only. Never ask for, repeat or write a value.
9. **Off limits** — files or areas Claude must leave alone, and why.
10. **Each optional standing-workflow check** that applies and has not passed. One
   question per check, using the check's `title`.
11. **Archetype** — only when the scan's signals conflict.

Never worth asking: the language, package manager, test runner, whether
instruction files exist, whether there is a remote. The scan knows all of these.

With `--area`, ask only the questions that area needs.

Record the answers as soon as the interview ends, before building the plan, so a
plan the user walks away from does not cost them the interview:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh" answers "<absolute-path>" '<json>'
```

Use these keys so every run and every machine reads them the same way:

| Key | Values |
|---|---|
| `primaryLocation` | `this-machine`, `other-machine`, `cloud`, `several` |
| `primaryHost` | The machine's name, when the primary location is a machine |
| `surfaces` | Any of `second-machine`, `cloud`, `scheduled`, `agent-runner` |
| `agentsUsed` | Any of `claude`, `codex`, `antigravity`, or another agent's name |
| `audience` | `experiment`, `personal`, `shared`, `public` |
| `visibility` | `private`, `public` |
| `config` | `shared`, `personal` |
| `envVars` | Variable names. Never values |
| `offLimits` | Paths |
| `cloudNeeds` | The MCP servers and plugins picked in question 3 |
| `waived` | Ids of optional checks the user declined |

**Say only what is true about other machines.** This plugin does not sync
anything. Whether the record reaches another machine depends on whether the user
syncs the state folder, which cannot be seen from here. Never write "the record
syncs" or promise an offer on the other machine. Say what the user must do there,
and that the other machine will pick up these choices *if* the state folder is
shared.

Answers are not an onboarding result. Recording them does not silence the offer;
only `set` does that, in step 7.

### 4. Build the plan

Compose proposed changes across the seven areas. Consult the references rather than
improvising:

| Area | Reference (under `${CLAUDE_PLUGIN_ROOT}/references/`) | Produces |
|---|---|---|
| Plugins and MCP | `plugin-scoping.md` | `.claude/settings.json`, `.mcp.json` |
| CLAUDE.md | `claude-md-template.md` | `CLAUDE.md` |
| Layout | `layout-checks.md` | Moves, additions, `.gitignore` edits |
| GitHub | `github-checklist.md` | `gh` commands, `.github/` files |
| Agents | `agents.md` | `AGENTS.md`, a `CLAUDE.md` that imports it |
| Surfaces | `surfaces.md` | Commits of shared config, `.mcp.json` entries, a list of what to add to the cloud environment |
| Standing workflows | `workflows.md` | whatever each failing check's `fix` describes |

**Set up for several agents, and never at one agent's expense.** Follow
`agents.md`. Take `agents.layout` from the scan and propose what its table gives
for that layout. Two rules govern this area and outrank convenience:

- **Additive only.** The agent already in use must load the same instructions
  after the change as before. For a `CLAUDE.md` with real text, move only
  agent-neutral sections to `AGENTS.md`, word for word, keep Claude-only sections
  in `CLAUDE.md` under the import line, show both files in full, and say that
  Claude Code loads the same text as before.
- **One folder.** Never propose a separate copy of the project per agent.

State the scan's read of which agents have been used as one sentence in the plan.
It is an opinion and changes nothing that is proposed. When the project has not
been opened in Claude Code (`agentsUsed` without `claude`), leave plugin scoping
and Claude settings out, and say they will be offered the first time it is.

**Build for every surface the user named.** The answers from step 3 change the plan:

- `config: shared`, or any surface beyond this machine — write to
  `.claude/settings.json` and `.mcp.json` and propose committing them. Otherwise
  write to `.claude/settings.local.json` and leave the repository untouched.
- `cloud` among the surfaces — add the cloud-ready items from `surfaces.md`, using
  `surfaces.cloud` from the scan and the `cloudNeeds` answer.
- `scheduled` among the surfaces — nothing to change in the project. Say that this
  folder is now recorded, so unattended runs here will not be asked.
- `primaryLocation: other-machine` — keep per-machine items (local settings, a
  standing-workflow check whose system is on that machine) out of this plan and
  list them as "do on the primary machine".
- `offLimits` and `envVars` — write them into the instruction file, names only.

**Standing workflows come from the user, not from this plugin.** The scan's
`workflows` block holds the user's own checklist, evaluated for this project. Read
`workflows.md` for the format. For each check where `applies` is true:

- `pass: false` — propose one plan item. Use the check's `title` as the item and its
  `fix` as what to do. `fix` is the user's own instruction, written for this purpose.
- `level: optional` — ask whether this project needs it. Never assume it does.
  When the user says no, add the check's `id` to the `waived` answer. That is the
  only thing that switches it off: the scan reads it and stops reporting the check
- `waived: true` — already declined for this project. Say nothing and do not ask
- `pass: null` — the system that check reads is not on this machine. Say nothing.

When `workflows.configured` is false there is no checklist. Skip the area, and say
once, in the closing summary, that one can be added. When the block carries an
`error`, report the error and skip the area.

**Delegate rather than duplicate.** When the project already has a CLAUDE.md and
the `claude-md-management` plugin is installed, invoke the Skill tool with
`claude-md-management:claude-md-improver` instead of rewriting the file here; the
template is for projects that have none. When `claude-code-setup` is installed,
`claude-code-setup:claude-automation-recommender` is the better source for hook
and agent suggestions. When neither is installed, work from the references and do
not mention the delegation.

**Measure before scoping plugins.** `claude plugin list --json` shows what is
enabled for this project and from which scope, and `claude plugin details <name>`
gives a plugin's cost in every session. Base every toggle on those, following
`plugin-scoping.md`. This plugin names no plugins of its own. When the commands
cannot be run, propose no plugin changes and say so.

**A project with instructions is documented, whichever file holds them.** With
`agents.layout` of `agents-only`, the project has an `AGENTS.md` and no
`CLAUDE.md`. Do not report a missing `CLAUDE.md` as a gap or write one from the
template: propose the one-line import.

**Judge the instruction files as a set.** `claude.instructionBytes` is the size of
`CLAUDE.md` plus the files it imports plus a standalone `AGENTS.md`. A `CLAUDE.md`
that is one `@AGENTS.md` line is a complete setup, not an empty file. Count
`claude.rules` (files under `.claude/rules/`) as instructions too.

### 5. Present the plan

Show every proposed change grouped by area, each with a one-line rationale. For
file changes, show the actual content or a diff — never a summary like "improve
CLAUDE.md". For `gh` mutations, show the exact command.

Mark each item as one of:

- **Add** — creating something absent
- **Edit** — modifying existing content (show before and after)
- **Move** — relocating a file (state source and destination)
- **Remote** — a GitHub API change (state that it affects the live repo)

Flag anything irreversible or outward-facing separately: changing repository
visibility, enabling branch protection, deleting files, rewriting git history.
Never propose history rewriting as part of routine onboarding.

Then ask for approval in plain text, not `AskUserQuestion` — a plan of eight items
does not fit four options, and forcing it there discards the per-item detail the
user needs in order to decide. Accept partial approval and apply exactly what was
approved.

### 6. Apply

Work through approved items in this order, so a failure partway through leaves the
project in a coherent state:

1. Additive local files (`CLAUDE.md`, `README.md`, `.gitignore`, `.github/` templates)
2. Claude configuration (`.claude/settings.json`, `.mcp.json`)
3. Layout moves
4. GitHub remote changes
5. Surface items that push or commit, each only with the approval it was given
6. Standing-workflow items, each as its check's `fix` describes

Workflow items go last because several of them register the project with something
outside it. That ordering means a failure never leaves a project registered
elsewhere before its own files were in place.

Report each result as it happens. When a step fails, say so plainly, stop that
area, and continue with the others rather than aborting everything.

After writing `.claude/settings.json` or `.mcp.json`, state that the change takes
effect on the **next** session — this one keeps the plugin set it started with.

**Never** commit or push as part of onboarding unless the user explicitly asks.
Leave changes in the working tree for review.

### 7. Record

Record the outcome after applying at least one change, **or when the scan found
nothing worth changing**:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh" set "<absolute-path>" optimized "<archetype>"
```

Record nothing only when the user reviewed a real plan and declined all of it —
that deliberately leaves the offer live.

A project already in good shape is recorded as `optimized`; otherwise the hook
re-offers it every session forever.

`set … optimized` also marks onboarding as applied on **this** machine. A second
machine sharing the record is then offered once, to apply its own per-machine
parts, and not again after that.

Close with a short summary of what changed, what was skipped and why, and any
follow-up worth doing later.

## Safety constraints

- Never write a secret, token, or credential into any file, including examples
- Never `git commit`, `git push`, or `git rebase` unless explicitly asked
- Never delete a file; propose a move to a `scratch/` directory instead, or list
  the file for the user to remove
- Never change repository visibility without an explicit, separate confirmation
- Treat the scan's `riskyTracked` list as a finding to report, never as something
  to auto-remediate — removing a tracked secret requires history rewriting, which
  is the user's decision alone
- When the scan reports `dirty: true`, mention the uncommitted work before
  proposing layout moves

## Additional Resources

### Reference Files

- **`${CLAUDE_PLUGIN_ROOT}/references/archetypes.md`** — Project profiles with
  per-archetype plugin sets, layout expectations, and GitHub rigor levels
- **`${CLAUDE_PLUGIN_ROOT}/references/plugin-scoping.md`** — How to judge installed
  plugins and MCP servers for a project, and how to write project-scoped settings
- **`${CLAUDE_PLUGIN_ROOT}/references/claude-md-template.md`** — CLAUDE.md
  structure, what belongs in it, and what to leave out
- **`${CLAUDE_PLUGIN_ROOT}/references/github-checklist.md`** — The four GitHub
  categories with exact `gh` commands
- **`${CLAUDE_PLUGIN_ROOT}/references/layout-checks.md`** — Concrete directory
  organization checks and what to propose for each finding
- **`${CLAUDE_PLUGIN_ROOT}/references/agents.md`** — What each coding agent reads,
  the shared layout to aim for, and how to reach it without weakening a working
  setup
- **`${CLAUDE_PLUGIN_ROOT}/references/surfaces.md`** — What each surface can see,
  what the scan reports about cloud readiness, and how to close the gaps
- **`${CLAUDE_PLUGIN_ROOT}/references/workflows.md`** — The user's standing-workflow
  checklist: its format, what the scan reports, and how to act on it

These references are shared with the `audit` skill.

### Scripts

- **`${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh`** — Deterministic scan, emits JSON
- **`${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh`** — Reads and writes onboarding state
