---
name: audit
description: This skill should be used when the user asks to "audit this project", "check project configuration", "what's missing in this repo", "is this project set up correctly", "has this project drifted", "re-run the project checks", "audit all my projects", or "which of my projects need setup". Reports configuration gaps read-only, ranked by severity, and changes nothing — use the onboard skill instead when the user wants the gaps fixed. Supports a batch mode that ranks every project under a directory.
argument-hint: "[path] [--fix] | --batch <root>"
allowed-tools: Read, Bash, Glob, Grep, Skill
---

# Project Audit

Report configuration gaps in one project or across many. **This skill never
changes anything** — it finds and ranks problems; `onboard` fixes them.

Projects drift: a repo goes public without gaining a license, a CLAUDE.md goes
stale after a rewrite, a `.env` gets committed. Audit catches that, and also
triages projects that were never onboarded at all.

## Invocation

Default the path to the current working directory when none is given, and resolve
it to an absolute path. A project's record is found from the path given.

## Single project

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh" "<project-path>"
```

Report findings grouped by area, each rated:

- **Blocking** — actively harmful right now: a tracked secret, a public repo with
  no license, credentials in a committed file
- **Gap** — a missing baseline: no CLAUDE.md, no README, no `.gitignore`,
  unscoped plugin config
- **Polish** — worth doing but not urgent: missing topics, no PR template, no
  Dependabot

Order by severity, not by area. State what was checked and found fine in a single
closing line rather than enumerating passes — the value is in the gaps.

For each finding, give the concrete remedy: the exact command, file, or setting.
A finding the user cannot act on is noise.

### Standing workflows

The scan's `workflows` block holds the user's own checklist, evaluated for this
project (format in `references/workflows.md`). For each check where `applies` is
true:

- `pass: false` and `level: required` — a **Gap**. Quote the check's `title` and
  give its `fix` as the remedy
- `pass: false` and `level: optional` — **Polish**. Say that it is optional, so the
  user decides per project
- `pass: null` — the system that check reads is not on this machine. Say nothing
- `waived: true` — the user declined this optional check for this project. Say
  nothing

When `workflows.configured` is false there is no checklist; skip this part without
comment. When the block carries an `error`, report the error once.

### Agents

The scan's `agents` block says how the instruction files are laid out for more
than one coding agent (see `references/agents.md`).

- `layout: shared` — nothing to report
- `layout: agents-only` — **Polish**, not a Gap. The project is documented; say
  that Claude Code reads `AGENTS.md` by itself only in some sessions, and that a
  one-line `CLAUDE.md` importing it makes that dependable
- `layout: claude-only` — **Polish**. Other agents have nothing to read
- `layout: split` — a **Gap**. Two files holding their own text drift apart
- `layout: none` — a **Gap**. No instruction file at all
- Each entry in `agents.warnings` — **Polish**, quoted as given

Never report a missing `CLAUDE.md` as a Gap when `AGENTS.md` exists. Mention
`agents.likelyUsed` in one line, as a best-effort read.

### Surfaces

The scan's `surfaces.cloud` block says what a cloud session of this project would
be missing (see `references/surfaces.md`). Whether that matters depends on the
user, so read the record first: `answers.surfaces` from `registry.sh get`.

- Cloud is among the recorded surfaces — `hasRemote: false`, `unpushedCommits`
  above 0, or shared config in `notCommitted` is a **Gap**
- Nothing recorded — report those three once as **Polish**, saying they matter only
  if the project is used from the cloud
- Never list `userOnlyMcpServers` or `userOnlyPlugins` as findings. They describe
  the user's machine, not a fault in the project

### Drift versus gap

Look up the registry entry and compare against it:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh" get "<absolute-path>"
```

An empty object means the project was never onboarded — report gaps, not drift.
`appliedHere: false` with machines in `appliedElsewhere` means it was onboarded on
another machine: shared config should already be present, so a gap in committed
files is drift, and a gap in per-machine setup is simply not done here yet.
Otherwise note explicitly when something configured during onboarding has since
regressed. That is drift, and it is more interesting than a gap never filled.

## Batch mode

With `--batch <root>`, sweep every immediate subdirectory and rank them.

