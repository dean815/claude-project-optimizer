#!/bin/bash
# project-optimizer — regression tests.
#
# Each test guards a bug that actually shipped or nearly shipped. Run before
# committing changes to anything in scripts/.
#
#   bash tests/run.sh

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"

# mktemp returns /var/folders/… on macOS, which session-start.sh correctly
# suppresses as noise. Hook tests therefore need a fixture somewhere the hook
# would genuinely fire, or they pass for the wrong reason.
HOOK_TMP="$ROOT/.test-tmp"
rm -rf "$HOOK_TMP"
trap 'rm -rf "$TMP" "$HOOK_TMP"' EXIT

# Redirect all plugin state into the sandbox. Without this the suite writes
# fixture entries into the user's real ~/.claude/project-optimizer/registry.json,
# which it did until this was added.
export PROJECT_OPTIMIZER_HOME="$TMP/state"
mkdir -p "$PROJECT_OPTIMIZER_HOME"
# The scan reads the names of the user's own MCP servers and plugins. Point it
# at files that do not exist, so results never depend on the machine running
# the suite. Individual tests override these with fixtures.
export PROJECT_OPTIMIZER_CLAUDE_JSON="$TMP/no-claude.json"
export PROJECT_OPTIMIZER_USER_SETTINGS="$TMP/no-settings.json"
# A suite started from inside a cloud or Remote Control session must not
# inherit that session's markers.
unset CLAUDE_CODE_REMOTE CLAUDE_CODE_BRIDGE_SESSION_ID

