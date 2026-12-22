---
name: archive
description: This skill should be used when the user asks to "archive this project", "retire this project", "I'm done with this project", "clean up this directory", "shut down this repo", "wind down this project", or asks how to safely stop working on a project. Inventories every store holding state for it — working directory, conversation history, worktrees, GitHub, any tracker or runner the project is registered in, and the optimizer registry — reports what would be lost, and archives it in a safe order. Always produces a plan first and asks before changing anything. The counterpart to the onboard skill.
argument-hint: "[path] [--tier delete|cold|full|dormant] [--plan-only]"
allowed-tools: Read, Write, Bash, Glob, Grep, AskUserQuestion, Skill
---

# Archive a Project

Retire a project without orphaning the state that lives outside its directory.

**The governing rule: nothing is removed until its content is confirmed safe
somewhere else.** Verification comes before deletion, always, and deletion of the
originals comes last.

## Invocation

**A dry run is the default and is not optional.** Every invocation inventories,
plans, and presents — then asks. There is no flag that skips straight to acting,
because the plan is where the mistakes get caught: dry-running this skill against
real projects surfaced four cases where a project was about to be reported safe
on evidence that did not support it.

Default the path to the current working directory, and resolve it to an absolute
path. A record is named after the project's folder and found from the path given.

- `--plan-only` — present the plan and stop without prompting. For batch review,
  or when the user is comparing several projects before deciding
- `--tier <name>` — skip the tier question, still plan and prompt

## Workflow

### 1. Preflight

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/archive-preflight.sh" "<absolute-path>"
```

This inventories all six stores and returns a `blockers` array — everything that
archiving would destroy. Read the whole object; the blockers list is a summary,
not the full picture.

Also run the ordinary scan, which supplies the archetype used to suggest a tier:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh" "<absolute-path>" --no-github
```

If either emits an `error` key, stop and report it.

### Stop if a Claude session is running there

`runningSessions` lists live Claude sessions whose working directory is the
project or inside it. When it is not empty, **do not copy, move or remove any of
Claude's state**: not the history folders, not memory, not the config entry. A
live session is still writing those files. Tell the user which sessions (by pid),
ask them to close each one, and run preflight again.

The session running this skill counts when it was started inside the project.
Say so plainly: archive a project from a session started somewhere else.

Git work is unaffected. Pushing, and reporting blockers, can go ahead.

### 2. Propose a tier

Consult `${CLAUDE_PLUGIN_ROOT}/references/archive-tiers.md`. Map from the scan's
archetype, then confirm:

| Archetype | Suggested tier |
|---|---|
| `empty` | `delete` |
| `context-workspace` | `cold` |
| `library`, published tool, public repo with stars or forks | `dormant` |
| everything else | `full` |

State the suggestion and what it implies, then let the user correct it. The tier
determines how much of the rest of this workflow runs, so it is worth one
question rather than an assumption.

### 3. Report blockers before proposing anything

Blockers are work that exists in exactly one place. Present them plainly, with
the remedy for each, **before** the archive plan — the user may decide not to
archive at all once they see what is unsaved.

| Blocker | Remedy |
|---|---|
| Uncommitted changes | Commit, stash, or discard — the user's call |
| Unpushed commits | `git push` |
| No remote, commits exist only locally | Create a remote and push, or accept the loss explicitly |
| Stashes | Apply or drop; stashes are invisible after the directory moves |
| Branches not on the remote | Push or confirm they are abandoned |
| Worktrees with unsaved work | Resolve in the worktree before removing it |
| Untracked credential files | Decide per file — never copy one into a git repo |

**Do not resolve blockers automatically.** Committing or pushing on the user's
behalf makes decisions that are theirs. Present them, get direction, then act.

**`headOnRemote: false` outranks everything else in this list.** It means the
local commits are not on `origin` *right now*, whatever `unpushed` says —
`unpushed` compares against a cached tracking ref that another clone may have
force-pushed past. Do not remove anything until a copy is confirmed.

### Before concluding a history is unique

`headOnRemote` only ever checks `origin`. A second copy commonly lives in a
repository that is not configured as a remote — a `-dev`, `-private`, or backup
repo pushed to once and forgotten. **A private repo does not appear in public
listings**, so `gh api users/<owner>/repos` will miss it entirely:

```bash
gh repo list <owner> --limit 200 --json name,visibility,pushedAt   # includes private
git ls-remote git@github.com:<owner>/<candidate>.git | grep <head-sha>
```

Prove a candidate actually holds the history by SHA, not by name or timestamp.
Then state the finding precisely: "not on origin; a complete copy is at X" is a
different situation from "this history exists nowhere else," and the two lead to
opposite decisions. Never assert the second without having searched for the first.

### Before proposing `gh repo archive`

Confirm no other local directory shares the remote. Two checkouts of one repo is
common — a squashed publishing copy alongside a full-history working copy — and
archiving the repo from one silently affects the other:

```bash
git -C "<path>" remote get-url origin
for d in "$(dirname "<path>")"/*/; do
  printf '%s %s\n' "$d" "$(git -C "$d" remote get-url origin 2>/dev/null)"
done | grep -i "<repo-name>"
```

Normalize before comparing — the same repo appears as both
`git@github.com:owner/repo.git` and `https://github.com/owner/repo.git`. When
another directory shares it, drop the GitHub step from the plan and say why.

For `delete` and `cold` tiers most blockers do not apply; skip the ones that are
vacuous rather than listing them as satisfied.

### 4. Present the plan

Group by store, marked with what each action costs:

- **Move** — reversible
- **Remote** — affects GitHub or another outside system
- **Remove** — irreversible; state exactly what is being removed and what holds
  the surviving copy

