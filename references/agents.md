# Working With More Than One Coding Agent

A project is set up for several coding agents by default, whether or not a second
one has been used yet. Adding an agent later should cost nothing.

## Two rules that do not bend

**Additive only.** Nothing proposed here may weaken a setup that already works for
one agent in order to bring another on. After any change to instruction files,
the agent that was already in use must load the same instructions it loaded
before. Show that in the plan.

**One folder.** All agents work in the same project folder and the same
repository. Each keeps its own settings in its own dot-folder there, and reads
only its own, so they do not collide. Do not propose a separate copy of the
project per agent: copies drift, and someone ends up merging by hand. When two
agents need to work at the same moment, use a git worktree, which is a second
working copy of the same repository and is temporary.

## What each agent reads

Checked against each vendor's documentation. Re-check before relying on a detail
here, since these change.

| | Claude Code | Codex | Antigravity |
|---|---|---|---|
| Project instructions | `CLAUDE.md` | `AGENTS.md` | `AGENTS.md`, `GEMINI.md` |
| Reads `AGENTS.md` directly | Only when no `CLAUDE.md` or `CLAUDE.local.md` exists, and not in every session (see below) | Yes | Yes |
| Pulls in another file | `@path` inlines it | No | `@path` links it, does not inline |
| Extra rule files | `.claude/rules/*.md` | `AGENTS.override.md` | `.agents/rules/*.md` |
| Nested instruction files | Loaded when working there | Loaded from root down to the working directory | Not loaded below the workspace folder |
| Own settings folder | `.claude/` | `.codex/` | `.agents/` |
| Size limit to know | None fixed; every line costs context | 32 KiB of project instructions by default | 20,000 tokens across always-on rules |

`AGENTS.md` is the one file all three can read, which makes it the shared source.

Claude Code's own reading of `AGENTS.md` is not dependable. Its documentation says
it reads `AGENTS.md` from v2.1.277 on, but only while no `CLAUDE.md`,
`.claude/CLAUDE.md` or `CLAUDE.local.md` exists in the working directory or above
it, and some sessions cannot do it at all. In a headless test on v2.1.346 it did
not happen. An `@AGENTS.md` import in `CLAUDE.md` works in every session, and
Claude Code never loads an imported `AGENTS.md` twice. So the layout below always
keeps the import. Two consequences worth knowing:

- Adding a `CLAUDE.local.md` to a project that relies on Claude reading
  `AGENTS.md` by itself stops it reading `AGENTS.md`. The import avoids this.
- Where Claude does read `AGENTS.md` by itself, it also reads `AGENTS.md` files in
  subfolders. A root `CLAUDE.md` turns that off. In a project with nested
  `AGENTS.md` files, import those too, from the `CLAUDE.md` beside each one.

## The layout to aim for

```
AGENTS.md      everything any agent needs: commands, architecture, conventions, gotchas
CLAUDE.md      @AGENTS.md, then only what Claude Code alone understands
```

Claude-only material is anything that names Claude Code's own features: its
skills, hooks, plugins, slash commands, subagents, settings files. Another agent
reading those lines gains nothing and may act on them wrongly, so they stay in
`CLAUDE.md`, below the import line.

No `GEMINI.md` is needed. Antigravity reads `AGENTS.md` directly, and loads both
files when both exist, so a `GEMINI.md` that repeats `AGENTS.md` is loaded twice.

## What the scan reports

```json
"agents": {
  "layout": "agents-only",
  "files": { "agentsMdBytes": 1360, "claudeMdBytes": 0, "claudeOwnBytes": 0, "geminiMdBytes": 0 },
  "signs": { "claude": [], "codex": ["session history"], "antigravity": [] },
  "likelyUsed": { "claude": false, "codex": true, "antigravity": false },
  "warnings": []
}
```

`signs` lists the evidence for each agent: its files in the project, a recorded
session with this folder as the working directory, a commit it co-authored.
`likelyUsed` is true only for a session or a commit. Files show that an agent was
set up, not that it was used.

**`likelyUsed` is an opinion.** A false is "nothing found", not "never used":
history is per machine and gets cleared. State the read in the plan, in a
sentence, and let the user correct it. It never changes what is proposed.

`claudeOwnBytes` is the text in `CLAUDE.md` apart from its import lines.

## What to propose for each layout

| `layout` | Meaning | Proposal |
|---|---|---|
| `shared` | `AGENTS.md` is the source, `CLAUDE.md` imports it | Nothing. This is the target |
| `agents-only` | `AGENTS.md` alone | **Add** a one-line `CLAUDE.md` containing `@AGENTS.md`. Claude Code then reads what the others read, in every session. Nothing else changes |
| `claude-only` | `CLAUDE.md` alone | **Add** `AGENTS.md` and **edit** `CLAUDE.md`, as below |
| `split` | Both hold their own text | Report the overlap. Propose one source, as below |
| `none` | No instruction file | Write `AGENTS.md` from the template, plus the one-line `CLAUDE.md` |

`agents-only` is not a fault. The project is documented; Claude Code simply has
not been pointed at it. Say so in those words.

### Moving a `CLAUDE.md` to the shared layout

This is the case where the additive rule matters most, because the project works
for Claude Code today.

1. Sort every section of `CLAUDE.md` into agent-neutral or Claude-only.
2. Agent-neutral text moves to `AGENTS.md`, unchanged.
3. `CLAUDE.md` becomes the line `@AGENTS.md` followed by the Claude-only sections,
   unchanged.
4. Show both files in full, and state that Claude Code loads the same text as
   before: the import inlines `AGENTS.md` where the text used to be.
5. When a section is hard to place, leave it in `CLAUDE.md`. A line only Claude
   reads is harmless; a Claude-only line in `AGENTS.md` misleads the others.

Never delete a line to make it fit. Never rewrite wording while moving it: a
move and an edit in one step cannot be reviewed.

If the user would rather not touch a working `CLAUDE.md`, the fallback is to
leave it exactly as it is and add an `AGENTS.md` for the other agents. That
duplicates text and will drift, so say so, and record the choice.

## Steps that are for one agent only

Plugin scoping, `.claude/settings.json` and `.mcp.json` only affect Claude Code.
When `likelyUsed.claude` is false and the user confirms the project has not been
opened in Claude Code, leave those steps out of the plan and say they will be
offered the first time it is. The instruction-file step still applies.

Do not write another agent's settings (`.codex/config.toml`, `.agents/rules/`)
unless one of the user's own standing-workflow checks asks for it. Each user's
needs there differ, and that is what the checklist is for.
