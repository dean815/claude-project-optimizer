#!/bin/bash
# project-optimizer — deterministic project scan.
#
# Emits a single JSON object describing everything about a project that can be
# established without asking. The onboard/audit skills reason over this output
# so the interview only covers what a script genuinely cannot know.
#
# Usage:
#   scan-project.sh [path] [--no-github]
#
# Always exits 0 and always emits valid JSON. Individual probes that fail are
# reported as null/false rather than aborting the scan.
#
# SECURITY: filenames from `git ls-files` are untrusted input — a repository can
# contain a file named to inject shell code. Every filename here is handled as
# data (read into a variable, quoted) and never interpolated into a command
# string. Do not reintroduce `xargs -I{}` with `sh -c`.

set -uo pipefail

DIR="${PWD}"
SKIP_GITHUB=0
for arg in "$@"; do
  case "$arg" in
    --no-github) SKIP_GITHUB=1 ;;
    -*) ;;
    *) DIR="$arg" ;;
  esac
done

# Escape a string for embedding in JSON without requiring jq — the error paths
# below must work even when jq is the thing that is missing.
json_escape() {
  printf '%s' "$1" \
    | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/	/\\t/g' \
    | tr -d '\n\r'
}
emit_error() {
  printf '{"error":"%s","path":"%s"}\n' "$(json_escape "$1")" "$(json_escape "$2")"
  exit 0
}

DIR="${DIR%/}"
[ -d "$DIR" ] || emit_error "not a directory" "$DIR"
DIR="$(cd "$DIR" && pwd)"

command -v jq >/dev/null 2>&1 || emit_error "jq is required but not installed" "$DIR"

# Bounded execution for network calls. macOS ships neither `timeout` nor
# `gtimeout` by default, so the fallback is a real watchdog, not a bare run.
run_bounded() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@" 2>/dev/null; return $?; fi
  if command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@" 2>/dev/null; return $?; fi

  local out rc pid watchdog
  out="$(mktemp)" || return 1
  "$@" >"$out" 2>/dev/null &
  pid=$!
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  watchdog=$!
  wait "$pid" 2>/dev/null; rc=$?
  kill -TERM "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  cat "$out"; rm -f "$out"
  return $rc
}

has() { [ -e "$DIR/$1" ] && echo true || echo false; }
lines_to_json() { jq -R -s 'split("\n") | map(select(length > 0))'; }
# Several probes can flag the same language (e.g. pyproject.toml and
# requirements.txt both mean "python"), so collapse duplicates.
lines_to_json_unique() { jq -R -s 'split("\n") | map(select(length > 0)) | unique'; }

# --- Git ------------------------------------------------------------------
IS_REPO=false
REMOTE=""; GH_OWNER=""; GH_REPO=""; CUR_BRANCH=""; DIRTY=false; COMMITS=0
LAST_COMMIT_EPOCH=0; LAST_COMMIT_ISO=""
if git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1; then
  IS_REPO=true
  REMOTE="$(git -C "$DIR" remote get-url origin 2>/dev/null || true)"
  CUR_BRANCH="$(git -C "$DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  COMMITS="$(git -C "$DIR" rev-list --count HEAD 2>/dev/null || echo 0)"
  [ -n "$(git -C "$DIR" status --porcelain 2>/dev/null)" ] && DIRTY=true
  # Recency — the audit skill ranks on this, so it must come from the scan
  # rather than an out-of-band git call the report cannot reproduce.
  LAST_COMMIT_EPOCH="$(git -C "$DIR" log -1 --format=%ct 2>/dev/null || echo 0)"
  if [ "${LAST_COMMIT_EPOCH:-0}" -gt 0 ] 2>/dev/null; then
    LAST_COMMIT_ISO="$(git -C "$DIR" log -1 --format=%cI 2>/dev/null || true)"
  else
    LAST_COMMIT_EPOCH=0
  fi
  if printf '%s' "$REMOTE" | grep -qi 'github\.com'; then
    SLUG="$(printf '%s' "$REMOTE" \
      | sed -E 's#^git@github\.com:##; s#^https?://github\.com/##; s#\.git$##')"
    GH_OWNER="${SLUG%%/*}"
    GH_REPO="${SLUG##*/}"
  fi
fi

