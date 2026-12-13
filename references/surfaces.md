# Surfaces

A project is rarely worked on from one place. The same folder can be opened in a
terminal, a desktop app, an editor, from a phone through Remote Control, on a
second machine, in a cloud session, by a scheduled run, and by an agent runner.
Onboarding has to leave the project working on every surface the user names.

## What each surface can see

| Surface | Runs where | User's own setup (`~/.claude`) | This plugin's hook and record |
|---|---|---|---|
| Terminal, desktop app, editor extension | This machine | Yes | Yes |
| Remote Control from a phone or browser | This machine | Yes | Yes |
| A second machine | That machine | Its own copy, which may differ | Its own, unless the state folder is synced |
| Scheduled or headless run on a machine | That machine | Yes | The hook fires, with nobody to answer |
| Cloud session | A fresh clone in a container | **No** | **No** |

The first two rows are one surface for onboarding purposes: everything is local.

## Cloud sessions get only what is committed

A cloud session clones the repository and nothing else.

| Carries over | Does not carry over |
|---|---|
| `CLAUDE.md`, `AGENTS.md`, `.claude/rules/` | The user's `~/.claude/CLAUDE.md` |
| `.claude/settings.json` hooks, and `deny` / `ask` rules | `allow` rules in that file |
| `.mcp.json` servers | MCP servers added at user or local scope |
| `.claude/skills/`, `agents/`, `commands/` | User-level skills, agents and commands |
| | Plugins enabled only in user settings, and marketplaces a repo declares |
| | `.claude/settings.local.json`, `CLAUDE.local.md`, anything gitignored |
| | Commits that were never pushed |

Two consequences for this plugin:

- **The hook stays silent in a cloud session.** It detects one from
  `CLAUDE_CODE_REMOTE`. Nothing recorded there would survive the container.
- **Onboarding for cloud happens on a machine.** Its job is to make sure what the
  project needs is committed and pushed.

## What the scan reports

```json
"surfaces": {
  "current": { "cloud": false, "remoteControl": false, "host": "my-laptop" },
  "cloud": {
    "hasRemote": true,
    "unpushedCommits": 0,
    "notCommitted": [".mcp.json"],
    "localOnly": { "settingsLocal": true, "claudeLocalMd": false },
    "projectMcpServers": [],
    "userOnlyMcpServers": ["my-db"],
    "userOnlyPlugins": ["some-plugin@some-marketplace"]
  }
}
```

| Field | Meaning |
|---|---|
| `current.cloud` | This scan is running in a cloud session |
| `current.host` | This machine's name. Use it to label where an answer was given |
| `cloud.hasRemote` | Without a remote there is nothing for a cloud session to clone |
| `cloud.unpushedCommits` | Commits on no remote. A cloud session will not have them |
| `cloud.notCommitted` | Claude config that exists here and is not in git |
| `cloud.localOnly` | Personal files that never travel, by design |
| `cloud.userOnlyMcpServers` | Servers configured for the user or this folder, absent from `.mcp.json`. Names only |
| `cloud.userOnlyPlugins` | Plugins on in user settings and not enabled by the project's own settings |

The last two are long lists on most machines, and most entries do not matter to
this project. They are raw material for one question, never a list of findings.

## Making a project cloud-ready

Propose these only when the user says the project is used from the cloud.

| Finding | Proposal |
|---|---|
| `hasRemote` false | Create a remote and push. Nothing else here matters until then |
| `unpushedCommits` above 0 | Push, or say plainly that cloud sessions will start behind |
| `notCommitted` lists shared config | Commit it, after checking it holds no credential or machine-specific path |
| A user-only MCP server the project depends on | Declare it in `.mcp.json`, credentials by variable name only |
| A user-only plugin the project depends on | Say it must be turned on for cloud sessions from the user's Claude account; a repository cannot switch it on |
| Work relies on personal instructions | Move what the project needs into `CLAUDE.md`. Keep the rest personal |
| The project needs credentials or installed tools | Name the variables and tools. The user adds them to the cloud environment; never write a value into the repo |

Ask which user-only servers and plugins this project needs. Do not guess from the
list, and do not propose committing all of them.

## A second machine

Per-machine parts stay per machine: local settings, personal instruction files,
anything a standing-workflow check registers on that machine. Shared parts are
whatever is committed. When the user works on the project from two machines,
prefer committed config, so both machines and the cloud agree.

## Scheduled and headless runs

There is no dependable way for the hook to tell that nobody is present. Where a
folder is used by scheduled runs, record it (onboard it or skip it) so the offer
never appears in a run that cannot answer.
