#!/bin/bash
# project-optimizer — reads and writes each project's record.
#
# A record says whether a project has been onboarded, declined or snoozed, what
# the user told onboarding about it, and on which machines onboarding has been
# applied. The SessionStart hook reads records to know when to stay quiet.
#
# Usage:
#   registry.sh get <path>
#   registry.sh set <path> <optimized|declined|snoozed> [archetype] [snooze-days]
#   registry.sh answers <path> <json-object>
#   registry.sh dismiss <path>
#   registry.sh list
#   registry.sh remove <path>
#
# Records: ~/.claude/project-optimizer/records/<folder-name>.json
# See lib-record.sh for how a directory maps to a record file.

set -uo pipefail

# PROJECT_OPTIMIZER_HOME redirects all state. Tests set it to a temp directory —
# without it the suite writes fixture entries into the user's real records. It
# is also how a user points the state at a folder that syncs between machines.
# shellcheck source=scripts/lib-record.sh
. "$(dirname "$0")/lib-record.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || die "jq is required but not installed"

# Atomic write: build into a temp file beside the target, then move into place.
write_record() {
  local file="$1" content="$2" tmp
  tmp="$(mktemp "${file}.XXXXXX")" || die "cannot create temp file"
  printf '%s\n' "$content" > "$tmp" || die "cannot write temp file"
  jq -e 'type == "object"' "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; die "refusing to write invalid JSON"; }
  mv "$tmp" "$file" || die "cannot move temp file into place"
}

# Read a record, or an empty object when the file is missing or unreadable. An
# unreadable record is kept aside and replaced on the next write, so one bad
# file never blocks a project forever.
read_record() {
  local file="$1"
  if [ -f "$file" ] && jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
    cat "$file"
  else
    [ -f "$file" ] && cp "$file" "${file}.corrupt.$(date +%s)" 2>/dev/null
    printf '{}'
  fi
}