PASS=0; FAIL=0
ok()  { printf '  ok    %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert() { if [ "$1" = "true" ]; then ok "$2"; else bad "$2"; fi; }

command -v jq >/dev/null 2>&1 || { echo "jq is required to run these tests"; exit 1; }

# A repo whose tracked filename is crafted to break out of a shell string,
# plus a file large enough for the oversized-file probe to find.
make_fixture() {
  local d="$1"
  mkdir -p "$d"
  (
    cd "$d" || exit 1
    git init -q .
    git config user.email test@example.com
    git config user.name test
    evil='a"; touch PWNED; echo ".txt'
    printf 'x' > "$evil"
    dd if=/dev/zero of=big.bin bs=1024 count=1200 2>/dev/null
    git add -A >/dev/null 2>&1
    git commit -qm fixture >/dev/null 2>&1
  )
}

echo "project-optimizer regression tests"
echo

# --------------------------------------------------------------------------
echo "[security]"
REPO="$TMP/evil"
make_fixture "$REPO"
rm -f "$TMP/PWNED" "$REPO/PWNED"
( cd "$TMP" && bash "$ROOT/scripts/scan-project.sh" "$REPO" --no-github >/dev/null 2>&1 )
if [ -f "$TMP/PWNED" ] || [ -f "$REPO/PWNED" ]; then
  bad "tracked filename cannot inject shell code"
else
  ok "tracked filename cannot inject shell code"
fi

# The injected fragment used to surface as a bogus extra array entry.
ENTRIES="$(bash "$ROOT/scripts/scan-project.sh" "$REPO" --no-github 2>/dev/null \
  | jq -r '.layout.largeTracked | length')"
assert "$([ "${ENTRIES:-0}" -eq 1 ] && echo true || echo false)" \
  "largeTracked reports exactly the one oversized file (got ${ENTRIES:-0})"

# --------------------------------------------------------------------------
echo
echo "[probes]"
# BSD xargs -I truncated at 255 bytes, silently emptying this probe on long paths.
DEEP="$TMP/a/very/deeply/nested/path/that/exceeds/the/bsd/xargs/limit/for/sure/ok"
mkdir -p "$DEEP" && cp -R "$REPO/." "$DEEP/" 2>/dev/null
FOUND="$(bash "$ROOT/scripts/scan-project.sh" "$DEEP" --no-github 2>/dev/null \
  | jq -r '.layout.largeTracked | length')"
assert "$([ "${FOUND:-0}" -ge 1 ] && echo true || echo false)" \
  "largeTracked still works from a long path"

# .env.example is good practice and must not be flagged as a leaked secret.
SAFE="$TMP/safe"
mkdir -p "$SAFE"
( cd "$SAFE" && git init -q . && git config user.email t@e.com && git config user.name t \
  && printf 'API_KEY=\n' > .env.example && git add -A >/dev/null 2>&1 \
  && git commit -qm x >/dev/null 2>&1 )
RISKY="$(bash "$ROOT/scripts/scan-project.sh" "$SAFE" --no-github 2>/dev/null \
  | jq -r '.layout.riskyTracked | length')"
assert "$([ "${RISKY:-1}" -eq 0 ] && echo true || echo false)" \
  ".env.example is not flagged as risky"

# Error paths must still emit parseable JSON — skills are told to read it.
bash "$ROOT/scripts/scan-project.sh" '/nonexistent/pa"th' --no-github 2>/dev/null \
  | jq empty >/dev/null 2>&1 \
  && ok "invalid path still emits valid JSON" \
  || bad "invalid path still emits valid JSON"

# --------------------------------------------------------------------------
echo
echo "[composition]"
# The audit skill ranks on recency, so it must come from the scan.
LCE="$(bash "$ROOT/scripts/scan-project.sh" "$REPO" --no-github 2>/dev/null \
  | jq -r '.git.lastCommitEpoch')"
assert "$([ "${LCE:-0}" -gt 0 ] && echo true || echo false)" \
  "lastCommitEpoch is populated for a repo"

NOREPO="$TMP/plain"; mkdir -p "$NOREPO"; printf 'hi\n' > "$NOREPO/notes.md"
NR="$(bash "$ROOT/scripts/scan-project.sh" "$NOREPO" --no-github 2>/dev/null)"
assert "$([ "$(printf '%s' "$NR" | jq -r '.git.lastCommit')" = "null" ] && echo true || echo false)" \
  "lastCommit is null outside a repo"

# A directory holding only conversation history is empty, not substantial:
# .remember/ must be pruned or every workspace looks like a real project.
WS="$TMP/workspace"; mkdir -p "$WS/.remember"
for i in 1 2 3 4 5; do printf 'log\n' > "$WS/.remember/day-$i.md"; done
printf '# notes\n' > "$WS/plan.md"
WSJ="$(bash "$ROOT/scripts/scan-project.sh" "$WS" --no-github 2>/dev/null)"
CF="$(printf '%s' "$WSJ" | jq -r '.layout.contentFiles')"
SF="$(printf '%s' "$WSJ" | jq -r '.layout.sourceFiles')"
DF="$(printf '%s' "$WSJ" | jq -r '.layout.docFiles')"
assert "$([ "${CF:-0}" -eq 1 ] && echo true || echo false)" \
  ".remember/ is excluded from contentFiles (got ${CF:-?}, want 1)"
assert "$([ "${SF:-1}" -eq 0 ] && [ "${DF:-0}" -eq 1 ] && echo true || echo false)" \
  "docs-only directory reads as context-workspace (source=${SF:-?}, docs=${DF:-?})"

# A real project that merely lacks git must NOT read as a workspace.
INFRA="$TMP/infra"; mkdir -p "$INFRA"
printf 'services:\n' > "$INFRA/docker-compose.yml"
printf '#!/bin/bash\n' > "$INFRA/deploy.sh"
printf '# readme\n' > "$INFRA/README.md"
ISF="$(bash "$ROOT/scripts/scan-project.sh" "$INFRA" --no-github 2>/dev/null \
  | jq -r '.layout.sourceFiles')"
assert "$([ "${ISF:-0}" -ge 2 ] && echo true || echo false)" \
  "un-gitted infra project is not mistaken for notes (source=${ISF:-?})"

# Claude's own config is tooling state, not project content. A directory holding
# only settings.local.json is empty for every purpose this scan serves.
CFGONLY="$TMP/cfgonly"; mkdir -p "$CFGONLY/.claude"
printf '{}\n' > "$CFGONLY/.claude/settings.local.json"
CC="$(bash "$ROOT/scripts/scan-project.sh" "$CFGONLY" --no-github 2>/dev/null \
  | jq -r '.layout.contentFiles')"
assert "$([ "${CC:-1}" -eq 0 ] && echo true || echo false)" \
  ".claude/ is excluded from contentFiles (got ${CC:-?}, want 0)"

# Empty directory.
mkdir -p "$TMP/void"
VCF="$(bash "$ROOT/scripts/scan-project.sh" "$TMP/void" --no-github 2>/dev/null \
  | jq -r '.layout.contentFiles')"
assert "$([ "${VCF:-1}" -eq 0 ] && echo true || echo false)" \
  "empty directory reports contentFiles 0"

# --------------------------------------------------------------------------
echo
echo "[hook]"
# Fixture in a location the hook treats as a real project, not a noise dir.
HOOK_REPO="$HOOK_TMP/proj"
make_fixture "$HOOK_REPO"
bash "$ROOT/scripts/registry.sh" remove "$HOOK_REPO" >/dev/null 2>&1

# SessionStart fires on compaction and /clear too; re-offering then interrupts work.
for src in startup resume; do
  OUT="$(echo "{\"cwd\":\"$HOOK_REPO\",\"source\":\"$src\"}" | bash "$ROOT/scripts/session-start.sh")"
  assert "$([ -n "$OUT" ] && echo true || echo false)" "hook fires on '$src'"
done
# A fork (/branch, --fork-session, a conversation moved to the background) is
# not a new session in the directory either. It was offered until 0.5.0.
for src in compact clear fork; do
  OUT="$(echo "{\"cwd\":\"$HOOK_REPO\",\"source\":\"$src\"}" | bash "$ROOT/scripts/session-start.sh")"
  assert "$([ -z "$OUT" ] && echo true || echo false)" "hook is silent on '$src'"
done

# A cloud session discards its home directory, so nothing recorded there
# survives and the offer would return on every session.
OUT="$(echo "{\"cwd\":\"$HOOK_REPO\",\"source\":\"startup\"}" | CLAUDE_CODE_REMOTE=true bash "$ROOT/scripts/session-start.sh")"
assert "$([ -z "$OUT" ] && echo true || echo false)" "hook is silent in a cloud session"
OUT="$(echo "{\"cwd\":\"$HOOK_REPO\",\"source\":\"startup\"}" | CLAUDE_CODE_REMOTE=false bash "$ROOT/scripts/session-start.sh")"
assert "$([ -n "$OUT" ] && echo true || echo false)" "hook still fires when CLAUDE_CODE_REMOTE is not 'true'"

# Noise directories must never be offered.
for d in "$HOME" "$HOME/Downloads" /tmp /private/tmp "$HOME/.claude"; do
  OUT="$(echo "{\"cwd\":\"$d\",\"source\":\"startup\"}" | bash "$ROOT/scripts/session-start.sh")"
  assert "$([ -z "$OUT" ] && echo true || echo false)" "hook is silent in $d"
done

# Worktrees belong to their parent. A session opening in a linked worktree must
# be offered under the PARENT path (about half of all sessions on a
# worktree-heavy setup start there — skipping them hid the offer for weeks), and
# recording the parent must silence the worktree.
WT="$HOOK_REPO/.claude/worktrees/scratch"
git -C "$HOOK_REPO" worktree add -q "$WT" -b wt-test >/dev/null 2>&1
OUT="$(echo "{\"cwd\":\"$WT\",\"source\":\"startup\"}" | bash "$ROOT/scripts/session-start.sh")"
assert "$([ -n "$OUT" ] && echo true || echo false)" "hook fires in a linked worktree"
assert "$(grep -q "($HOOK_REPO)" <<<"$OUT" && echo true || echo false)" \
  "worktree offer names the parent repo path"
assert "$(grep -q "worktree ($WT)" <<<"$OUT" && echo true || echo false)" \
  "worktree offer says which worktree it came from"
bash "$ROOT/scripts/registry.sh" set "$HOOK_REPO" declined >/dev/null
OUT="$(echo "{\"cwd\":\"$WT\",\"source\":\"startup\"}" | bash "$ROOT/scripts/session-start.sh")"
assert "$([ -z "$OUT" ] && echo true || echo false)" "recording the parent silences its worktree"
bash "$ROOT/scripts/registry.sh" remove "$HOOK_REPO" >/dev/null
git -C "$HOOK_REPO" worktree remove --force "$WT" >/dev/null 2>&1

# The offer must be raised after the first request, never dropped because the
# session opened with a task — that clause made it silently repeat forever.
grep -qiE 'already mid-task, stay silent' "$ROOT/scripts/session-start.sh" \
  && bad "offer text no longer tells the model to stay silent mid-task" \
  || ok "offer text no longer tells the model to stay silent mid-task"
OUT="$(echo "{\"cwd\":\"$HOOK_REPO\",\"source\":\"startup\"}" | bash "$ROOT/scripts/session-start.sh")"
assert "$(grep -q 'handle that request first' <<<"$OUT" && echo true || echo false)" \
  "offer text defers to after the first request"

# The offer must not hardcode a personal name or gendered pronouns.
grep -qE '\bDean\b|\bhe\b|\bhis\b' "$ROOT/scripts/session-start.sh" \
  && bad "hook text is audience-neutral" \
  || ok "hook text is audience-neutral"

# --------------------------------------------------------------------------
echo
echo "[registry]"
# die inside a command substitution killed only the subshell; callers saw success.
bash "$ROOT/scripts/registry.sh" get >/dev/null 2>&1
assert "$([ $? -ne 0 ] && echo true || echo false)" "get without a path exits non-zero"
bash "$ROOT/scripts/registry.sh" remove >/dev/null 2>&1
assert "$([ $? -ne 0 ] && echo true || echo false)" "remove without a path exits non-zero"

# A relative key never matched the hook's absolute cwd, so skips silently failed.
( cd "$TMP" && bash "$ROOT/scripts/registry.sh" set "./evil" declined >/dev/null 2>&1 )
STORED="$(bash "$ROOT/scripts/registry.sh" list 2>/dev/null | grep -c "$TMP" || true)"
assert "$([ "${STORED:-0}" -ge 1 ] && echo true || echo false)" \
  "relative paths are stored as absolute"

# Recorded directories must actually silence the hook. Uses the non-noise
# fixture so a pass means the registry worked, not that the path was ignored.
bash "$ROOT/scripts/registry.sh" set "$HOOK_REPO" optimized claude-plugin >/dev/null 2>&1
OUT="$(echo "{\"cwd\":\"$HOOK_REPO\",\"source\":\"startup\"}" | bash "$ROOT/scripts/session-start.sh")"
assert "$([ -z "$OUT" ] && echo true || echo false)" \
  "a recorded directory silences the hook"
bash "$ROOT/scripts/registry.sh" remove "$HOOK_REPO" >/dev/null 2>&1

# Regression: this suite once wrote its fixtures into the user's real registry.
assert "$([ -n "$(find "$PROJECT_OPTIMIZER_HOME/records" -name '*.json' 2>/dev/null | head -1)" ] && echo true || echo false)" \
  "PROJECT_OPTIMIZER_HOME redirects registry writes"
REAL_REG="$HOME/.claude/project-optimizer"
if [ -d "$REAL_REG" ] && grep -rq "$TMP" "$REAL_REG" 2>/dev/null; then
  bad "tests do not touch the real registry"
else
  ok "tests do not touch the real registry"
fi

# --------------------------------------------------------------------------
echo
echo "[archive-preflight]"
AR="$TMP/arch"; make_fixture "$AR"
PF() { bash "$ROOT/scripts/archive-preflight.sh" "$AR" --no-github 2>/dev/null; }

# No remote at all: every commit exists only here.
UP="$(PF | jq -r '.git.unpushed')"
NU="$(PF | jq -r '.git.noUpstream')"
assert "$([ "${UP:-0}" -gt 0 ] && [ "$NU" = "true" ] && echo true || echo false)" \
  "no-remote repo reports its commits as unpushed"

# Untracked credentials vanish with the directory — git preserves nothing.
printf 'SECRET=1\n' > "$AR/.env"
printf 'SECRET=\n' > "$AR/.env.example"
UTS="$(PF | jq -r '.untrackedSensitive | join(",")')"
assert "$(grep -q '^\.env$' <<<"$UTS" && echo true || echo false)" \
  "untracked .env is flagged (got: ${UTS:-none})"
assert "$(grep -q 'example' <<<"$UTS" && echo false || echo true)" \
  ".env.example is not flagged as sensitive"

# Stashes are invisible once a directory moves.
( cd "$AR" && printf 'change\n' >> big.bin && git stash -q 2>/dev/null ) || true
assert "$([ "$(PF | jq -r '.git.stashes')" -gt 0 ] && echo true || echo false)" \
  "stashes are detected"

# Pushing to a real (local, bare) remote must clear the unpushed count.
BARE="$TMP/bare.git"; git init -q --bare "$BARE" 2>/dev/null
( cd "$AR" && git remote add origin "$BARE" >/dev/null 2>&1 \
  && git push -q -u origin HEAD >/dev/null 2>&1 ) || true
assert "$([ "$(PF | jq -r '.git.unpushed')" -eq 0 ] && echo true || echo false)" \
  "unpushed drops to zero after pushing"

# Regression: counting all of HEAD reported the entire history for a detached
# checkout that was in fact fully pushed.
( cd "$AR" && git checkout -q --detach HEAD >/dev/null 2>&1 ) || true
assert "$([ "$(PF | jq -r '.git.unpushed')" -eq 0 ] && echo true || echo false)" \
  "detached HEAD already on the remote is not counted as unpushed"

# Blockers must surface for a project with real problems.
assert "$([ "$(bash "$ROOT/scripts/archive-preflight.sh" "$REPO" --no-github 2>/dev/null \
  | jq -r '.blockers | length')" -gt 0 ] && echo true || echo false)" \
  "blockers are reported for an unpushed repo"

# Claude's own state for a project. A fake config directory stands in for
# ~/.claude so nothing depends on the machine running the suite.
CD="$TMP/claude-dir"; ENC="$(printf '%s' "$AR" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$CD/sessions" "$CD/projects/$ENC/memory" "$CD/projects/other-proj/memory"
printf 'note\n' > "$CD/projects/$ENC/memory/MEMORY.md"
printf 'note\n' > "$CD/projects/other-proj/memory/MEMORY.md"
printf '{"projects":{"%s":{"mcpServers":{"local-db":{"env":{"K":"sk-archive-secret"}}},"allowedTools":["a","b"]},"%s/.claude/worktrees/w":{},"/somewhere/else":{}}}\n' \
  "$AR" "$AR" > "$TMP/arch-claude.json"
APF() { PROJECT_OPTIMIZER_CLAUDE_DIR="$CD" PROJECT_OPTIMIZER_CLAUDE_JSON="$TMP/arch-claude.json" \
  bash "$ROOT/scripts/archive-preflight.sh" "$AR" --no-github 2>/dev/null; }
A1="$(APF)"
# Memory with no transcript beside it has no cwd to match on; it was invisible.
assert "$(printf '%s' "$A1" | jq -e '.memory.files == 1 and (.memory.dirs | length) == 1' >/dev/null 2>&1 && echo true || echo false)" \
  "the project's memory folder is listed, another project's is not"
assert "$(printf '%s' "$A1" | jq -e '.claudeConfig.count == 2 and (.claudeConfig.entries[0].mcpServers == ["local-db"])' >/dev/null 2>&1 && echo true || echo false)" \
  "the folder's config entries are reported, worktree included, by name"
assert "$(grep -q 'sk-archive-secret' <<<"$A1" && echo false || echo true)" \
  "no value from Claude's config reaches the preflight output"
assert "$(printf '%s' "$A1" | jq -e '.runningSessions == []' >/dev/null 2>&1 && echo true || echo false)" \
  "no session is reported when none is running"
# A live session in the folder blocks; a dead one, or one elsewhere, does not.
printf '{"pid":%s,"cwd":"%s"}\n' "$$" "$AR/sub" > "$CD/sessions/live.json"
printf '{"pid":999999,"cwd":"%s"}\n' "$AR" > "$CD/sessions/dead.json"
printf '{"pid":%s,"cwd":"%s-other"}\n' "$$" "$AR" > "$CD/sessions/elsewhere.json"
printf 'not json' > "$CD/sessions/broken.json"
A2="$(APF)"
assert "$(printf '%s' "$A2" | jq -e --argjson me "$$" '[.runningSessions[].pid] == [$me]' >/dev/null 2>&1 && echo true || echo false)" \
  "only a live session inside the folder is reported"
assert "$(printf '%s' "$A2" | jq -e '.blockers[0] | test("CLAUDE SESSION IS RUNNING")' >/dev/null 2>&1 && echo true || echo false)" \
  "a running session is the first blocker"

bash "$ROOT/scripts/archive-preflight.sh" '/nonexistent/pa"th' --no-github 2>/dev/null \
  | jq empty >/dev/null 2>&1 \
  && ok "preflight emits valid JSON for a bad path" \
  || bad "preflight emits valid JSON for a bad path"

# A remote-tracking ref is a local cache and can be arbitrarily stale. When
# another clone force-pushes over these commits, @{u}..HEAD still reports 0
# while the remote no longer has them — reporting that as "safe to archive"
# would delete the only copy. Reproduced here entirely locally.
SR="$TMP/stale"; make_fixture "$SR"
BARE2="$TMP/bare2.git"; git init -q --bare "$BARE2" 2>/dev/null
BR="$(git -C "$SR" rev-parse --abbrev-ref HEAD 2>/dev/null)"
( cd "$SR" && git remote add origin "$BARE2" >/dev/null 2>&1 \
  && git push -q -u origin HEAD >/dev/null 2>&1 ) || true
OTHER="$TMP/other"; mkdir -p "$OTHER"
( cd "$OTHER" && git init -q . && git config user.email t@example.com \
  && git config user.name test && printf 'unrelated\n' > f.txt \
  && git add -A >/dev/null 2>&1 && git commit -qm unrelated >/dev/null 2>&1 \
  && git remote add origin "$BARE2" >/dev/null 2>&1 \
  && git push -qf origin "HEAD:refs/heads/$BR" >/dev/null 2>&1 ) || true

SP_JSON="$(bash "$ROOT/scripts/archive-preflight.sh" "$SR" 2>/dev/null)"
S_UNPUSHED="$(printf '%s' "$SP_JSON" | jq -r '.git.unpushed')"
S_ONREMOTE="$(printf '%s' "$SP_JSON" | jq -r '.git.headOnRemote')"
assert "$([ "${S_UNPUSHED:-1}" -eq 0 ] && echo true || echo false)" \
  "stale tracking ref still reports 0 unpushed (the trap)"
assert "$([ "$S_ONREMOTE" = "false" ] && echo true || echo false)" \
  "force-pushed-over HEAD is detected as absent from the remote"
assert "$(printf '%s' "$SP_JSON" | jq -e '.blockers | map(select(test("ON NO CONFIGURED REMOTE"))) | length > 0' >/dev/null 2>&1 && echo true || echo false)" \
  "stale remote raises a blocker despite unpushed == 0"

# The blocker must not overclaim: it only checked remotes, so it cannot assert the
# commits exist nowhere else. A second copy in a non-remote (often private) repo
# is common, and asserting uniqueness led to a wrong conclusion in real use.
assert "$(printf '%s' "$SP_JSON" | jq -e '.blockers | map(select(test("exist only in this clone"))) | length == 0' >/dev/null 2>&1 && echo true || echo false)" \
  "blocker does not claim uniqueness it did not verify"

# A second remote holding the history counts. Checking only `origin` reported a
# fully-backed-up repo as unbacked.
BACKUP="$TMP/backup.git"; git init -q --bare "$BACKUP" 2>/dev/null
( cd "$SR" && git remote add backup "$BACKUP" >/dev/null 2>&1 \
  && git push -q backup HEAD:refs/heads/main >/dev/null 2>&1 ) || true
MR_JSON="$(bash "$ROOT/scripts/archive-preflight.sh" "$SR" 2>/dev/null)"
assert "$([ "$(printf '%s' "$MR_JSON" | jq -r '.git.headOnRemote')" = "true" ] && echo true || echo false)" \
  "HEAD on a non-origin remote counts as backed up"
assert "$(printf '%s' "$MR_JSON" | jq -e '.git.remotesWithHead | index("backup") != null' >/dev/null 2>&1 && echo true || echo false)" \
  "the remote holding HEAD is named in remotesWithHead"
assert "$(printf '%s' "$MR_JSON" | jq -e '.blockers | map(select(test("ON NO CONFIGURED REMOTE"))) | length == 0' >/dev/null 2>&1 && echo true || echo false)" \
  "no unbacked blocker once another remote has the history"

# --------------------------------------------------------------------------
echo
echo "[manifest]"
for f in .claude-plugin/plugin.json hooks/hooks.json; do
  jq empty "$ROOT/$f" >/dev/null 2>&1 && ok "$f is valid JSON" || bad "$f is valid JSON"
done
jq -e '.hooks.SessionStart' "$ROOT/hooks/hooks.json" >/dev/null 2>&1 \
  && ok "hooks.json uses the wrapped plugin format" \
  || bad "hooks.json uses the wrapped plugin format"
for f in "$ROOT"/scripts/*.sh "$ROOT"/tests/*.sh; do
  bash -n "$f" 2>/dev/null && ok "$(basename "$f") parses" || bad "$(basename "$f") parses"
done

# --------------------------------------------------------------------------
echo
echo "[standing workflows]"
# The checklist is the user's own file. These tests feed the scan fixture
# checklists through PROJECT_OPTIMIZER_WORKFLOWS and never read a real one.
SCAN="$ROOT/scripts/scan-project.sh"
WFR="$TMP/wf repo"     # the space is deliberate: $path must reach jq intact
WFN="$TMP/wf-plain"
mkdir -p "$WFR" "$WFN"
( cd "$WFR" && git init -q && git remote add origin git@github.com:Example/Thing.git \
  && printf '@AGENTS.md\n' > CLAUDE.md && : > AGENTS.md )
: > "$WFN/notes.md"
WFR_ABS="$(cd "$WFR" && pwd)"
wfpass()   { printf '%s' "$1" | jq -r --arg id "$2" '.checks[] | select(.id == $id) | .pass | tostring'; }
wfdetail() { printf '%s' "$1" | jq -r --arg id "$2" '.checks[] | select(.id == $id) | .detail'; }
is() { [ "$1" = "$2" ] && echo true || echo false; }

NOCL="$(PROJECT_OPTIMIZER_WORKFLOWS="$TMP/absent.json" bash "$SCAN" "$WFR" --no-github 2>/dev/null \
  | jq -c '.workflows')"
assert "$(is "$NOCL" '{"configured":false}')" "no checklist file reports configured:false"

jq -n --arg p "$WFR_ABS" '{projects: {($p): {status: "tracked"}}}' > "$TMP/tracker.json"
cat > "$TMP/wf.json" <<EOF
{"version":1,"checks":[
 {"id":"files","appliesTo":"git","check":{"files":["AGENTS.md","CLAUDE.md"],"contains":{"file":"CLAUDE.md","text":"@AGENTS.md"}}},
 {"id":"absent-file","appliesTo":"git","level":"optional","check":{"files":[".codex/config.toml"]},"fix":"add it"},
 {"id":"tracker","check":{"json":{"file":"$TMP/tracker.json","filter":"(.projects[\$path].status // \"\") == \"tracked\""}}},
 {"id":"repo-var","appliesTo":"git","check":{"json":{"file":"$TMP/tracker.json","filter":"\$repo == \"example/thing\" and \$name == \"wf repo\""}}},
 {"id":"with","check":{"json":{"file":"$TMP/tracker.json","with":{"t":"$TMP/tracker.json"},"filter":"(\$t[0].projects | length) == 1"}}},
 {"id":"gone","level":"optional","check":{"json":{"file":"$TMP/not-installed.json","filter":"true"}}},
 {"id":"escape","check":{"files":["../tracker.json"]}},
 {"id":"abs","check":{"contains":{"file":"/etc/hosts","text":"localhost"}}}
]}
EOF
WF="$(PROJECT_OPTIMIZER_WORKFLOWS="$TMP/wf.json" bash "$SCAN" "$WFR" --no-github 2>/dev/null \
  | jq -c '.workflows')"
assert "$(is "$(wfpass "$WF" files)" true)"       "files and contains pass together"
assert "$(is "$(wfpass "$WF" absent-file)" false)" "a missing file fails its check"
assert "$(is "$(wfpass "$WF" tracker)" true)"     "a json check receives the project path, spaces and all"
assert "$(is "$(wfpass "$WF" repo-var)" true)"    "\$repo is owner/name in lower case and \$name is the folder"
assert "$(is "$(wfpass "$WF" with)" true)"        "a second file is readable through 'with'"
assert "$(is "$(wfpass "$WF" gone)" null)"        "a check whose system is absent reports pass:null, not a failure"
assert "$(is "$(wfpass "$WF" escape)" false)"     "a path containing .. is refused"
assert "$(is "$(wfpass "$WF" abs)" false)"        "an absolute path in a project check is refused"
case "$(wfdetail "$WF" escape)" in "refused path"*) ok "a refused path says so in detail" ;; *) bad "a refused path says so in detail" ;; esac
assert "$(is "$(printf '%s' "$WF" | jq -c '[.missingRequired, .missingOptional, .unavailable]')" '[2,1,1]')" \
  "the summary counts required, optional and unavailable separately"
assert "$(is "$(printf '%s' "$WF" | jq -r '.checks[] | select(.id == "absent-file") | .fix')" 'add it')" \
  "the user's fix text is passed through"

# A git-only check does not apply to a folder that is not a repository.
WFP="$(PROJECT_OPTIMIZER_WORKFLOWS="$TMP/wf.json" bash "$SCAN" "$WFN" --no-github 2>/dev/null \
  | jq -c '.workflows')"
assert "$(is "$(printf '%s' "$WFP" | jq -c '.checks[] | select(.id == "files") | [.applies, .pass]')" '[false,null]')" \
  "a git-only check does not apply outside a repository"
assert "$(is "$(wfpass "$WFP" tracker)" false)" "an 'all' check still runs outside a repository"

# A broken checklist must never break the rest of the scan.
printf '{"checks": "nope"}' > "$TMP/bad1.json"
printf 'not json at all'    > "$TMP/bad2.json"
for b in bad1 bad2; do
  BADOUT="$(PROJECT_OPTIMIZER_WORKFLOWS="$TMP/$b.json" bash "$SCAN" "$WFR" --no-github 2>/dev/null)"
  assert "$(printf '%s' "$BADOUT" | jq -e '(.workflows.error | type) == "string" and .git.isRepo == true' >/dev/null 2>&1 && echo true || echo false)" \
    "an invalid checklist ($b) is reported as an error and the scan still completes"
done

# A folder name carrying shell and jq syntax must be handled as data.
EVIL="$TMP/we\"ird \$(touch $TMP/WF_PWNED) dir"
mkdir -p "$EVIL"
EVILOUT="$(PROJECT_OPTIMIZER_WORKFLOWS="$TMP/wf.json" bash "$SCAN" "$EVIL" --no-github 2>/dev/null)"
if [ -f "$TMP/WF_PWNED" ]; then bad "a hostile folder name cannot run code through a check"
else ok "a hostile folder name cannot run code through a check"; fi
assert "$(printf '%s' "$EVILOUT" | jq -e '.workflows.configured == true' >/dev/null 2>&1 && echo true || echo false)" \
  "a hostile folder name still yields valid output"

# The example that ships with the plugin must itself be a working checklist.
EX="$(PROJECT_OPTIMIZER_WORKFLOWS="$ROOT/references/workflows.example.json" bash "$SCAN" "$WFR" --no-github 2>/dev/null \
  | jq -c '.workflows')"
assert "$(printf '%s' "$EX" | jq -e '.configured == true and (has("error") | not) and (.checks | length) >= 3' >/dev/null 2>&1 && echo true || echo false)" \
  "the shipped example checklist evaluates without error"
assert "$(is "$(wfpass "$EX" instruction-files)" true)" "the shipped example's instruction-files check works"

# An optional check the user declined for one project must stop being reported
# for it. The first real onboarding run recorded the decision and the scan
# ignored it, so the check would have come back on every audit.
WVP="$TMP/waive-proj"; mkdir -p "$WVP"
( cd "$WVP" && git init -q . )
printf '{"version":1,"checks":[{"id":"opt","level":"optional","check":{"files":["nope"]}},{"id":"req","level":"required","check":{"files":["nope"]}}]}\n' > "$TMP/waive.json"
wscan() { PROJECT_OPTIMIZER_WORKFLOWS="$TMP/waive.json" bash "$ROOT/scripts/scan-project.sh" "$WVP" --no-github 2>/dev/null | jq -c '.workflows'; }
assert "$(printf '%s' "$(wscan)" | jq -e '.missingOptional == 1 and .waived == 0' >/dev/null 2>&1 && echo true || echo false)" \
  "an optional check counts as missing until it is declined"
bash "$ROOT/scripts/registry.sh" answers "$WVP" '{"waived":["opt","req"]}' >/dev/null
WS="$(wscan)"
assert "$(printf '%s' "$WS" | jq -e '.missingOptional == 0 and .waived == 1 and (.checks[] | select(.id == "opt") | .waived)' >/dev/null 2>&1 && echo true || echo false)" \
  "a declined optional check is marked waived and no longer counted"
assert "$(printf '%s' "$WS" | jq -e '.missingRequired == 1 and (.checks[] | select(.id == "req") | .waived | not)' >/dev/null 2>&1 && echo true || echo false)" \
  "a required check cannot be waived"
BEFORE="$(find "$PROJECT_OPTIMIZER_HOME" -type f | sort)"
bash "$ROOT/scripts/scan-project.sh" "$TMP/never-recorded-$$" --no-github >/dev/null 2>&1; wscan >/dev/null
assert "$([ "$BEFORE" = "$(find "$PROJECT_OPTIMIZER_HOME" -type f | sort)" ] && echo true || echo false)" \
  "the scan reads the record without creating any state"

# --------------------------------------------------------------------------
echo
echo "[instruction files]"
# CLAUDE.md is often a one-line import. Judged by its own size, a documented
# project read as empty (this repository's own CLAUDE.md is 11 bytes).
IF="$TMP/instr"
mkdir -p "$IF/.claude/rules" "$IF/.claude/skills/demo"
( cd "$IF" && git init -q . && git config user.email test@example.com && git config user.name test )
printf '@AGENTS.md\n' > "$IF/CLAUDE.md"
head -c 3000 /dev/zero | tr '\0' 'x' > "$IF/AGENTS.md"
printf 'rule\n' > "$IF/.claude/rules/style.md"
printf 'skill\n' > "$IF/.claude/skills/demo/SKILL.md"
printf '{}\n' > "$IF/.claude/settings.local.json"
ISCAN="$(bash "$ROOT/scripts/scan-project.sh" "$IF" --no-github 2>/dev/null)"
jqt() { printf '%s' "$1" | jq -e "$2" >/dev/null 2>&1 && echo true || echo false; }
assert "$(jqt "$ISCAN" '.claude.claudeMdImports == ["AGENTS.md"]')" "an @import in CLAUDE.md is reported"
assert "$(jqt "$ISCAN" '.claude.instructionBytes > 3000 and .claude.claudeMdBytes < 20')" \
  "instructionBytes counts the imported file, not just CLAUDE.md"
assert "$(jqt "$ISCAN" '.claude.hasAgentsMd and .claude.rules == 1 and .claude.projectSkills == 1 and .claude.hasLocalSettings')" \
  "AGENTS.md, rules, project skills and local settings are reported"
# An import path is text from the repository. It must not be followed outside it.
printf 'secret-outside\n' > "$TMP/outside.md"
printf '@../outside.md\n@/etc/hosts\n@~/.ssh/config\n' > "$IF/CLAUDE.md"
ISCAN="$(bash "$ROOT/scripts/scan-project.sh" "$IF" --no-github 2>/dev/null)"
assert "$(jqt "$ISCAN" '.claude.claudeMdImports == []')" "an import that leaves the project is refused"
# AGENTS.md alone still documents the project.
rm -f "$IF/CLAUDE.md"
ISCAN="$(bash "$ROOT/scripts/scan-project.sh" "$IF" --no-github 2>/dev/null)"
assert "$(jqt "$ISCAN" '.claude.instructionBytes == 3000')" "a standalone AGENTS.md counts as instructions"

# --------------------------------------------------------------------------
echo
echo "[agents]"
# A project documented for another agent was reported as failing because it had
# no CLAUDE.md. The scan now reports the layout and a best-effort read of use.
# Empty stand-ins keep each agent's real history out of the results.
AGH="$TMP/agent-homes"; mkdir -p "$AGH/claude" "$AGH/codex/sessions/2026" "$AGH/gemini"
ascan() { PROJECT_OPTIMIZER_CLAUDE_DIR="$AGH/claude" PROJECT_OPTIMIZER_CODEX_DIR="$AGH/codex" \
  PROJECT_OPTIMIZER_GEMINI_DIR="$AGH/gemini" bash "$ROOT/scripts/scan-project.sh" "$1" --no-github 2>/dev/null | jq -c '.agents'; }
AGP="$TMP/agent-proj"; mkdir -p "$AGP"
( cd "$AGP" && git init -q . && git config user.email t@example.com && git config user.name t )
assert "$(jqt "$(ascan "$AGP")" '.layout == "none" and .likelyUsed == {claude:false,codex:false,antigravity:false}')" \
  "a project with no instruction file reports layout none and no use"
printf '# proj\n\nBuild with make.\n' > "$AGP/AGENTS.md"
AGP_REAL="$(cd "$AGP" && pwd)"
printf '{"type":"session_meta","payload":{"cwd":"%s"}}\n' "$AGP_REAL" > "$AGH/codex/sessions/2026/a.jsonl"
printf '{"type":"session_meta","payload":{"cwd":"%s-other"}}\n' "$AGP_REAL" > "$AGH/codex/sessions/2026/b.jsonl"
printf 'not json\n' > "$AGH/codex/sessions/2026/c.jsonl"
A="$(ascan "$AGP")"
assert "$(jqt "$A" '.layout == "agents-only" and .likelyUsed.codex and (.likelyUsed.claude | not)')" \
  "AGENTS.md alone is agents-only, and a Codex session in the folder counts as use"
assert "$(jqt "$A" '.signs.codex == ["session history"]')" "a session in a similarly named folder is not counted"
printf '@AGENTS.md\n' > "$AGP/CLAUDE.md"
assert "$(jqt "$(ascan "$AGP")" '.layout == "shared" and .files.claudeOwnBytes == 0')" \
  "a CLAUDE.md that only imports AGENTS.md is the shared layout with no text of its own"
printf '@AGENTS.md\n\n## Claude only\n\nUse the deploy skill.\n' > "$AGP/CLAUDE.md"
A="$(ascan "$AGP")"
assert "$(jqt "$A" '.layout == "shared" and .files.claudeOwnBytes > 20 and (.signs.claude | index("CLAUDE.md") != null)')" \
  "Claude-only text below the import is measured separately"
assert "$(jqt "$A" '.likelyUsed.claude | not')" "files alone show setup, not use"
printf '# proj\n\nOwn text.\n' > "$AGP/CLAUDE.md"
assert "$(jqt "$(ascan "$AGP")" '.layout == "split"')" "two files with their own text are reported as split"
rm -f "$AGP/AGENTS.md"
assert "$(jqt "$(ascan "$AGP")" '.layout == "claude-only"')" "CLAUDE.md alone is claude-only"
# History and commit trailers.
ENCP="$(printf '%s' "$AGP_REAL" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$AGH/claude/projects/$ENCP"; printf '{}\n' > "$AGH/claude/projects/$ENCP/s.jsonl"
printf '{"projects":{"%s":"p"}}\n' "$AGP_REAL" > "$AGH/gemini/projects.json"
( cd "$AGP" && git add -A && git commit -qm "work

Co-authored-by: Codex <codex@example.com>" )
A="$(ascan "$AGP")"
assert "$(jqt "$A" '.likelyUsed == {claude:true,codex:true,antigravity:true} and (.signs.codex | index("commit co-author") != null)')" \
  "session history and commit co-author lines are read for each agent"
# Limits that silently cut instructions short.
head -c 40000 /dev/zero | tr '\0' 'x' > "$AGP/AGENTS.md"; printf 'x\n' > "$AGP/GEMINI.md"
A="$(ascan "$AGP")"
assert "$(jqt "$A" '(.warnings | length) == 2 and (.warnings[0] | test("32 KiB"))')" \
  "an oversized AGENTS.md and a GEMINI.md beside it are both warned about"
# A long history hid its co-author lines: under pipefail, grep -q quit before
# printf finished, the pipe failed, and a match read as no match. About 110 KB
# of trailers is past any pipe buffer.
BIGP="$TMP/big-history"; mkdir -p "$BIGP"; git -C "$BIGP" init -q
BODY="$(for j in $(seq 1 15); do echo "Co-authored-by: Claude Helper Number $j <noreply@example.com>"; done)"
for i in $(seq 1 120); do
  git -C "$BIGP" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m "c$i" -m "$BODY"
done
assert "$(jqt "$(ascan "$BIGP")" '.likelyUsed.claude and (.signs.claude | index("commit co-author") != null)')" \
  "a co-author line is found in a history too long for one pipe buffer"

# --------------------------------------------------------------------------
echo
echo "[surfaces]"
# A cloud session gets a fresh clone and nothing from the home directory. The
# scan says what such a session would be missing.
SF="$TMP/surf"
mkdir -p "$SF/.claude"
( cd "$SF" && git init -q . && git config user.email test@example.com && git config user.name test \
  && printf 'x\n' > CLAUDE.md && git add CLAUDE.md && git commit -qm one )
printf '{"mcpServers":{"shared":{"command":"x"}}}\n' > "$SF/.mcp.json"
printf '{"enabledPlugins":{"kept@m":true}}\n' > "$SF/.claude/settings.json"
printf '{"mcpServers":{"mine":{"command":"x","env":{"TOKEN":"sk-do-not-leak"}},"shared":{"command":"x"}},"projects":{"%s":{"mcpServers":{"local-one":{"command":"y"}}}}}\n' \
  "$(cd "$SF" && pwd)" > "$TMP/claude.json"
printf '{"enabledPlugins":{"kept@m":true,"only-mine@m":true,"off@m":false}}\n' > "$TMP/user-settings.json"
SSCAN="$(PROJECT_OPTIMIZER_CLAUDE_JSON="$TMP/claude.json" PROJECT_OPTIMIZER_USER_SETTINGS="$TMP/user-settings.json" \
  bash "$ROOT/scripts/scan-project.sh" "$SF" --no-github 2>/dev/null)"
assert "$(jqt "$SSCAN" '.surfaces.cloud.hasRemote == false and .surfaces.cloud.unpushedCommits == 1')" \
  "no remote and unpushed commits are reported"
assert "$(jqt "$SSCAN" '.surfaces.cloud.notCommitted == [".mcp.json", ".claude/settings.json"]')" \
  "Claude config that is not in git is listed, committed config is not"
assert "$(jqt "$SSCAN" '.surfaces.cloud.userOnlyMcpServers == ["local-one", "mine"]')" \
  "user and folder-scoped MCP servers are listed, minus those the project declares"
assert "$(jqt "$SSCAN" '.surfaces.cloud.userOnlyPlugins == ["only-mine@m"]')" \
  "plugins on for the user and not enabled by the project are listed"
assert "$(grep -q 'sk-do-not-leak' <<<"$SSCAN" && echo false || echo true)" \
  "no value from the user's config reaches the scan output, only names"
assert "$(jqt "$SSCAN" '.surfaces.current.cloud == false')" "an ordinary run is not reported as cloud"
SSCAN="$(CLAUDE_CODE_REMOTE=true bash "$ROOT/scripts/scan-project.sh" "$SF" --no-github 2>/dev/null)"
assert "$(jqt "$SSCAN" '.surfaces.current.cloud == true and .surfaces.cloud.userOnlyMcpServers == []')" \
  "a cloud run is reported, and absent user config yields empty lists"
# A broken user config must not break the scan.
printf 'not json' > "$TMP/broken.json"
SSCAN="$(PROJECT_OPTIMIZER_CLAUDE_JSON="$TMP/broken.json" PROJECT_OPTIMIZER_USER_SETTINGS="$TMP/broken.json" \
  bash "$ROOT/scripts/scan-project.sh" "$SF" --no-github 2>/dev/null)"
assert "$(jqt "$SSCAN" '.surfaces.cloud.userOnlyMcpServers == [] and .surfaces.cloud.userOnlyPlugins == [] and (.project.path | length) > 0')" \
  "an unreadable user config yields empty lists and the scan completes"

# Interview answers are kept with the project's record.
AP="$TMP/answers-proj"; mkdir -p "$AP"
bash "$ROOT/scripts/registry.sh" answers "$AP" '{"primaryLocation":"this-machine","surfaces":["cloud"]}' >/dev/null
bash "$ROOT/scripts/registry.sh" answers "$AP" '{"audience":"personal"}' >/dev/null
bash "$ROOT/scripts/registry.sh" set "$AP" optimized cli-tool >/dev/null
AG="$(bash "$ROOT/scripts/registry.sh" get "$AP")"
assert "$(jqt "$AG" '.answers.primaryLocation == "this-machine" and .answers.audience == "personal" and .status == "optimized"')" \
  "answers merge across calls and survive recording a status"
bash "$ROOT/scripts/registry.sh" answers "$AP" 'not-json' >/dev/null 2>&1
assert "$([ $? -ne 0 ] && echo true || echo false)" "answers that are not a JSON object are refused"
mkdir -p "$HOOK_TMP/answers-only"
bash "$ROOT/scripts/registry.sh" answers "$HOOK_TMP/answers-only" '{"audience":"personal"}' >/dev/null
OUT="$(echo "{\"cwd\":\"$HOOK_TMP/answers-only\",\"source\":\"startup\"}" | bash "$ROOT/scripts/session-start.sh")"
assert "$([ -n "$OUT" ] && echo true || echo false)" "answers alone do not silence the offer"

# --------------------------------------------------------------------------
echo
echo "[records across machines]"
# One record per project, named after the folder, so two machines that sync the
# state directory share it. Each test machine is a PROJECT_OPTIMIZER_HOST value
# and its own copy of the folder, at a different path.
reg()  { bash "$ROOT/scripts/registry.sh" "$@"; }
hook() { jq -n --arg c "$1" '{cwd: $c, source: "startup"}' | bash "$ROOT/scripts/session-start.sh"; }
MA="$HOOK_TMP/machine-a/shared-proj"; MB="$HOOK_TMP/machine-b/shared-proj"
mkdir -p "$MA" "$MB"
OUT="$(PROJECT_OPTIMIZER_HOST=mac-a hook "$MA")"
assert "$(grep -q 'onboarding has not been run' <<<"$OUT" && echo true || echo false)" \
  "a folder never onboarded is offered, and the offer says so"
assert "$(grep -q 'first Claude Code session' <<<"$OUT" && echo false || echo true)" \
  "the offer no longer claims this is the first session"
PROJECT_OPTIMIZER_HOST=mac-a reg answers "$MA" '{"audience":"personal"}' >/dev/null
PROJECT_OPTIMIZER_HOST=mac-a reg set "$MA" optimized cli-tool >/dev/null
assert "$([ -f "$PROJECT_OPTIMIZER_HOME/records/shared-proj.json" ] && echo true || echo false)" \
  "the record file is named after the project folder"
assert "$([ -z "$(PROJECT_OPTIMIZER_HOST=mac-a hook "$MA")" ] && echo true || echo false)" \
  "the machine that onboarded is silent"
OUT="$(PROJECT_OPTIMIZER_HOST=mac-b hook "$MB")"
assert "$(grep -q 'onboarded on another machine (mac-a)' <<<"$OUT" && echo true || echo false)" \
  "the other machine gets one offer naming where it was onboarded"
GB="$(PROJECT_OPTIMIZER_HOST=mac-b reg get "$MB")"
assert "$(jqt "$GB" '.appliedHere == false and .appliedElsewhere == ["mac-a"] and .answers.audience == "personal" and .archetype == "cli-tool"')" \
  "the other machine reads the first machine's choices"
PROJECT_OPTIMIZER_HOST=mac-b reg set "$MB" optimized cli-tool >/dev/null
assert "$([ -z "$(PROJECT_OPTIMIZER_HOST=mac-b hook "$MB")$(PROJECT_OPTIMIZER_HOST=mac-a hook "$MA")" ] && echo true || echo false)" \
  "after that, neither machine offers again"
assert "$(jqt "$(cat "$PROJECT_OPTIMIZER_HOME/records/shared-proj.json")" '(.machines | keys) == ["mac-a","mac-b"] and .machines["mac-a"].path != .machines["mac-b"].path')" \
  "the record keeps each machine's own path"

# "Not on this machine" must not change the project for the machine that did
# the work: a decline or snooze written there would re-arm or cancel it.
MC="$HOOK_TMP/machine-c/shared-proj"; mkdir -p "$MC"
assert "$([ -n "$(PROJECT_OPTIMIZER_HOST=mac-c hook "$MC")" ] && echo true || echo false)" "a third machine is offered"
PROJECT_OPTIMIZER_HOST=mac-c reg dismiss "$MC" >/dev/null
assert "$([ -z "$(PROJECT_OPTIMIZER_HOST=mac-c hook "$MC")" ] && echo true || echo false)" "dismissing silences that machine"
assert "$(jqt "$(PROJECT_OPTIMIZER_HOST=mac-a reg get "$MA")" '.status == "optimized" and .appliedHere == true')" \
  "and leaves the project's status alone for the others"

# A machine's name must not change with its network. On macOS the host name
# comes from DHCP: a hotspot renamed one machine mid-session, and its own
# records stopped recognising it as the machine that onboarded them.
STUB="$TMP/stub-bin"; mkdir -p "$STUB"
printf '#!/bin/sh\necho Stable-Name\n' > "$STUB/scutil"
printf '#!/bin/sh\necho network-name\n' > "$STUB/hostname"
chmod +x "$STUB/scutil" "$STUB/hostname"
ph() { env -u PROJECT_OPTIMIZER_HOST PATH="$STUB:$PATH" bash -c '. "$1"; po_host' _ "$ROOT/scripts/lib-record.sh"; }
assert "$([ "$(ph)" = "Stable-Name" ] && echo true || echo false)" \
  "the machine name is the stable local host name, not the network one"
printf '#!/bin/sh\nexit 1\n' > "$STUB/scutil"
assert "$([ "$(ph)" = "network-name" ] && echo true || echo false)" \
  "without a local host name, the host name is used"
assert "$([ "$(PROJECT_OPTIMIZER_HOST=forced PATH="$STUB:$PATH" bash -c '. "$1"; po_host' _ "$ROOT/scripts/lib-record.sh")" = forced ] && echo true || echo false)" \
  "PROJECT_OPTIMIZER_HOST overrides both"
# A hook can run with a PATH that leaves out /usr/sbin. On macOS the stable name
# must still be found there; elsewhere the host name stands in.
ONLY="$TMP/only-hostname"; mkdir -p "$ONLY"
printf '#!/bin/sh\necho network-name\n' > "$ONLY/hostname"; chmod +x "$ONLY/hostname"
WANT=""; [ -x /usr/sbin/scutil ] && WANT="$(/usr/sbin/scutil --get LocalHostName 2>/dev/null || true)"
[ -n "$WANT" ] || WANT="network-name"
GOT="$(env -u PROJECT_OPTIMIZER_HOST PATH="$ONLY" "$BASH" -c '. "$1"; po_host' _ "$ROOT/scripts/lib-record.sh")"
assert "$([ "$GOT" = "$WANT" ] && echo true || echo false)" \
  "the stable name is found even when /usr/sbin is not on PATH (got: $GOT)"

# A decline or a snooze is about the project, so it holds on every machine.
DA="$HOOK_TMP/machine-a/not-a-project"; DB="$HOOK_TMP/machine-b/not-a-project"
mkdir -p "$DA" "$DB"
PROJECT_OPTIMIZER_HOST=mac-a reg set "$DA" declined >/dev/null
assert "$([ -z "$(PROJECT_OPTIMIZER_HOST=mac-b hook "$DB")" ] && echo true || echo false)" \
  "a decline on one machine silences the other"

# Two different projects can share a folder name. The remote tells them apart.
RA="$HOOK_TMP/machine-a/twin"; RB="$HOOK_TMP/machine-b/twin"
mkdir -p "$RA" "$RB"
( cd "$RA" && git init -q . && git remote add origin git@github.com:Someone/Twin.git )
( cd "$RB" && git init -q . && git remote add origin https://github.com/other/twin )
PROJECT_OPTIMIZER_HOST=mac-a reg set "$RA" optimized >/dev/null
OUT="$(PROJECT_OPTIMIZER_HOST=mac-b hook "$RB")"
assert "$(grep -q 'onboarding has not been run' <<<"$OUT" && echo true || echo false)" \
  "same folder name with a different remote is a different project"
PROJECT_OPTIMIZER_HOST=mac-b reg set "$RB" declined >/dev/null
assert "$(jqt "$(PROJECT_OPTIMIZER_HOST=mac-a reg get "$RA")" '.status == "optimized"')" \
  "recording the second project leaves the first one's record alone"
# The ssh and https spellings of one repo are the same project.
RC="$HOOK_TMP/machine-c/twin"; mkdir -p "$RC"
( cd "$RC" && git init -q . && git remote add origin https://github.com/someone/twin.git )
OUT="$(PROJECT_OPTIMIZER_HOST=mac-c hook "$RC")"
assert "$(grep -q 'another machine (mac-a)' <<<"$OUT" && echo true || echo false)" \
  "ssh and https forms of one remote match"

# A folder name is untrusted text and becomes part of a file name.
ODD="$HOOK_TMP/odd/we\"ird \$(touch PWNED2) name"
mkdir -p "$ODD"
reg set "$ODD" declined >/dev/null 2>&1
assert "$([ -z "$(hook "$ODD")" ] && echo true || echo false)" "an oddly named folder is recorded and silenced"
assert "$([ ! -e "$ROOT/PWNED2" ] && [ ! -e PWNED2 ] && [ -z "$(find "$PROJECT_OPTIMIZER_HOME" "$HOOK_TMP" -name PWNED2 2>/dev/null)" ] && echo true || echo false)" \
  "a hostile folder name runs nothing"
assert "$(grep -q '[^A-Za-z0-9._/-]' < <(find "$PROJECT_OPTIMIZER_HOME/records" -type f) && echo false || echo true)" \
  "record file names use a safe character set"

# The hook's contract is that it never writes.
BEFORE="$(find "$PROJECT_OPTIMIZER_HOME" -type f -exec cksum {} + | sort)"
hook "$HOOK_TMP/machine-a/never-seen-$$" >/dev/null 2>&1; mkdir -p "$HOOK_TMP/fresh"; hook "$HOOK_TMP/fresh" >/dev/null
PROJECT_OPTIMIZER_HOST=mac-z hook "$MA" >/dev/null
AFTER="$(find "$PROJECT_OPTIMIZER_HOME" -type f -exec cksum {} + | sort)"
assert "$([ "$BEFORE" = "$AFTER" ] && echo true || echo false)" "the hook leaves the state directory untouched"

# Records from before 0.6.0 lived in one registry.json keyed by path.
OLD_HOME="$TMP/old-state"; mkdir -p "$OLD_HOME" "$HOOK_TMP/legacy-a" "$HOOK_TMP/legacy-b"
printf '{"version":1,"projects":{"%s":{"status":"optimized","archetype":"library","updated":"2026-01-01T00:00:00Z","snoozeUntil":0},"%s":{"status":"declined","updated":"2026-01-01T00:00:00Z","snoozeUntil":0}}}\n' \
  "$HOOK_TMP/legacy-a" "$HOOK_TMP/legacy-b" > "$OLD_HOME/registry.json"
assert "$([ -z "$(PROJECT_OPTIMIZER_HOME="$OLD_HOME" hook "$HOOK_TMP/legacy-a")" ] && echo true || echo false)" \
  "the hook honours an old registry.json before anything has migrated it"
assert "$([ ! -d "$OLD_HOME/records" ] && echo true || echo false)" "and does so without migrating it itself"
LG="$(PROJECT_OPTIMIZER_HOME="$OLD_HOME" PROJECT_OPTIMIZER_HOST=mac-a reg get "$HOOK_TMP/legacy-a")"
assert "$(jqt "$LG" '.status == "optimized" and .archetype == "library" and .appliedHere == true')" \
  "the first registry command migrates old entries into records"
assert "$([ ! -f "$OLD_HOME/registry.json" ] && [ -f "$OLD_HOME/registry.json.migrated" ] && echo true || echo false)" \
  "the old file is kept under a new name, not deleted"
assert "$([ -z "$(PROJECT_OPTIMIZER_HOME="$OLD_HOME" PROJECT_OPTIMIZER_HOST=mac-a hook "$HOOK_TMP/legacy-a")$(PROJECT_OPTIMIZER_HOME="$OLD_HOME" hook "$HOOK_TMP/legacy-b")" ] && echo true || echo false)" \
  "migrated projects stay silent"

# A record damaged by a sync conflict must not block the project forever.
printf 'not json' > "$PROJECT_OPTIMIZER_HOME/records/broken-proj.json"; mkdir -p "$HOOK_TMP/broken-proj"
reg set "$HOOK_TMP/broken-proj" declined >/dev/null 2>&1
assert "$(jqt "$(reg get "$HOOK_TMP/broken-proj")" '.status == "declined"')" "an unreadable record is replaced on the next write"

# --------------------------------------------------------------------------
echo
echo "[migration merges with records from another machine]"
# A machine's old registry.json can meet records synced from another machine.
# Keeping whichever arrived first lost the fact that this machine had onboarded
# a project, so it was offered again there. mac-a wrote the records; mac-b
# migrates its old file into them.
MH="$TMP/merge-state"; MP="$HOOK_TMP/merge"; mkdir -p "$MH/records" "$MP"
MPR="$(cd "$MP" && pwd)"
mrec() { mkdir -p "$MP/$1"; printf '%s\n' "$2" > "$MH/records/$1.json"; }
mrec newer-opt  '{"version":2,"name":"newer-opt","status":"optimized","updated":"2026-12-13T00:00:00Z","machines":{"mac-a":{"applied":true}}}'
mrec snooze-opt '{"version":2,"name":"snooze-opt","status":"snoozed","snoozeUntil":4102444800,"updated":"2026-12-09T00:00:00Z","machines":{"mac-a":{"applied":false}}}'
mrec both-opt   '{"version":2,"name":"both-opt","status":"optimized","updated":"2026-12-13T00:00:00Z","machines":{"mac-a":{"applied":true}}}'
mrec newer-dec  '{"version":2,"name":"newer-dec","status":"declined","updated":"2026-12-13T00:00:00Z"}'
mrec older-dec  '{"version":2,"name":"older-dec","status":"declined","updated":"2026-11-01T00:00:00Z"}'
mrec opt-snooze '{"version":2,"name":"opt-snooze","status":"optimized","updated":"2026-12-13T00:00:00Z","machines":{"mac-a":{"applied":true}}}'
mrec answers    '{"version":2,"name":"answers","status":"optimized","updated":"2026-12-13T00:00:00Z","answers":{"audience":"personal","primaryLocation":"this-machine"},"machines":{"mac-a":{"applied":true}}}'
# Its own repository with no remote: inside this repo, git would report this
# repo's remote and the merge would rightly add it.
mkdir -p "$MP/same" && git -C "$MP/same" init -q
mrec same "{\"version\":2,\"name\":\"same\",\"status\":\"declined\",\"updated\":\"2026-11-01T00:00:00Z\",\"machines\":{\"mac-b\":{\"applied\":false,\"path\":\"$MPR/same\"}}}"
mkdir -p "$MP/new-here"
leg() { printf '"%s/%s":{"status":"%s","updated":"%s","snoozeUntil":0%s}' "$MPR" "$1" "$2" "$3" "${4:-}"; }
printf '{"version":1,"projects":{%s,%s,%s,%s,%s,%s,%s,%s,%s}}\n' \
  "$(leg newer-opt declined 2026-11-01T00:00:00Z)" \
  "$(leg snooze-opt optimized 2026-11-28T00:00:00Z)" \
  "$(leg both-opt optimized 2026-11-28T00:00:00Z)" \
  "$(leg newer-dec optimized 2026-11-01T00:00:00Z)" \
  "$(leg older-dec optimized 2026-12-01T00:00:00Z)" \
  "$(leg opt-snooze snoozed 2026-12-01T00:00:00Z)" \
  "$(leg answers optimized 2026-11-28T00:00:00Z ',"answers":{"audience":"public","visibility":"private"}')" \
  "$(leg same declined 2026-11-01T00:00:00Z)" \
  "$(leg new-here optimized 2026-11-28T00:00:00Z ',"archetype":"library"')" > "$MH/registry.json"
SAME_BEFORE="$(cksum < "$MH/records/same.json")"
mreg()  { PROJECT_OPTIMIZER_HOME="$MH" PROJECT_OPTIMIZER_HOST=mac-b bash "$ROOT/scripts/registry.sh" "$@"; }
mget()  { mreg get "$MP/$1"; }
mhook() { jq -n --arg c "$MP/$1" '{cwd: $c, source: "startup"}' \
  | PROJECT_OPTIMIZER_HOME="$MH" PROJECT_OPTIMIZER_HOST=mac-b bash "$ROOT/scripts/session-start.sh"; }
mreg list >/dev/null 2>&1
assert "$([ -f "$MH/registry.json.migrated" ] && [ ! -f "$MH/registry.json" ] && echo true || echo false)" \
  "the old file is migrated once and kept under a new name"
assert "$(jqt "$(mget newer-opt)" '.status == "optimized" and .appliedHere == false and .appliedElsewhere == ["mac-a"]')" \
  "a newer onboarding elsewhere beats an older decline here"
assert "$(jqt "$(mget snooze-opt)" '.status == "optimized" and .appliedHere == true and .snoozeUntil == 0')" \
  "an onboarding here beats a snooze from the other machine"
assert "$(jqt "$(mget both-opt)" '.appliedHere == true and .appliedElsewhere == ["mac-a"]')" \
  "a project onboarded on both machines is marked applied on both"
assert "$(jqt "$(mget newer-dec)" '.status == "declined" and .appliedHere == true')" \
  "a newer decline is kept over an older onboarding, which is still recorded"
assert "$(jqt "$(mget older-dec)" '.status == "optimized"')" "a newer onboarding replaces an older decline"
assert "$(jqt "$(mget opt-snooze)" '.status == "optimized" and .appliedHere == false')" \
  "a snooze never replaces an onboarding"
assert "$(jqt "$(mget answers)" '.answers == {"audience":"personal","primaryLocation":"this-machine","visibility":"private"}')" \
  "answers merge, and the record's own answers win"
assert "$(jqt "$(mget new-here)" '.status == "optimized" and .archetype == "library" and .appliedHere == true')" \
  "an entry with no record yet becomes a record"
assert "$([ "$SAME_BEFORE" = "$(cksum < "$MH/records/same.json")" ] && echo true || echo false)" \
  "a record the merge would not change is not rewritten"
assert "$([ -z "$(mhook snooze-opt)$(mhook newer-dec)$(mhook both-opt)" ] && echo true || echo false)" \
  "after the merge, a project this machine onboarded or declined stays silent"
assert "$(grep -q 'another machine (mac-a)' < <(mhook opt-snooze) && echo true || echo false)" \
  "a project onboarded only on the other machine gets its one offer"
# A file-sync conflict copy is never read as a record, and is not listed as one.
cp "$MH/records/both-opt.json" "$MH/records/both-opt.sync-conflict-20261213-120000-ABCDEFG.json"
assert "$([ "$(mreg list | grep -c '/both-opt$')" -eq 1 ] && echo true || echo false)" \
  "a sync conflict copy is not listed as a second record"

# --------------------------------------------------------------------------
echo
echo "[public repo hygiene]"
# This repository is public and has to work for anyone who installs it. These
# catch the obvious ways one person's details get back in.
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  LEAKS="$(git -C "$ROOT" grep -n -I -E '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.(com|net|org|io|me|dev)' -- . ':!LICENSE' ':!tests/run.sh' 2>/dev/null \
    | grep -v -E 'git@github\.com|@example\.|noreply' || true)"
  assert "$([ -z "$LEAKS" ] && echo true || echo false)" "no email address in tracked files"
fi
for m in plugin.json marketplace.json; do
  assert "$(jq -e '[.. | objects | has("email")] | any | not' "$ROOT/.claude-plugin/$m" >/dev/null 2>&1 && echo true || echo false)" \
    "$m carries no email field"
done
HOMEPATHS="$(grep -rn -E '/(Users|home)/[A-Za-z0-9_-]+/' "$ROOT/skills" "$ROOT/references" "$ROOT/scripts" "$ROOT/hooks" 2>/dev/null \
  | grep -v -E '/(Users|home)/you/' || true)"
assert "$([ -z "$HOMEPATHS" ] && echo true || echo false)" "no private home path in skills, references, scripts or hooks"
# One person's tooling must not come back: no tracker is named in a script, and
# no reference file lists plugins to switch on or off.
assert "$(grep -rqi 'linear' "$ROOT/scripts" "$ROOT/hooks" && echo false || echo true)" \
  "no script names a specific issue tracker"
assert "$([ ! -e "$ROOT/references/plugin-matrix.md" ] && echo true || echo false)" \
  "the list of named plugins is gone"
DEAD="$(grep -rn 'plugin-matrix' "$ROOT/skills" "$ROOT/references" "$ROOT/README.md" 2>/dev/null || true)"
assert "$([ -z "$DEAD" ] && echo true || echo false)" "nothing still points at plugin-matrix.md"
VERS="$(jq -r '.version' "$ROOT/.claude-plugin/plugin.json") $(jq -r '.metadata.version' "$ROOT/.claude-plugin/marketplace.json") $(jq -r '.plugins[0].version' "$ROOT/.claude-plugin/marketplace.json")"
assert "$(printf '%s' "$VERS" | awk '{print ($1 == $2 && $2 == $3) ? "true" : "false"}')" \
  "the version is the same in plugin.json and both places in marketplace.json ($VERS)"

# --------------------------------------------------------------------------
echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
