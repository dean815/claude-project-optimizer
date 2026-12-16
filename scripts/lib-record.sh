#!/bin/bash
# project-optimizer — where a project's record lives. Sourced, never run.
#
# session-start.sh (read-only) and registry.sh (the only writer) must agree on
# which file holds a project's record, or a project recorded by one is never
# found by the other and the offer returns forever. Both source this file so the
# rule exists once.
#
# One file per project, named after the project FOLDER:
#
#   <state>/records/<folder-name>.json
#
# The folder name is the identity, so the same project on two machines shares a
# record whenever the state directory is synced between them, wherever the
# folder sits on each. One file per project means two machines writing at once
# can only collide on the same project.
#
# This file only defines functions and reads. It writes nothing.

PO_HOME="${PROJECT_OPTIMIZER_HOME:-${HOME}/.claude/project-optimizer}"
PO_RECORDS="${PO_HOME}/records"
# shellcheck disable=SC2034  # read by the scripts that source this file
PO_LEGACY="${PO_HOME}/registry.json"

# This machine's name, as recorded against "onboarding was applied here". It
# must stay the same for as long as the machine does. On macOS the host name
# comes from the network and changes with it: a DHCP server or a hotspot can
# rename the machine mid-session, and its own records then stop matching it.
# So macOS uses the local host name set in System Settings, which does not
# change on its own. Elsewhere the host name is stable.
po_host() {
  local h="" sc=""
  if [ -n "${PROJECT_OPTIMIZER_HOST:-}" ]; then
    printf '%s' "$PROJECT_OPTIMIZER_HOST"; return
  fi
  # A hook can run with a short PATH that leaves out /usr/sbin, where macOS
  # keeps scutil. Missing it would bring the network's name back, silently.
  if command -v scutil >/dev/null 2>&1; then
    sc="scutil"
  elif [ -x /usr/sbin/scutil ]; then
    sc="/usr/sbin/scutil"
  fi
  if [ -n "$sc" ]; then
    h="$("$sc" --get LocalHostName 2>/dev/null || true)"
  fi
  [ -n "$h" ] || h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
  printf '%s' "${h:-unknown}"
}

# One spelling for a remote, so the ssh and https forms of a repo compare equal.
po_norm_remote() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
    | sed -E 's#^[a-z+]+://##; s#^[^@/]+@##; s#:#/#; s#\.git$##; s#/+$##'
}

po_remote_of() {
  local r
  r="$(git -C "$1" remote get-url origin 2>/dev/null || true)"
  [ -n "$r" ] && po_norm_remote "$r"
}

# A folder name as a file name. Anything outside a safe set becomes "_"; when
# that changed the name, a checksum of the real one keeps two odd names apart.
po_safe_name() {
  local name safe
  name="$(basename "$1")"
  safe="$(printf '%s' "$name" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
  case "$safe" in ""|.|..) safe="_" ;; esac
  if [ "$safe" != "$name" ]; then
    safe="${safe}-$(printf '%s' "$name" | cksum | cut -d' ' -f1)"
  fi
  printf '%s' "$safe"
}

# The record file for a project directory (absolute, canonical path).
#
# Normally <name>.json. Two different projects can share a folder name; they are
# told apart by git remote. When the record under this name belongs to a
# different remote, this directory gets its own file, keyed by its path.
# Without jq the remote cannot be compared, and the name alone decides.
po_record_file() {
  local dir="$1" safe base alt mine theirs
  safe="$(po_safe_name "$dir")"
  base="${PO_RECORDS}/${safe}.json"
  alt="${PO_RECORDS}/${safe}--$(printf '%s' "$dir" | cksum | cut -d' ' -f1).json"
  if [ -f "$alt" ]; then printf '%s' "$alt"; return; fi
  if [ -f "$base" ] && command -v jq >/dev/null 2>&1; then
    theirs="$(jq -r '.remote // ""' "$base" 2>/dev/null || true)"
    mine="$(po_remote_of "$dir")"
    if [ -n "$theirs" ] && [ -n "$mine" ] && [ "$theirs" != "$mine" ]; then
      printf '%s' "$alt"; return
    fi
  fi
  printf '%s' "$base"
}
