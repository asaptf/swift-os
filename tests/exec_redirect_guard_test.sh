#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# exec_redirect_guard_test.sh — static guard: no script may silence its own
# stderr with a bare `exec`.
#
# A redirect on an `exec` without a command changes the calling shell for good.
# `exec 3>&- 2>/dev/null` therefore closes fd 3 and also discards every later
# "FAIL: ..." >&2 line. tests/lib/run_qemu_harness.sh then sees no verdict and
# retries, so a real failure can disappear. Closing an fd that is not open is not
# an error in bash, so plain `exec 3>&-` needs neither the redirect nor `|| true`.
#
# Rejected: a bare exec that sends stderr to /dev/null or closes it (2>, 2>>, &>,
# >&, 2>&-, or 2>&1 after stdout went to /dev/null), whatever else it redirects.
# Allowed: `exec cmd 2>/dev/null` (the shell is replaced), `(exec 3<>...) 2>/dev/null`
# and `{ exec 3>&-; } 2>/dev/null` (the redirect ends with the group), and a
# deliberate `exec 2>file` / `exec 2>&1` log redirect. Quoted code counts too,
# because trap bodies are quoted.
#
# Portable to macOS /bin/bash 3.2 and to BSD and GNU grep.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# One redirection: optional fd or {var}, operator, target.
R='([0-9]*|\{[A-Za-z_][A-Za-z_0-9]*\}|&)(<>|>>|>\||<&|>&|<|>)[[:space:]]*("[^"]*"|'"'[^']*'"'|[^[:space:];|&()<>"'"'"']+)'
# The ones that lose stderr.
NULL='[[:space:]]*["'"'"']?/dev/null["'"'"']?'
LOSE="(2(>>|>\\||>)${NULL}|&>>?${NULL}|>&${NULL}|2>&-|1?>>?${NULL}([[:space:]]+${R})*[[:space:]]+2>&1)"
# exec at the start of a command, followed by redirections only up to and
# including the one that loses stderr, and then no command word.
START='(^|[;&|({'"'"'"]|(^|[[:space:]])(then|do|else)[[:space:]])[[:space:]]*'
END='([[:space:]]*($|[;&|)}#])|['"'"'"])'
PATTERN="${START}exec([[:space:]]+${R})*[[:space:]]+${LOSE}([[:space:]]+${R})*${END}"

# Prints offending file:line:text. Comment lines do not count.
scan() {
  grep -nHE -- "$PATTERN" "$@" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true
}

# --- the pattern must catch the mistake and leave the safe forms alone --------
SAMPLES="$(mktemp -d "${TMPDIR:-/tmp}/exec-redirect-guard.XXXXXX")"
trap 'rm -rf "$SAMPLES"' EXIT

expect() {  # expect <hit|clean> <line>
  printf '%s\n' "$2" >"$SAMPLES/line"
  local got=clean
  [[ -n "$(scan "$SAMPLES/line")" ]] && got=hit
  if [[ "$got" != "$1" ]]; then
    echo "FAIL: exec redirect guard: expected '$1', got '$got' for: $2" >&2
    exit 1
  fi
}

# Spelled with $E so that this file does not match itself.
E="exec"
expect hit   "  $E 3>&- 2>/dev/null || true"
expect hit   "$E 3>&- 2>/dev/null"
expect hit   "QP=\"\"; $E 3>&- 2>/dev/null || true; }"
expect hit   "trap 'stop_qemu; $E 3>&- 2>/dev/null; rm -f \"\$LOG\"' EXIT"
expect hit   "if true; then $E 9<&- 2>/dev/null; fi"
expect hit   "$E 2>/dev/null 4>&-"
expect hit   "$E 3<>\"\$FIFO\" 2> /dev/null"
expect hit   "$E {fd}>&- 2>>/dev/null"
expect hit   "$E 3>&- &>/dev/null"
expect hit   "$E >/dev/null 2>&1"
expect hit   "$E >/dev/null 3>&- 2>&1"
expect hit   "$E 3>&- 2>\"/dev/null\""
expect hit   "$E 3>&- 2>'/dev/null'"
expect hit   "$E 3>&- 2>|/dev/null"
expect hit   "$E 3>&- 2>&-"
expect hit   "bash -c '$E 3>&- 2>/dev/null'"
expect clean "  $E 3>&-"
expect clean "$E 3>&- 3<&-; rm -f \"\$LOG\" 2>/dev/null"
expect clean "$E 3>&- || kill \"\$QP\" 2>/dev/null"
expect clean "if ($E 3<>\"/dev/tcp/127.0.0.1/\$PORT\") 2>/dev/null; then"
expect clean "{ $E 3>&-; } 2>/dev/null"
expect clean "$E \"\$QEMU\" -M virt 2>/dev/null"
expect clean "$E 2>/dev/null \"\$QEMU\" -M virt"
expect clean "$E >\"\$LOG\" 2>&1"
expect clean "# $E 3>&- 2>/dev/null loses stderr"

# --- scan every script we own -------------------------------------------------
FILES="$SAMPLES/files"
find . \( -name .git -o -name .claude -o -name build -o -name third_party -o -name node_modules \) -prune \
  -o -type f \( -name '*.sh' -o -name '*.yml' -o -name Makefile \) -print \
  | sed 's|^\./||' | LC_ALL=C sort >"$FILES"
count="$(wc -l <"$FILES" | tr -d ' ')"
if ! grep -Fxq tests/boot_test.sh "$FILES" || ! grep -Fxq Makefile "$FILES"; then
  echo "FAIL: exec redirect guard did not find the scripts to check" >&2
  exit 1
fi

hits="$(while IFS= read -r f; do scan "$f"; done <"$FILES")"
if [[ -n "$hits" ]]; then
  echo "FAIL: a bare exec discards the script's stderr for good; use plain 'exec N>&-'" >&2
  printf '%s\n' "$hits" >&2
  exit 1
fi

echo "PASS: no bare exec discards stderr ($count scripts checked)"
