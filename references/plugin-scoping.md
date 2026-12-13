# Plugin and MCP Scoping

## Why this matters

Every enabled plugin adds skill descriptions to context, and every connected MCP
server adds full tool schemas, before the user types anything. A set tuned for all
work is, in any single project, mostly noise competing with the task.

MCP servers are the larger cost. A plugin's skill metadata is roughly a hundred
words; an MCP server can contribute dozens of tool definitions with full parameter
schemas. **Scope MCP servers first.**

## Measure, do not guess

This plugin ships no list of plugin names. Plugins come and go, and the set one
person runs says nothing about another's. Read what is actually installed:

```bash
claude plugin list --json        # every plugin, its scope, and whether it is enabled here
claude plugin details <name>     # what it loads and what it costs in every session
```

`/doctor` lists extensions that are enabled and unused. `/context` shows what the
current session is paying for.

Base every proposed toggle on that output. When those commands cannot be run,
propose no plugin changes and say why.

## How to judge a plugin for this project

Sort each installed plugin by how it relates to the project, not by what it does:

| Relation | Signal | Proposal |
|---|---|---|
| Language | Its language is in `stack.detected` | Enable. A language server for the project's language is a real gain and is commonly left off |
| Domain | The project works in that domain: a web UI, a database it queries, a host it deploys to | Enable here, disable where the domain is absent |
| Tooling | The project builds Claude Code plugins, skills or MCP servers | Enable the authoring tools |
| Tracker or workspace | The project's work is actually tracked there | Ask first. A stale integration invites reliance on data nobody maintains |
| Personal | Writing aids, output styles, timestamps: tied to the user, not to any project | Leave exactly as the user has them |
| Cheap and general | Low always-on cost, useful anywhere | Leave enabled. Not worth the churn |

Rank by cost. Disabling one plugin that adds thousands of tokens to every session
is worth more than ten that add a hundred each.

## How project scoping works

A project's `.claude/settings.json` merges over the user's `~/.claude/settings.json`
key by key. Setting a plugin to `false` there disables it for that project without
touching the user's own setup.

```json
{
  "enabledPlugins": {
    "some-plugin@some-marketplace": false,
    "language-server@some-marketplace": true
  }
}
```

Keys use the full `plugin@marketplace` form, as `claude plugin list --json` prints
it. A bare plugin name will not match.

- **Changes take effect on the next session.** The current one keeps the set it
  started with.
- **`.claude/settings.json` is shared; `.claude/settings.local.json` is personal.**
  A committed file reaches collaborators and cloud sessions. Put a toggle that only
  suits one person or one machine in the local file.
- **List only what changes.** A file that restates every default is noise, and it
  drifts as the user's own set evolves.

## MCP scoping

Project MCP servers are declared in `.mcp.json` at the project root:

```json
{
  "mcpServers": {
    "my-server": {
      "command": "node",
      "args": ["./dist/index.js"],
      "env": { "API_BASE": "https://api.example.com" }
    }
  }
}
```

- **Never write a credential into `.mcp.json`.** Reference an environment variable
  (`"${MY_TOKEN}"`) and document the variable's name in the README.
- **Commit `.mcp.json` only when the server is shared.** A path that exists on one
  machine helps nobody else. See `surfaces.md` for what a cloud session can reach.

Control which project-declared servers activate:

```json
{
  "enabledMcpjsonServers": ["my-server"],
  "enableAllProjectMcpServers": false
}
```

Prefer the explicit list. `enableAllProjectMcpServers: true` means a later
addition to `.mcp.json` activates without anyone deciding.

For an MCP server project, pointing `.mcp.json` at the local build turns the
project into a live test of its own tools.

## Proposing changes

Present scoping as a short table with a reason and a cost per row:

| Plugin | Change | Why |
|---|---|---|
| `<language server>` | enable | TypeScript project; type-aware navigation |
| `<design tool>` | disable | No designs referenced here; ~2k tokens per session |

Keep the change set small. Three well-reasoned toggles get reviewed; twenty get
waved through or rejected wholesale, and neither is a decision.