# Versions before 0.6.0 kept one registry.json per machine, keyed by absolute
# path. Move each entry into its project's record, once, and keep the old file
# under a new name.
#
# The record may already exist: written on this machine, or synced from another
# machine that shares the state folder. Merge instead of choosing one, so
# neither machine's history is lost:
#   - a machine whose old entry says it onboarded the project is marked as
#     applied there, whatever else is decided
#   - an onboarding or a decline beats a snooze, which only deferred an offer
#   - between an onboarding and a decline, the newer one wins
#   - answers merge, and the record's own answers win
# A record whose content would not change is left alone, so a synced state
# folder does not churn.
migrate_legacy() {
  [ -f "$PO_LEGACY" ] || return 0
  jq -e '(.projects | type) == "object"' "$PO_LEGACY" >/dev/null 2>&1 || {
    mv "$PO_LEGACY" "${PO_LEGACY}.corrupt.$(date +%s)" 2>/dev/null; return 0; }
  local host path entry file cur merged
  host="$(po_host)"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    entry="$(jq -c --arg p "$path" '.projects[$p]' "$PO_LEGACY" 2>/dev/null)" || continue
    file="$(po_record_file "$path")"
    cur="$(read_record "$file")"
    merged="$(jq -n --argjson cur "$cur" --argjson e "$entry" \
      --arg name "$(basename "$path")" --arg remote "$(po_remote_of "$path")" \
      --arg host "$host" --arg path "$path" '
      def weight($s): if $s == "optimized" or $s == "declined" then 2
                      elif $s == "snoozed" then 1 else 0 end;
      ($e | {status, updated, snoozeUntil, archetype, answers}
          | with_entries(select(.value != null))) as $old
      | ($cur.status // "") as $cs | ($old.status // "") as $os
      | (if weight($os) != weight($cs) then weight($os) > weight($cs)
         elif weight($os) == 2 and $os != $cs then ($old.updated // "") > ($cur.updated // "")
         else false end) as $takeOld
      | {version: 2, name: $name}
        + (if $remote == "" then {} else {remote: $remote} end)
        + $cur
        + (if $takeOld then ($old | {status, updated, snoozeUntil}
                                  | with_entries(select(.value != null))) else {} end)
        + (if $cur.archetype == null and $old.archetype != null
           then {archetype: $old.archetype} else {} end)
        + (if ($old.answers // {}) == {} then {}
           else {answers: (($old.answers // {}) + ($cur.answers // {}))} end)
      | .machines[$host] = ((.machines[$host] // {applied: false}) + {path: $path}
          + (if $os == "optimized" then {applied: true, at: ($old.updated // "")} else {} end))
      ' 2>/dev/null)" || continue
    [ -n "$merged" ] || continue
    if [ "$(printf '%s' "$merged" | jq -S -c . 2>/dev/null)" = "$(printf '%s' "$cur" | jq -S -c . 2>/dev/null)" ]; then
      continue
    fi
    write_record "$file" "$merged"
  done < <(jq -r '.projects | keys[]' "$PO_LEGACY" 2>/dev/null)
  mv "$PO_LEGACY" "${PO_LEGACY}.migrated" 2>/dev/null || true
}

ensure_state() {
  mkdir -p "$PO_RECORDS" || die "cannot create $PO_RECORDS"
  migrate_legacy
}

# Resolve to an absolute path. The SessionStart hook always looks up an absolute
# cwd, so a relative key would create an entry that silently never matches — the
# user says "never ask again here", gets a success message, and is asked again.
#
# This must only transform, never exit: it is called inside a command
# substitution, where `die` would kill the subshell and let the caller continue
# with an empty value.
normalize_path() {
  local p="${1%/}"
  [ -z "$p" ] && return 1
  if [ -d "$p" ]; then
    (cd "$p" 2>/dev/null && pwd)
  else
    # Directory may be gone (e.g. `remove` after deletion) — resolve textually.
    case "$p" in
      /*) printf '%s' "$p" ;;
      *)  printf '%s' "$(pwd)/${p#./}" ;;
    esac
  fi
}

# Callers validate with the two-step pattern below, in the parent shell:
#
#   [ -n "${2:-}" ] || die "path required"     # parent — exit actually works
#   P="$(normalize_path "$2")"
#   [ -n "$P" ] || die "could not resolve path: $2"
#
# Wrapping validation in a helper would reintroduce the bug, since the helper
# would itself run inside a command substitution.

CMD="${1:-}"
[ -z "$CMD" ] && die "usage: registry.sh get|set|answers|dismiss|list|remove [...]"

HOST="$(po_host)"
NOW_EPOCH="$(date +%s)"
NOW_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Every write carries the identity fields and this machine's path, so a record
# is complete whichever command created it.
base_fields() {  # base_fields <record-json> <path>
  printf '%s' "$1" | jq --arg name "$(basename "$2")" --arg remote "$(po_remote_of "$2")" \
    --arg host "$HOST" --arg path "$2" --arg iso "$NOW_ISO" \
    '. + {version: 2, name: $name, updated: $iso}
     + (if $remote == "" then {} else {remote: $remote} end)
     | .machines[$host] = ((.machines[$host] // {applied: false}) + {path: $path})'
}

case "$CMD" in
  get)
    ensure_state
    [ -n "${2:-}" ] || die "path required"
    P="$(normalize_path "$2")"
    [ -n "$P" ] || die "could not resolve path: $2"
    REC="$(read_record "$(po_record_file "$P")")"
    # An empty object means "never recorded". Otherwise add two derived fields:
    # whether onboarding was applied on THIS machine, and where else it was.
    printf '%s' "$REC" | jq --arg host "$HOST" \
      'if . == {} then . else . + {
         appliedHere: (.machines[$host].applied // false),
         dismissedHere: (.machines[$host].dismissed // false),
         appliedElsewhere: [(.machines // {}) | to_entries[]
                            | select(.key != $host and .value.applied == true) | .key]
       } end'
    ;;

  set)
    ensure_state
    [ -n "${2:-}" ] || die "path required"
    P="$(normalize_path "$2")"
    [ -n "$P" ] || die "could not resolve path: $2"
    [ -n "${3:-}" ] || die "status required"
    STATUS="$3"
    ARCHETYPE="${4:-}"
    SNOOZE_DAYS="${5:-7}"

    case "$STATUS" in
      optimized|declined|snoozed) ;;
      *) die "status must be one of: optimized, declined, snoozed" ;;
    esac
    case "$SNOOZE_DAYS" in ""|*[!0-9]*) die "snooze days must be a whole number" ;; esac

    SNOOZE_UNTIL=0
    if [ "$STATUS" = "snoozed" ]; then
      SNOOZE_UNTIL=$(( NOW_EPOCH + (SNOOZE_DAYS * 86400) ))
    fi

    FILE="$(po_record_file "$P")"
    UPDATED="$(base_fields "$(read_record "$FILE")" "$P" | jq \
      --arg s "$STATUS" --arg a "$ARCHETYPE" --arg host "$HOST" --arg iso "$NOW_ISO" \
      --argjson until "$SNOOZE_UNTIL" \
      '. + {status: $s, snoozeUntil: $until}
       + (if $a == "" then {} else {archetype: $a} end)
       | if $s == "optimized"
         then .machines[$host] += {applied: true, at: $iso}
         else . end')" || die "failed to update the record"
    [ -n "$UPDATED" ] || die "failed to update the record"

    write_record "$FILE" "$UPDATED"
    printf 'recorded: %s -> %s\n' "$P" "$STATUS"
    ;;

  answers)
    # What the user told onboarding about this project: where it mainly lives,
    # which other surfaces use it, who it is for. Kept with the record so a
    # later run, or another machine, starts from these and does not ask again.
    ensure_state
    [ -n "${2:-}" ] || die "path required"
    P="$(normalize_path "$2")"
    [ -n "$P" ] || die "could not resolve path: $2"
    [ -n "${3:-}" ] || die "a JSON object of answers is required"
    printf '%s' "$3" | jq -e 'type == "object"' >/dev/null 2>&1 \
      || die "answers must be a JSON object"
    FILE="$(po_record_file "$P")"
    UPDATED="$(base_fields "$(read_record "$FILE")" "$P" \
      | jq --argjson a "$3" '.answers = ((.answers // {}) + $a)')" \
      || die "failed to update the record"
    [ -n "$UPDATED" ] || die "failed to update the record"
    write_record "$FILE" "$UPDATED"
    printf 'recorded answers: %s\n' "$P"
    ;;

  dismiss)
    # "Not on this machine": the project was onboarded elsewhere and the user
    # does not want it applied here. Marks only this machine, so the project's
    # status, and every other machine, are left as they were.
    ensure_state
    [ -n "${2:-}" ] || die "path required"
    P="$(normalize_path "$2")"
    [ -n "$P" ] || die "could not resolve path: $2"
    FILE="$(po_record_file "$P")"
    UPDATED="$(base_fields "$(read_record "$FILE")" "$P" \
      | jq --arg host "$HOST" --arg iso "$NOW_ISO" '.machines[$host] += {dismissed: true, at: $iso}')" \
      || die "failed to update the record"
    [ -n "$UPDATED" ] || die "failed to update the record"
    write_record "$FILE" "$UPDATED"
    printf 'dismissed on %s: %s\n' "$HOST" "$P"
    ;;

  list)
    ensure_state
    # status, archetype, machines it was applied on, then this machine's path
    # (or the project name when it has never been seen here).
    # A file-sync tool keeps a conflict copy when two machines change one record
    # at once. It is never read as a record, so it is not listed as one.
    find "$PO_RECORDS" -maxdepth 1 -type f -name '*.json' ! -name '*.sync-conflict-*' 2>/dev/null | sort \
      | while IFS= read -r f; do
          jq -r --arg host "$HOST" \
            'select(type == "object")
             | "\(.status // "-")\t\(.archetype // "-")\t\([(.machines // {}) | to_entries[] | select(.value.applied == true) | .key] | join(",") | if . == "" then "-" else . end)\t\(.machines[$host].path // .name // "?")"' \
            "$f" 2>/dev/null
        done
    ;;

  remove)
    ensure_state
    [ -n "${2:-}" ] || die "path required"
    P="$(normalize_path "$2")"
    [ -n "$P" ] || die "could not resolve path: $2"
    FILE="$(po_record_file "$P")"
    rm -f "$FILE" || die "cannot remove $FILE"
    printf 'removed: %s\n' "$P"
    ;;

  *)
    die "unknown command: $CMD (expected get|set|answers|dismiss|list|remove)"
    ;;
esac