**Name memory separately, as data to keep.** `memory.dirs` lists the project's
memory folders: notes kept across sessions, inside the history folder. They are
small, partly hand-written and exist nowhere else. Every tier keeps them,
including `delete`. Say how many files, and where they will be copied.

**List the config entries.** `claudeConfig.entries` are this folder's entries in
Claude's own config file (one for the project, one per worktree), with any MCP
servers that were added for this folder only. Those server definitions are lost
with the entry, so name them.

Include the conversation history size. Users routinely do not know it exists, and
it is often the largest single artifact — state the figure rather than a vague
reference to transcripts.
### 5. Prompt

Having presented the plan in full, ask what to do with it. Stop here when invoked
with `--plan-only`.

Use `AskUserQuestion` with dispositions rather than a free-text yes/no — the
choice is genuinely coarse, and naming the middle option makes the safe path easy
to take:

| Option | Meaning |
|---|---|
| Apply the whole plan | Everything presented, in the order given |
| Local steps only | Copy history, move the directory, deregister. Skips GitHub and outside systems |
| Resolve blockers first | Push, commit, or preserve what is unsaved; re-run afterwards |
| Nothing for now | Change nothing. The plan stands as a record |

Offer "Local steps only" whenever the plan contains any **Remote** item, since
changes to GitHub and outside systems are the ones visible to other people and the ones
worth deferring. Offer "Resolve blockers first" whenever `blockers` is non-empty,
and make it the recommended option in that case.

Accept a free-text answer selecting individual items — apply exactly what was
named and say plainly what was skipped. When the answer is ambiguous, ask once
more rather than guessing; an ambiguous archive instruction is not one to
interpret generously.

### 6. Apply in order

Ordering is a safety property, not a preference. See the reference for why:

1. Push everything approved for pushing — the irreversible boundary
2. **Copy** history to the archive root (copy, not move)
3. Remove worktrees with `git worktree remove`, then `git worktree prune`
4. Move the working directory
5. `gh repo archive` if in scope
6. Update outside systems the project is registered in
7. Remove Claude's local data for the folder, only after step 2's copy is verified:

   ```bash
   claude purge "<original-path>" --dry-run     # show exactly what would go
   claude purge "<original-path>"               # only once the user has seen that list
   ```

   `claude purge` deletes the transcripts, **the memory folder**, task and
   file-history data and the config entry for that folder, on this computer only.
   It works from the path, so it still finds the data after the folder has moved. Always run the dry run
   first and show its output. Never pass `--yes`, and never `--all`. Never edit
   the config file by hand: it holds every project's settings and a bad write
   breaks all of them. Skip this step for the `dormant` tier, and whenever
   `runningSessions` is not empty.
8. Deregister

Report each step as it completes. On failure, stop that store and continue with
the others, then say clearly what did not happen.

### 7. Verify before removing originals

After moving, confirm the archive actually contains what it should:

- The archived working directory exists and is non-empty
- The history directories are present, with file counts matching preflight
- For `full` and `dormant`: `git log origin/main..main` is empty

Only then remove the originals. When any check fails, leave everything in place
and report — a duplicated project is a minor annoyance, a lost one is not.

### 8. Deregister

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh" set "<archived-path>" declined
bash "${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh" set "<archive-root>" declined
```

Register **both**. A record goes by folder name, which is why the archived
working directory keeps the project's own name (see the layout in
`archive-tiers.md`). Declining it then also covers the original location if the
directory is ever recreated there, and every other machine that shares the
records. Never decline a working directory with a generic name such as `repo`:
the record would not cover the project and would silence other folders of that
name. The archive root is a different folder name and needs its own entry: it
covers `cd`-ing there directly. It does not cover the projects beneath it.

**Outside registrations come from the scan.** In its `workflows` block, a check
with `pass: true` and a `reads` value means the project is recorded in the file
`reads` names: an issue tracker, an agent runner, whatever the user's own
checklist covers. List each one in the plan. Remove such an entry only if the
project is going away entirely, and follow the check's `fix` text for how that
system expects to be changed. Without a checklist there is nothing to list here.

Close with what moved where, what was removed, and anything left undone.

## Safety constraints

- Never `git commit`, `git push`, `git stash drop`, or discard changes without
  explicit per-item approval
- Never delete a GitHub repository. `gh repo archive` is the only supported
  disposition; `--delete-repo` is permanent and breaks existing clones
- Never delete a project in an issue tracker — close or complete it instead,
  preserving issue history
- Never `rm -rf` a worktree; it corrupts the parent repo's metadata
- Never touch Claude's state for a folder while a Claude session is running in it
- Never purge before the copy of history and memory has been verified, and never
  without showing the dry run first
- Never copy a credential file into a git repository
- Never make a public repository private as part of archiving
- Never remove conversation history before confirming the copy succeeded
- When the user is unsure about any store, leave it and say so. An
  incompletely archived project is recoverable; a deleted one is not

## Additional Resources

- **`${CLAUDE_PLUGIN_ROOT}/references/archive-tiers.md`** — The four tiers, the
  disposition of each store, and store-specific procedure
- **`${CLAUDE_PLUGIN_ROOT}/references/archetypes.md`** — Classification, which
  supplies the suggested tier
- **`${CLAUDE_PLUGIN_ROOT}/scripts/archive-preflight.sh`** — Inventory and blockers
- **`${CLAUDE_PLUGIN_ROOT}/scripts/scan-project.sh`** — Archetype classification
- **`${CLAUDE_PLUGIN_ROOT}/scripts/registry.sh`** — Deregistration