```bash
for d in "<root>"/*/; do
  [ -d "$d" ] || continue
  bash "${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh" "$d" --no-github
done
```

Always pass `--no-github` in batch mode. A sweep of thirty projects makes sixty
network calls otherwise, which is slow and burns API quota for information that is
mostly not needed at triage time.

Each scan object carries its own absolute `path` — key the table off that rather
than loop order.

**Separate non-projects before ranking.** Following the classification order in
`references/archetypes.md`, split out directories where `contentFiles == 0`
(`empty`) or `sourceFiles == 0` (`context-workspace`). These
are not gaps to be filled, and counting a missing CLAUDE.md against a notes
directory inflates the report with work nobody should do. Report them as a single
collapsed line — "N directories are notes or empty, not projects" — and exclude
them from the ranking.

Present the remaining projects as a single ranked table:

| Project | Stack | CLAUDE.md | README | Scoped config | Workflows | Blocking | Gaps | Last commit |
|---|---|---|---|---|---|---|---|---|

The Workflows column carries `workflows.missingRequired` and
`workflows.missingOptional` from the scan, for example `1 required, 2 optional`.
Leave it out when no project has a checklist. Count each missing required check as
a gap.

Rank by a stated rule: blocking findings first, then gap count, then recency from
`git.lastCommitEpoch`. State the rule in the output so the ordering is legible
rather than mysterious.

A mechanical rank cannot tell dormant from neglected. When the top of the table is
a project untouched for a year, say so rather than recommending it first.

Close with the three to five projects most worth onboarding first, and why. Do not
offer to onboard all of them in one pass — that is far too much change to review at
once. Suggest working through them individually.

## The --fix flag

`--fix` does not apply changes directly. It hands off to the `onboard` skill for a
single project. Invoke the Skill tool with `project-optimizer:onboard` and the
project path, carrying the audit findings forward so the scan is not repeated. All
of onboard's plan-then-apply behavior governs from that point — the audit findings
become the starting proposal, not an approved changelist.

## Constraints

- Never create, modify, move, or delete a file — including `.gitignore` additions
  and `.github/` templates that seem obviously correct. Report them as findings
- Never issue a `gh` mutation. Read-only `gh` queries via the scan script only
- Never run `git commit`, `git push`, `git checkout`, or any history operation
- Never write a registry entry. Auditing is not onboarding, and a project that was
  audited has not been optimized
- Refuse `--fix` in batch mode. Fixing many projects unattended is exactly the kind
  of bulk change that should not happen without per-project review

## Reporting honestly

Report what the scan actually found. When a probe could not run — `gh` missing,
network unavailable, not a git repo — say the check was skipped and why. Never
report an unrun check as a pass. In particular, `github.reachable: false` means the
repo state is **unknown**, not that the repo is missing.

When the scan emits an `error` key instead of a result (`jq` missing, path not a
directory), report the scan as failed for that project rather than as a project
with no findings. In batch mode this matters especially — thirty identical error
objects must not be read as thirty clean projects.

The `riskyTracked` list flags files by name pattern; it is a prompt to look, not
proof of a leak. Confirm before calling something a committed secret, and note
that removing one from history is a decision for the user, not an audit action.

## Additional Resources

### Reference Files

Shared with the `onboard` skill:

- **`${CLAUDE_PLUGIN_ROOT}/references/archetypes.md`** — Expectations per project type
- **`${CLAUDE_PLUGIN_ROOT}/references/github-checklist.md`** — What "properly
  configured" means for each GitHub category
- **`${CLAUDE_PLUGIN_ROOT}/references/layout-checks.md`** — Directory organization checks
- **`${CLAUDE_PLUGIN_ROOT}/references/agents.md`** — What each coding agent reads
  and the shared layout to aim for
- **`${CLAUDE_PLUGIN_ROOT}/references/surfaces.md`** — What each surface can see and
  what the scan reports about cloud readiness
- **`${CLAUDE_PLUGIN_ROOT}/references/workflows.md`** — The user's standing-workflow
  checklist and what the scan reports for it

### Scripts

- **`${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh`** — Deterministic scan, emits JSON
- **`${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh get|list`** — Recorded state
  (`get` takes an absolute path)
