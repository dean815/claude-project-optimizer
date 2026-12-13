# Standing Workflows

## Why this exists

Anyone who works across many project folders ends up with a few things every
project should be joined to: an issue tracker, an agent runner that picks up
labelled issues, one shared instruction file, a config for a second coding agent.

Those are personal. This plugin cannot know them, so it ships no list of its own.
It reads yours, checks each project against it, and offers to close the gaps.

## The checklist file

Write your checklist as JSON at:

```
~/.claude/project-optimizer/workflows.json
```

`PROJECT_OPTIMIZER_HOME` relocates that directory, and `PROJECT_OPTIMIZER_WORKFLOWS`
names the file directly. With no file, this whole area is skipped and nothing is
said about it.

`workflows.example.json` beside this document is a starting point. Copy it, then
replace the paths and filters with your own.

```json
{
  "version": 1,
  "checks": [
    {
      "id": "instruction-files",
      "title": "AGENTS.md is the source and CLAUDE.md imports it",
      "appliesTo": "git",
      "level": "required",
      "check": {
        "files": ["AGENTS.md", "CLAUDE.md"],
        "contains": { "file": "CLAUDE.md", "text": "@AGENTS.md" }
      },
      "fix": "Make AGENTS.md the source of truth and import it from CLAUDE.md."
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `id` | Short name, unique in the file |
| `title` | What must be true, as a statement. Shown to the user |
| `appliesTo` | `all` (the default) or `git`. A `git` check is skipped for a folder that is not a repository |
| `level` | `required` (the default) or `optional`. Optional means the user decides per project |
| `check` | What to test. See below |
| `fix` | How to put it right, in your own words. Read by the agent when it proposes a plan |

## The three kinds of check

A check can use any combination. All parts must pass.

**`files`** lists paths, relative to the project, that must exist.

```json
"check": { "files": [".codex/config.toml"] }
```

**`contains`** names one project file and a piece of fixed text it must contain.

```json
"check": { "contains": { "file": "CLAUDE.md", "text": "@AGENTS.md" } }
```

**`json`** runs a `jq` filter over a JSON file and passes when the filter outputs
`true`. The file can be anywhere: `~/` is expanded, and a relative path is taken
from the project.

```json
"check": {
  "json": {
    "file": "~/.config/my-tracker/projects.json",
    "filter": "(.projects[$path].status // \"\") | IN(\"tracked\", \"declined\")"
  }
}
```

Four variables are available to the filter:

| Variable | Value |
|---|---|
| `$path` | The project's absolute path |
| `$name` | The project folder's name |
| `$repo` | `owner/name` on GitHub, lower case. Empty when there is no GitHub remote |
| `$remote` | The `origin` remote address as git reports it |

To consult a second file in the same filter, name it under `with`. Each entry
becomes a variable holding that file's content as a one-item array.

```json
"json": {
  "file": "~/.config/my-runner/config.json",
  "with": { "tracker": "~/.config/my-tracker/projects.json" },
  "filter": "($tracker[0].projects[$path].label // \"\") as $l | any(.repos[]?; .label == $l)"
}
```

## A check that cannot run

When the file a `json` check needs is not on this machine, the check reports
`pass: null` instead of failing. A checklist shared across machines therefore
switches each check off wherever that system is not installed.

## What the scan reports

`scripts/scan-project.sh` adds a `workflows` block to its output:

```json
{
  "configured": true,
  "source": "/Users/you/.claude/project-optimizer/workflows.json",
  "checks": [
    {
      "id": "instruction-files",
      "title": "AGENTS.md is the source and CLAUDE.md imports it",
      "level": "required",
      "appliesTo": "git",
      "applies": true,
      "pass": false,
      "detail": "missing: AGENTS.md",
      "waived": false,
      "reads": null,
      "fix": "Make AGENTS.md the source of truth and import it from CLAUDE.md."
    }
  ],
  "missingRequired": 1,
  "missingOptional": 0,
  "waived": 0,
  "unavailable": 0
}
```

| `pass` | Meaning |
|---|---|
| `true` | The project meets this check |
| `false` | It does not. `detail` says what was missing |
| `null` | The check does not apply here, or the system it reads is not on this machine |

`waived` is true when the user declined this optional check for this project
during onboarding. The decision is kept in the project's record, the check drops
out of `missingOptional`, and neither skill raises it again. Only an optional
check can be waived. To bring one back, remove its id from `answers.waived` in
the record.

`reads` is the file a `json` check consults when that file is outside the project,
and `null` otherwise. A passing check with a `reads` value means the project is
registered in that system, which is how `archive` knows what to deregister.

Without a checklist the block is `{"configured": false}`. A checklist that is not
valid JSON, or has no `checks` array, gives `{"configured": true, "error": "..."}`
and the rest of the scan is unaffected.

## How the skills use it

**`onboard`** turns each applying check with `pass: false` into one plan item. The
item uses the check's `title`, and the check's `fix` says what to propose. Required
items are proposed. Optional items are asked about, never assumed.

**`audit`** reports a failing required check as a Gap and a failing optional check
as Polish. In batch mode the table carries each project's `missingRequired` and
`missingOptional` counts.

Both skills stay silent about a check with `pass: null`, and about a failing
optional check with `waived: true`.

## Writing the `fix` text

The agent reads `fix` as your instruction for putting the project right. Write it
the way you would brief a colleague: name the command or skill to run, say what must
never happen, and say when the item does not apply. An optional check should say who
it is for, so the agent can ask the right question.

## Safety

- A path in `files` or `contains` must stay inside the project. An absolute path, or
  one containing `..`, is refused and the check fails with `refused path`.
- The project's path, name and repo reach `jq` as arguments. They are never pasted
  into a filter or a command, so an oddly named folder cannot change what runs.
- A filter only reads. Still, the checklist is your own file and the scan runs what
  it says: do not paste in a filter you have not read.