# --- Stack detection ------------------------------------------------------
STACK=""
add_stack() { STACK="${STACK}$1"$'\n'; }
[ -f "$DIR/package.json" ]      && add_stack "node"
[ -f "$DIR/tsconfig.json" ]     && add_stack "typescript"
[ -f "$DIR/pyproject.toml" ]    && add_stack "python"
[ -f "$DIR/requirements.txt" ]  && add_stack "python"
[ -f "$DIR/setup.py" ]          && add_stack "python"
[ -f "$DIR/Cargo.toml" ]        && add_stack "rust"
[ -f "$DIR/go.mod" ]            && add_stack "go"
[ -f "$DIR/Gemfile" ]           && add_stack "ruby"
[ -f "$DIR/pom.xml" ]           && add_stack "java"
[ -f "$DIR/build.gradle" ]      && add_stack "java"
[ -f "$DIR/composer.json" ]     && add_stack "php"
[ -f "$DIR/Package.swift" ]     && add_stack "swift"
ls "$DIR"/*.xcodeproj >/dev/null 2>&1 && add_stack "xcode"
[ -f "$DIR/Dockerfile" ]        && add_stack "docker"
[ -f "$DIR/.claude-plugin/plugin.json" ] && add_stack "claude-plugin"
[ -f "$DIR/.claude-plugin/marketplace.json" ] && add_stack "claude-marketplace"
ls "$DIR"/*.ipynb >/dev/null 2>&1 && add_stack "notebooks"
[ -d "$DIR/notebooks" ] && add_stack "notebooks"

PKG_MANAGER="none"
[ -f "$DIR/package-lock.json" ] && PKG_MANAGER="npm"
[ -f "$DIR/yarn.lock" ]         && PKG_MANAGER="yarn"
[ -f "$DIR/pnpm-lock.yaml" ]    && PKG_MANAGER="pnpm"
[ -f "$DIR/bun.lockb" ]         && PKG_MANAGER="bun"
[ -f "$DIR/poetry.lock" ]       && PKG_MANAGER="poetry"
[ -f "$DIR/uv.lock" ]           && PKG_MANAGER="uv"

# Archetype discriminators the profiles depend on. `hasBin` separates cli-tool
# from library; `hasDataDir` is a data-analysis signal.
HAS_BIN=false
if [ -f "$DIR/package.json" ]; then
  jq -e 'has("bin")' "$DIR/package.json" >/dev/null 2>&1 && HAS_BIN=true
fi
if [ -f "$DIR/pyproject.toml" ]; then
  grep -qE '^\[project\.scripts\]|^\[tool\.poetry\.scripts\]' \
    "$DIR/pyproject.toml" 2>/dev/null && HAS_BIN=true
fi
HAS_DATA_DIR=false
[ -d "$DIR/data" ] && HAS_DATA_DIR=true

# Framework and MCP hints straight from package.json dependencies.
FRAMEWORKS=""
if [ -f "$DIR/package.json" ]; then
  DEPS="$(jq -r '((.dependencies // {}) + (.devDependencies // {})) | keys[]' \
    "$DIR/package.json" 2>/dev/null || true)"
  for f in next react vue svelte express fastify vite astro remix nuxt electron; do
    printf '%s\n' "$DEPS" | grep -qx "$f" && FRAMEWORKS="${FRAMEWORKS}${f}"$'\n'
  done
  printf '%s\n' "$DEPS" | grep -q '@modelcontextprotocol' \
    && FRAMEWORKS="${FRAMEWORKS}mcp-sdk"$'\n'
  for t in jest vitest mocha playwright @playwright/test cypress; do
    printf '%s\n' "$DEPS" | grep -qx "$t" && FRAMEWORKS="${FRAMEWORKS}test:${t}"$'\n'
  done
fi
# Word-boundary match so "mcp" inside an unrelated package name does not count.
for pyfile in "$DIR/pyproject.toml" "$DIR/requirements.txt"; do
  [ -f "$pyfile" ] || continue
  grep -qiE '(^|[^a-z0-9_.-])(fast)?mcp([^a-z0-9_.-]|$)' "$pyfile" 2>/dev/null \
    && FRAMEWORKS="${FRAMEWORKS}mcp-sdk"$'\n'
done

# --- Claude configuration -------------------------------------------------
file_bytes() { wc -c < "$1" 2>/dev/null | tr -d ' ' || echo 0; }
count_in() {  # count_in <dir> <find args…>  — 0 when the directory is absent
  local d="$1"; shift
  [ -d "$d" ] || { echo 0; return; }
  find "$d" "$@" 2>/dev/null | wc -l | tr -d ' '
}

CLAUDE_MD_BYTES=0
[ -f "$DIR/CLAUDE.md" ] && CLAUDE_MD_BYTES="$(file_bytes "$DIR/CLAUDE.md")"
AGENTS_MD_BYTES=0
[ -f "$DIR/AGENTS.md" ] && AGENTS_MD_BYTES="$(file_bytes "$DIR/AGENTS.md")"

# CLAUDE.md can be a one-line import of another file (`@AGENTS.md`). Judging it
# by its own size then calls a well-documented project empty. Follow imports one
# level, inside the project only, and report the combined size.
#
# An import path is text from a file in the repository: handled as data, and
# refused when absolute, home-relative or containing "..".
CLAUDE_IMPORTS=""
INSTRUCTION_BYTES="$CLAUDE_MD_BYTES"
if [ -f "$DIR/CLAUDE.md" ]; then
  while IFS= read -r imp; do
    [ -n "$imp" ] || continue
    case "$imp" in ""|/*|\~*|*..*) continue ;; esac
    [ -f "$DIR/$imp" ] || continue
    CLAUDE_IMPORTS="${CLAUDE_IMPORTS}${imp}"$'\n'
    INSTRUCTION_BYTES=$(( INSTRUCTION_BYTES + $(file_bytes "$DIR/$imp") ))
  done < <(grep -oE '(^|[[:space:]])@[A-Za-z0-9._/-]+' "$DIR/CLAUDE.md" 2>/dev/null \
             | sed -E 's/^[[:space:]]*@//' | sort -u | head -20)
fi
# AGENTS.md on its own, with no CLAUDE.md importing it, still documents the project.
if [ "$AGENTS_MD_BYTES" -gt 0 ] && ! printf '%s' "$CLAUDE_IMPORTS" | grep -qx 'AGENTS.md'; then
  INSTRUCTION_BYTES=$(( INSTRUCTION_BYTES + AGENTS_MD_BYTES ))
fi

RULES_COUNT="$(count_in "$DIR/.claude/rules" -type f -name '*.md')"
PROJECT_SKILLS="$(count_in "$DIR/.claude/skills" -type f -name 'SKILL.md')"
PROJECT_AGENTS="$(count_in "$DIR/.claude/agents" -type f -name '*.md')"
PROJECT_COMMANDS="$(count_in "$DIR/.claude/commands" -type f -name '*.md')"

# --- Layout ---------------------------------------------------------------
# Listed from inside $DIR so the prefix strip is a fixed "./" rather than a
# sed expression containing the (arbitrary) project path.
ROOT_FILES="$(cd "$DIR" && find . -maxdepth 1 -type f -not -name '.DS_Store' 2>/dev/null \
  | sed 's|^\./||' | sort)"
ROOT_FILE_COUNT="$(printf '%s\n' "$ROOT_FILES" | grep -c . || true)"

STRAY="$(printf '%s\n' "$ROOT_FILES" \
  | grep -iE '^(test|tmp|temp|scratch|untitled|foo|bar|copy|new|draft|notes?)[-_ .]|\.(bak|old|orig|tmp|swp|log)$|[ ]|^Untitled' \
  || true)"

# Content composition. Distinguishes a real project that simply lacks git from a
# directory that only ever held conversation context.
#
# Pruned: dependency and build trees, plus tooling state that belongs to Claude
# rather than to the project (.remember, .claude). Counting those makes an empty
# directory look substantial — a folder holding one settings.local.json is empty
# for every purpose this scan serves.
count_files() {
  find "$DIR" \
    \( -name .git -o -name node_modules -o -name .venv -o -name venv \
       -o -name vendor -o -name dist -o -name build -o -name target \
       -o -name .remember -o -name .claude -o -name site-packages \
       -o -name __pycache__ -o -name .next -o -name .cache \) -prune -o \
    -type f "$@" -print 2>/dev/null | wc -l | tr -d ' '
}
CONTENT_FILES="$(count_files ! -name .DS_Store)"
DOC_FILES="$(count_files -name '*.md')"
SOURCE_FILES="$(count_files \( \
  -name '*.py' -o -name '*.js' -o -name '*.mjs' -o -name '*.cjs' \
  -o -name '*.ts' -o -name '*.tsx' -o -name '*.jsx' -o -name '*.go' \
  -o -name '*.rs' -o -name '*.rb' -o -name '*.java' -o -name '*.swift' \
  -o -name '*.sh' -o -name '*.c' -o -name '*.cpp' -o -name '*.h' \
  -o -name '*.yml' -o -name '*.yaml' -o -name '*.toml' -o -name 'Dockerfile' \
  -o -name '*.sql' -o -name '*.ipynb' -o -name '*.html' -o -name '*.css' \
  -o -name '*.scss' -o -name '*.vue' -o -name '*.svelte' \))"

# Tracked files that probably should not be in version control.
# Template env files (.env.example and friends) are good practice, not a risk.
RISKY=""
if [ "$IS_REPO" = true ]; then
  RISKY="$(git -C "$DIR" ls-files 2>/dev/null \
    | grep -iE '(^|/)\.env($|\.)|\.(pem|key|p12|pfx|keystore|jks)$|(^|/)id_(rsa|ed25519)$|credentials\.json$|secrets?\.(json|ya?ml)$' \
    | grep -ivE '\.(example|sample|template|dist|tpl)$' \
    | head -25 || true)"
fi

# Tracked files over ~1MB. Filenames are read as data — never interpolated into
# a command string (see the SECURITY note in the header).
LARGE=""
if [ "$IS_REPO" = true ]; then
  LARGE="$(git -C "$DIR" ls-files -z 2>/dev/null \
    | while IFS= read -r -d '' f; do
        p="$DIR/$f"
        [ -f "$p" ] || continue
        s="$(wc -c < "$p" 2>/dev/null | tr -d ' ')"
        [ "${s:-0}" -gt 1048576 ] 2>/dev/null \
          && printf '%s (%sKB)\n' "$f" "$(( s / 1024 ))"
      done | head -15 || true)"
fi

# --- GitHub ---------------------------------------------------------------
GH_JSON='{"checked":false,"reason":"skipped"}'
if [ "$SKIP_GITHUB" -eq 0 ] && [ -n "$GH_OWNER" ] && command -v gh >/dev/null 2>&1; then
  REPO_VIEW="$(run_bounded 15 gh repo view "${GH_OWNER}/${GH_REPO}" \
    --json name,visibility,description,repositoryTopics,licenseInfo,defaultBranchRef,hasIssuesEnabled,isArchived \
    || true)"
  if [ -n "$REPO_VIEW" ] && printf '%s' "$REPO_VIEW" | jq empty >/dev/null 2>&1; then
    DEF_BRANCH="$(printf '%s' "$REPO_VIEW" | jq -r '.defaultBranchRef.name // "main"')"
    PROTECTED=false
    run_bounded 12 gh api \
      "repos/${GH_OWNER}/${GH_REPO}/branches/${DEF_BRANCH}/protection" \
      >/dev/null 2>&1 && PROTECTED=true

    # Listed with find + basename rather than `ls | grep`: filenames are
    # untrusted, and ls output is not safely parseable (SC2010).
    WORKFLOWS=""
    if [ -d "$DIR/.github/workflows" ]; then
      while IFS= read -r wf; do
        [ -n "$wf" ] && WORKFLOWS="${WORKFLOWS}${wf##*/}"$'\n'
      done < <(find "$DIR/.github/workflows" -maxdepth 1 -type f \
                 \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null | sort)
    fi
    ISSUE_TPLS=""
    if [ -d "$DIR/.github/ISSUE_TEMPLATE" ]; then
      while IFS= read -r it; do
        [ -n "$it" ] && ISSUE_TPLS="${ISSUE_TPLS}${it##*/}"$'\n'
      done < <(find "$DIR/.github/ISSUE_TEMPLATE" -maxdepth 1 -type f 2>/dev/null | sort)
    fi

    PR_TPL=false
    for p in .github/pull_request_template.md .github/PULL_REQUEST_TEMPLATE.md \
             docs/pull_request_template.md pull_request_template.md; do
      [ -f "$DIR/$p" ] && PR_TPL=true && break
    done
    CODEOWNERS=false
    for p in .github/CODEOWNERS CODEOWNERS docs/CODEOWNERS; do
      [ -f "$DIR/$p" ] && CODEOWNERS=true && break
    done
    DEPENDABOT=false
    { [ -f "$DIR/.github/dependabot.yml" ] || [ -f "$DIR/.github/dependabot.yaml" ]; } \
      && DEPENDABOT=true

    GH_JSON="$(jq -n \
      --argjson repo "$REPO_VIEW" \
      --argjson protected "$PROTECTED" \
      --argjson prTemplate "$PR_TPL" \
      --argjson codeowners "$CODEOWNERS" \
      --argjson dependabot "$DEPENDABOT" \
      --argjson workflows "$(printf '%s\n' "$WORKFLOWS" | lines_to_json)" \
      --argjson issueTemplates "$(printf '%s\n' "$ISSUE_TPLS" | lines_to_json)" \
      '{checked:true, exists:true, reachable:true,
        name:$repo.name, visibility:$repo.visibility,
        description:($repo.description // ""),
        archived:$repo.isArchived,
        topics:[($repo.repositoryTopics // [])[] | .name // .topic.name // empty],
        license:($repo.licenseInfo.key // null),
        defaultBranch:($repo.defaultBranchRef.name // null),
        issuesEnabled:$repo.hasIssuesEnabled,
        branchProtected:$protected,
        prTemplate:$prTemplate, codeowners:$codeowners,
        dependabot:$dependabot,
        workflows:$workflows, issueTemplates:$issueTemplates}')"
  else
    # The call failed. This is UNKNOWN, not "the repo does not exist" — a
    # timeout, a permissions error, and a deleted repo are indistinguishable here.
    GH_JSON='{"checked":true,"reachable":false,"reason":"gh call failed or timed out — repo state unknown"}'
  fi
elif [ "$SKIP_GITHUB" -eq 0 ] && [ -n "$GH_OWNER" ]; then
  GH_JSON='{"checked":false,"reason":"gh not installed"}'
elif [ "$SKIP_GITHUB" -eq 0 ] && [ "$IS_REPO" = true ] && [ -z "$REMOTE" ]; then
  GH_JSON='{"checked":true,"reachable":true,"exists":false,"reason":"git repo has no remote"}'
elif [ "$SKIP_GITHUB" -eq 0 ] && [ "$IS_REPO" = false ]; then
  GH_JSON='{"checked":true,"reachable":true,"exists":false,"reason":"not a git repo"}'
fi

# --- Standing workflows ---------------------------------------------------
# A user-level checklist of the things every project should be joined to: an
# issue tracker, an agent runner, shared instruction files. This plugin ships no
# checklist of its own. It reads one from the state directory, so what gets
# checked is the user's choice and nothing about one person's setup lives in
# this repository. See references/workflows.md.
#
# Check kinds, all of which must pass:
#   files     project-relative paths that must exist
#   contains  fixed text that must appear in a project file
#   json      a jq filter over a JSON file that must output true
# A `json` check whose file is absent reports pass:null, so a check switches
# itself off on a machine that does not have that system.
#
# SECURITY: the project path, name and repo reach jq as --arg values and are
# never interpolated into a filter or a command. A project-relative path that is
# absolute or contains ".." is refused.
# Optional checks the user declined for THIS project during onboarding. They are
# kept in the project's record, so a declined check stops being reported instead
# of coming back on every audit. Read straight from the record file: the scan
# must stay read-only, and registry.sh creates state.
# shellcheck source=scripts/lib-record.sh
. "$(dirname "$0")/lib-record.sh"
WAIVED='[]'
REC_FILE="$(po_record_file "$DIR")"
if [ -f "$REC_FILE" ]; then
  WAIVED="$(jq -c '[.answers.waived // [] | .[] | select(type == "string")]' "$REC_FILE" 2>/dev/null || true)"
  [ -n "$WAIVED" ] || WAIVED='[]'
fi

WF_FILE="${PROJECT_OPTIMIZER_WORKFLOWS:-${PROJECT_OPTIMIZER_HOME:-${HOME}/.claude/project-optimizer}/workflows.json}"
WF_JSON='{"configured":false}'

expand_home() {
  case "$1" in
    \~/*) printf '%s' "${HOME}/${1#\~/}" ;;
    *)    printf '%s' "$1" ;;
  esac
}

# Succeeds only for a path that stays inside the project.
safe_rel() {
  case "$1" in
    ""|/*|*..*) return 1 ;;
    *) return 0 ;;
  esac
}

if [ -f "$WF_FILE" ] && jq -e '(.checks | type) == "array"' "$WF_FILE" >/dev/null 2>&1; then
  REPO_SLUG=""
  if [ -n "$GH_OWNER" ]; then
    REPO_SLUG="$(printf '%s/%s' "$GH_OWNER" "$GH_REPO" | tr '[:upper:]' '[:lower:]')"
  fi
  WF_RESULTS=""
  while IFS= read -r chk; do
    [ -n "$chk" ] || continue
    applies=true
    if [ "$(printf '%s' "$chk" | jq -r '.appliesTo // "all"')" = "git" ] && [ "$IS_REPO" != true ]; then
      applies=false
    fi
    pass=true; detail=""
    # The file a `json` check reads, when it lives outside the project. A passing
    # check of that kind means the project is registered in some other system,
    # which the archive skill has to know about to deregister it.
    reads=""
    r_file="$(printf '%s' "$chk" | jq -r '.check.json.file // ""')"
    case "$r_file" in \~/*|/*) reads="$r_file" ;; esac

    if [ "$applies" = true ]; then
      # files: every listed path must exist.
      while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        if ! safe_rel "$rel"; then pass=false; detail="refused path: $rel"; break; fi
        if [ ! -e "$DIR/$rel" ]; then pass=false; detail="missing: $rel"; break; fi
      done < <(printf '%s' "$chk" | jq -r '.check.files // [] | .[]' 2>/dev/null)

      # contains: fixed text in one project file.
      if [ "$pass" = true ]; then
        c_file="$(printf '%s' "$chk" | jq -r '.check.contains.file // ""')"
        c_text="$(printf '%s' "$chk" | jq -r '.check.contains.text // ""')"
        if [ -n "$c_file" ]; then
          if ! safe_rel "$c_file"; then
            pass=false; detail="refused path: $c_file"
          elif [ ! -f "$DIR/$c_file" ]; then
            pass=false; detail="missing: $c_file"
          elif ! grep -F -q -- "$c_text" "$DIR/$c_file" 2>/dev/null; then
            pass=false; detail="$c_file does not contain: $c_text"
          fi
        fi
      fi

      # json: a jq filter over a JSON file, with optional extra files.
      if [ "$pass" = true ]; then
        j_file="$(printf '%s' "$chk" | jq -r '.check.json.file // ""')"
        if [ -n "$j_file" ]; then
          j_filter="$(printf '%s' "$chk" | jq -r '.check.json.filter // "false"')"
          j_path="$(expand_home "$j_file")"
          case "$j_path" in /*) ;; *) j_path="$DIR/$j_path" ;; esac
          WITH_ARGS=()
          with_missing=0
          while IFS=$'\t' read -r w_name w_file; do
            [ -n "$w_name" ] || continue
            case "$w_name" in *[!A-Za-z0-9_]*) continue ;; esac
            w_path="$(expand_home "$w_file")"
            case "$w_path" in /*) ;; *) w_path="$DIR/$w_path" ;; esac
            if [ -f "$w_path" ]; then
              WITH_ARGS+=(--slurpfile "$w_name" "$w_path")
            else
              with_missing=1
            fi
          done < <(printf '%s' "$chk" | jq -r '.check.json.with // {} | to_entries[] | "\(.key)\t\(.value)"' 2>/dev/null)

          if [ ! -f "$j_path" ] || [ "$with_missing" -eq 1 ]; then
            pass=null; detail="not available on this machine: $j_file"
          else
            # The empty-array expansion below is the form bash 3.2 accepts under set -u.
            j_out="$(jq -r \
              --arg path "$DIR" \
              --arg name "$(basename "$DIR")" \
              --arg repo "$REPO_SLUG" \
              --arg remote "$REMOTE" \
              ${WITH_ARGS[@]+"${WITH_ARGS[@]}"} \
              "$j_filter" "$j_path" 2>/dev/null | tail -1)" || j_out="error"
            case "$j_out" in
              true) ;;
              false|null) pass=false; detail="not recorded in $j_file" ;;
              *) pass=false; detail="the filter for this check did not return true or false" ;;
            esac
          fi
        fi
      fi
    fi

    res="$(jq -n \
      --argjson chk "$chk" \
      --argjson applies "$applies" \
      --argjson pass "$pass" \
      --arg detail "$detail" \
      --arg reads "$reads" \
      --argjson waived "$WAIVED" \
      '{id: ($chk.id // ""),
        title: ($chk.title // $chk.id // ""),
        level: (if $chk.level == "optional" then "optional" else "required" end),
        appliesTo: (if $chk.appliesTo == "git" then "git" else "all" end),
        applies: $applies,
        pass: (if $applies then $pass else null end),
        detail: $detail,
        waived: ($chk.level == "optional" and (($waived | index($chk.id // "")) != null)),
        reads: (if $reads == "" then null else $reads end),
        fix: ($chk.fix // "")}' 2>/dev/null)" || res=""
    [ -n "$res" ] && WF_RESULTS="${WF_RESULTS}${res}"$'\n'
  done < <(jq -c '.checks[]' "$WF_FILE" 2>/dev/null)

  WF_JSON="$(printf '%s' "$WF_RESULTS" | jq -s --arg source "$WF_FILE" '{
      configured: true,
      source: $source,
      checks: .,
      missingRequired: ([.[] | select(.applies and .pass == false and .level == "required")] | length),
      missingOptional: ([.[] | select(.applies and .pass == false and .level == "optional" and (.waived | not))] | length),
      waived:          ([.[] | select(.applies and .pass == false and .waived)] | length),
      unavailable:     ([.[] | select(.applies and .pass == null)] | length)
    }' 2>/dev/null)" || WF_JSON=""
  [ -n "$WF_JSON" ] || WF_JSON='{"configured":true,"error":"could not evaluate the checklist"}'
elif [ -f "$WF_FILE" ]; then
  WF_JSON='{"configured":true,"error":"workflows.json is not valid: expected an object with a checks array"}'
fi

# --- Surfaces -------------------------------------------------------------
# Where this scan is running, and what a cloud session of this project would be
# missing. A cloud session starts from a fresh clone: it gets what is committed
# and pushed, and nothing from the user's home directory. See
# references/surfaces.md.
#
# Only NAMES are read from the user's own config files. Values there can hold
# credentials and never leave those files.
IN_CLOUD=false
[ "${CLAUDE_CODE_REMOTE:-}" = "true" ] && IN_CLOUD=true
REMOTE_CONTROL=false
[ -n "${CLAUDE_CODE_BRIDGE_SESSION_ID:-}" ] && REMOTE_CONTROL=true
HOST_NAME="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"

# Claude config present in the folder that a clone would not contain.
NOT_COMMITTED=""
for rel in CLAUDE.md AGENTS.md .mcp.json .claude/settings.json \
           .claude/rules .claude/skills .claude/agents .claude/commands; do
  [ -e "$DIR/$rel" ] || continue
  if [ "$IS_REPO" != true ] \
     || [ -z "$(git -C "$DIR" ls-files -- "$rel" 2>/dev/null | head -1)" ]; then
    NOT_COMMITTED="${NOT_COMMITTED}${rel}"$'\n'
  fi
done

UNPUSHED=0
if [ "$IS_REPO" = true ]; then
  UNPUSHED="$(git -C "$DIR" rev-list --count HEAD --not --remotes 2>/dev/null || echo 0)"
fi

USER_JSON="${PROJECT_OPTIMIZER_CLAUDE_JSON:-${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json}"
USER_MCP="[]"
if [ -f "$USER_JSON" ]; then
  USER_MCP="$(jq -c --arg p "$DIR" \
    '[(.mcpServers // {} | keys[]), (.projects[$p].mcpServers // {} | keys[])] | unique' \
    "$USER_JSON" 2>/dev/null || echo '[]')"
  [ -n "$USER_MCP" ] || USER_MCP="[]"
fi
PROJECT_MCP="[]"
if [ -f "$DIR/.mcp.json" ]; then
  PROJECT_MCP="$(jq -c '.mcpServers // {} | keys' "$DIR/.mcp.json" 2>/dev/null || echo '[]')"
  [ -n "$PROJECT_MCP" ] || PROJECT_MCP="[]"
fi

USER_SETTINGS="${PROJECT_OPTIMIZER_USER_SETTINGS:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json}"
USER_PLUGINS="[]"
if [ -f "$USER_SETTINGS" ]; then
  PROJ_SETTINGS="$DIR/.claude/settings.json"
  [ -f "$PROJ_SETTINGS" ] && jq empty "$PROJ_SETTINGS" >/dev/null 2>&1 || PROJ_SETTINGS=""
  if [ -n "$PROJ_SETTINGS" ]; then
    USER_PLUGINS="$(jq -c --slurpfile proj "$PROJ_SETTINGS" \
      '[(.enabledPlugins // {}) | to_entries[] | select(.value == true) | .key]
       - [($proj[0].enabledPlugins // {}) | to_entries[] | select(.value == true) | .key]' \
      "$USER_SETTINGS" 2>/dev/null || echo '[]')"
  else
    USER_PLUGINS="$(jq -c '[(.enabledPlugins // {}) | to_entries[] | select(.value == true) | .key]' \
      "$USER_SETTINGS" 2>/dev/null || echo '[]')"
  fi
  [ -n "$USER_PLUGINS" ] || USER_PLUGINS="[]"
fi

SURFACE_JSON="$(jq -n \
  --argjson cloud "$IN_CLOUD" --argjson rc "$REMOTE_CONTROL" --arg host "$HOST_NAME" \
  --argjson hasRemote "$([ -n "$REMOTE" ] && echo true || echo false)" \
  --argjson unpushed "${UNPUSHED:-0}" \
  --argjson notCommitted "$(printf '%s' "$NOT_COMMITTED" | lines_to_json)" \
  --argjson localSettings "$(has .claude/settings.local.json)" \
  --argjson localMd "$(has CLAUDE.local.md)" \
  --argjson userMcp "$USER_MCP" --argjson projectMcp "$PROJECT_MCP" \
  --argjson userPlugins "$USER_PLUGINS" \
  '{current: {cloud:$cloud, remoteControl:$rc, host:$host},
    cloud: {hasRemote:$hasRemote, unpushedCommits:$unpushed,
            notCommitted:$notCommitted,
            localOnly:{settingsLocal:$localSettings, claudeLocalMd:$localMd},
            projectMcpServers:$projectMcp,
            userOnlyMcpServers:($userMcp - $projectMcp),
            userOnlyPlugins:$userPlugins}}' 2>/dev/null)"
[ -n "$SURFACE_JSON" ] || SURFACE_JSON='{"error":"could not evaluate surfaces"}'

# --- Coding agents --------------------------------------------------------
# A project is set up for several coding agents by default. This block reports
# how its instruction files are laid out for that, and gives a best-effort read
# of which agents have actually worked here. That read is an opinion for the
# plan to mention; it never decides what gets proposed. See references/agents.md.
#
# Each agent's own history store is read for one thing only: whether a session
# was recorded with this directory as its working directory.
GEMINI_MD_BYTES=0
[ -f "$DIR/GEMINI.md" ] && GEMINI_MD_BYTES="$(file_bytes "$DIR/GEMINI.md")"
# Text in CLAUDE.md beyond its import lines: what would stay Claude-only.
CLAUDE_OWN_BYTES=0
if [ -f "$DIR/CLAUDE.md" ]; then
  CLAUDE_OWN_BYTES="$(grep -vE '^[[:space:]]*(@[A-Za-z0-9._/-]+[[:space:]]*)*$' "$DIR/CLAUDE.md" 2>/dev/null | wc -c | tr -d ' ')"
fi
IMPORTS_AGENTS=false
printf '%s' "$CLAUDE_IMPORTS" | grep -qx 'AGENTS.md' && IMPORTS_AGENTS=true

AG_CLAUDE_DIR="${PROJECT_OPTIMIZER_CLAUDE_DIR:-${CLAUDE_CONFIG_DIR:-${HOME}/.claude}}"
AG_CODEX_DIR="${PROJECT_OPTIMIZER_CODEX_DIR:-${CODEX_HOME:-${HOME}/.codex}}"
AG_GEMINI_DIR="${PROJECT_OPTIMIZER_GEMINI_DIR:-${HOME}/.gemini}"

SIGNS_CLAUDE=""; SIGNS_CODEX=""; SIGNS_AGY=""
sign() { eval "$1=\"\${$1}\$2\"\$'\\n'"; }   # sign <VAR> <fixed text>

# In the project: files only that agent reads or writes.
for rel in CLAUDE.md CLAUDE.local.md .claude; do
  [ -e "$DIR/$rel" ] && sign SIGNS_CLAUDE "$rel"
done
for rel in .codex AGENTS.override.md; do
  [ -e "$DIR/$rel" ] && sign SIGNS_CODEX "$rel"
done
for rel in GEMINI.md .gemini .agents/rules .agent/rules .agents/rules.json; do
  [ -e "$DIR/$rel" ] && sign SIGNS_AGY "$rel"
done

# In each agent's own history.
ENC_DIR="$(printf '%s' "$DIR" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')"
if [ -n "$(find "$AG_CLAUDE_DIR/projects/$ENC_DIR" -maxdepth 1 -name '*.jsonl' 2>/dev/null | head -1)" ]; then
  sign SIGNS_CLAUDE "session history"
fi
CODEX_SESSIONS=0
if [ -d "$AG_CODEX_DIR/sessions" ]; then
  while IFS= read -r sf; do
    [ -n "$sf" ] || continue
    scwd="$(head -1 "$sf" 2>/dev/null | jq -r '.payload.cwd // .cwd // empty' 2>/dev/null || true)"
    case "$scwd" in "$DIR"|"$DIR"/*) CODEX_SESSIONS=$(( CODEX_SESSIONS + 1 )) ;; esac
  done < <(find "$AG_CODEX_DIR/sessions" -type f -name '*.jsonl' 2>/dev/null | sort -r | head -500)
fi
[ "$CODEX_SESSIONS" -gt 0 ] && sign SIGNS_CODEX "session history"
if [ -f "$AG_GEMINI_DIR/projects.json" ] \
   && jq -e --arg p "$DIR" '(.projects // {}) | has($p)' "$AG_GEMINI_DIR/projects.json" >/dev/null 2>&1; then
  sign SIGNS_AGY "session history"
fi

# In the commit log: agents sign their commits with a co-author line.
if [ "$IS_REPO" = true ]; then
  TRAILERS="$(git -C "$DIR" log -300 --format=%b 2>/dev/null | grep -iE '^co-authored-by:' || true)"
  printf '%s' "$TRAILERS" | grep -qiE 'claude'             && sign SIGNS_CLAUDE "commit co-author"
  printf '%s' "$TRAILERS" | grep -qiE 'codex'              && sign SIGNS_CODEX "commit co-author"
  printf '%s' "$TRAILERS" | grep -qiE 'antigravity|gemini' && sign SIGNS_AGY "commit co-author"
fi

AGENTS_JSON="$(jq -n \
  --argjson agentsMd "${AGENTS_MD_BYTES:-0}" --argjson claudeMd "${CLAUDE_MD_BYTES:-0}" \
  --argjson claudeOwn "${CLAUDE_OWN_BYTES:-0}" --argjson geminiMd "${GEMINI_MD_BYTES:-0}" \
  --argjson importsAgents "$IMPORTS_AGENTS" \
  --argjson sClaude "$(printf '%s' "$SIGNS_CLAUDE" | lines_to_json)" \
  --argjson sCodex "$(printf '%s' "$SIGNS_CODEX" | lines_to_json)" \
  --argjson sAgy "$(printf '%s' "$SIGNS_AGY" | lines_to_json)" \
  'def used($s): ($s | map(select(. == "session history" or . == "commit co-author")) | length) > 0;
   {
    # How the instruction files are arranged for more than one agent.
    #   shared       AGENTS.md is the source and CLAUDE.md imports it
    #   agents-only  AGENTS.md alone: Claude Code reads it only in some sessions
    #   claude-only  CLAUDE.md alone: other agents have nothing to read
    #   split        both hold their own text and can drift apart
    #   none         no instruction file
    layout: (if $agentsMd > 0 and $claudeMd > 0 and $importsAgents then "shared"
             elif $agentsMd > 0 and $claudeMd > 0 then "split"
             elif $agentsMd > 0 then "agents-only"
             elif $claudeMd > 0 then "claude-only"
             else "none" end),
    files: {agentsMdBytes:$agentsMd, claudeMdBytes:$claudeMd,
            claudeOwnBytes:$claudeOwn, geminiMdBytes:$geminiMd},
    signs: {claude:$sClaude, codex:$sCodex, antigravity:$sAgy},
    # true: a session or a signed commit was found. false: nothing was found,
    # which is not proof. Files alone show setup, not use.
    likelyUsed: {claude: used($sClaude), codex: used($sCodex), antigravity: used($sAgy)},
    warnings: [
      (if $agentsMd > 32768 then "AGENTS.md is over 32 KiB: Codex stops reading project instructions at that size by default" else empty end),
      (if $geminiMd > 0 and $agentsMd > 0 then "GEMINI.md and AGENTS.md both exist: Antigravity loads both, so text repeated in each is loaded twice" else empty end)
    ]
   }' 2>/dev/null)"
[ -n "$AGENTS_JSON" ] || AGENTS_JSON='{"error":"could not evaluate agents"}'

# --- Emit -----------------------------------------------------------------
jq -n \
  --arg path "$DIR" \
  --arg name "$(basename "$DIR")" \
  --argjson isRepo "$IS_REPO" \
  --arg remote "$REMOTE" \
  --arg ghOwner "$GH_OWNER" \
  --arg ghRepo "$GH_REPO" \
  --arg branch "$CUR_BRANCH" \
  --argjson dirty "$DIRTY" \
  --argjson commits "${COMMITS:-0}" \
  --argjson lastCommitEpoch "${LAST_COMMIT_EPOCH:-0}" \
  --arg lastCommitIso "$LAST_COMMIT_ISO" \
  --argjson contentFiles "${CONTENT_FILES:-0}" \
  --argjson docFiles "${DOC_FILES:-0}" \
  --argjson sourceFiles "${SOURCE_FILES:-0}" \
  --argjson stack "$(printf '%s\n' "$STACK" | lines_to_json_unique)" \
  --arg pkgManager "$PKG_MANAGER" \
  --argjson frameworks "$(printf '%s\n' "$FRAMEWORKS" | lines_to_json_unique)" \
  --argjson hasBin "$HAS_BIN" \
  --argjson hasDataDir "$HAS_DATA_DIR" \
  --argjson hasClaudeMd "$(has CLAUDE.md)" \
  --argjson claudeMdBytes "${CLAUDE_MD_BYTES:-0}" \
  --argjson hasAgentsMd "$(has AGENTS.md)" \
  --argjson agentsMdBytes "${AGENTS_MD_BYTES:-0}" \
  --argjson claudeImports "$(printf '%s' "$CLAUDE_IMPORTS" | lines_to_json)" \
  --argjson instructionBytes "${INSTRUCTION_BYTES:-0}" \
  --argjson hasClaudeLocalMd "$(has CLAUDE.local.md)" \
  --argjson hasLocalSettings "$(has .claude/settings.local.json)" \
  --argjson rules "${RULES_COUNT:-0}" \
  --argjson projectSkills "${PROJECT_SKILLS:-0}" \
  --argjson projectAgents "${PROJECT_AGENTS:-0}" \
  --argjson projectCommands "${PROJECT_COMMANDS:-0}" \
  --argjson hasClaudeDir "$(has .claude)" \
  --argjson hasProjectSettings "$(has .claude/settings.json)" \
  --argjson hasMcpJson "$(has .mcp.json)" \
  --argjson hasGitignore "$(has .gitignore)" \
  --argjson hasReadme "$(has README.md)" \
  --argjson hasLicense "$(has LICENSE)" \
  --argjson hasSrc "$(has src)" \
  --argjson hasTests "$([ -d "$DIR/tests" ] || [ -d "$DIR/test" ] || [ -d "$DIR/__tests__" ] && echo true || echo false)" \
  --argjson hasDocs "$(has docs)" \
  --argjson rootFileCount "${ROOT_FILE_COUNT:-0}" \
  --argjson rootFiles "$(printf '%s\n' "$ROOT_FILES" | lines_to_json)" \
  --argjson strayFiles "$(printf '%s\n' "$STRAY" | lines_to_json)" \
  --argjson riskyTracked "$(printf '%s\n' "$RISKY" | lines_to_json)" \
  --argjson largeTracked "$(printf '%s\n' "$LARGE" | lines_to_json)" \
  --argjson github "$GH_JSON" \
  --argjson workflows "$WF_JSON" \
  --argjson surfaces "$SURFACE_JSON" \
  --argjson agents "$AGENTS_JSON" \
  '{
    project: {path:$path, name:$name},
    git: {isRepo:$isRepo, remote:$remote, owner:$ghOwner, repo:$ghRepo,
          branch:$branch, dirty:$dirty, commits:$commits, hasGitignore:$hasGitignore,
          lastCommitEpoch:$lastCommitEpoch,
          lastCommit:(if $lastCommitIso == "" then null else $lastCommitIso end)},
    stack: {detected:$stack, packageManager:$pkgManager, frameworks:$frameworks,
            hasBin:$hasBin, hasDataDir:$hasDataDir},
    claude: {hasClaudeMd:$hasClaudeMd, claudeMdBytes:$claudeMdBytes,
             hasAgentsMd:$hasAgentsMd, agentsMdBytes:$agentsMdBytes,
             claudeMdImports:$claudeImports, instructionBytes:$instructionBytes,
             hasClaudeLocalMd:$hasClaudeLocalMd,
             hasClaudeDir:$hasClaudeDir, hasProjectSettings:$hasProjectSettings,
             hasLocalSettings:$hasLocalSettings, hasMcpJson:$hasMcpJson,
             rules:$rules, projectSkills:$projectSkills,
             projectAgents:$projectAgents, projectCommands:$projectCommands},
    layout: {hasReadme:$hasReadme, hasLicense:$hasLicense, hasSrc:$hasSrc,
             hasTests:$hasTests, hasDocs:$hasDocs,
             rootFileCount:$rootFileCount, rootFiles:$rootFiles,
             strayFiles:$strayFiles, riskyTracked:$riskyTracked,
             largeTracked:$largeTracked,
             contentFiles:$contentFiles, docFiles:$docFiles,
             sourceFiles:$sourceFiles},
    github: $github,
    workflows: $workflows,
    surfaces: $surfaces,
    agents: $agents
  }'

exit 0
