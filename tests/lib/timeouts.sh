# SPDX-License-Identifier: Apache-2.0
#
# Shared QEMU harness timeout ceilings.
#
# DEMO_BOOT_TIMEOUT — poll ceiling (seconds) for the *first* await after QEMU is
# launched, when it waits for the end of the boot: the login prompt, a service
# that init starts, or the shell of a minimal disk without console-login.
#
# Slow nightly runners have timed out past 240 s (e.g. log_export at 248 s).
# Default 480 s is 2× that and tracks the observed ~2× suite wall-clock variance
# (34 min vs 18 min make test) with real headroom. This is a ceiling, not a sleep:
# a healthy boot returns as soon as the marker appears, so `make test` wall clock
# does not grow when everything passes.
#
# Do NOT use DEMO_BOOT_TIMEOUT for later awaits (password, shell, assertion markers,
# negative checks). Those stay short so real hangs fail fast. Also leave harnesses
# whose first await is an early kernel line on their own short ceilings.
#
# Override (either works; DEMO_BOOT_TIMEOUT wins if both are set):
#   DEMO_BOOT_TIMEOUT=<seconds>
#   TIMEOUT=<seconds>          # legacy name used by several harnesses
#
# Important: source this file *before* any script-local
#   TIMEOUT="${TIMEOUT:-N}"
# default that is meant only as an assertion ceiling. Otherwise a low local
# default would shrink the boot budget. Scripts that previously used TIMEOUT
# solely for the first boot await should use "$DEMO_BOOT_TIMEOUT" instead.
#
# Usage:
#   ROOT="$(cd "$(dirname "$0")/.." && pwd)"
#   # shellcheck source=tests/lib/timeouts.sh
#   source "$ROOT/tests/lib/timeouts.sh"
#   await "<first readiness marker>" "$DEMO_BOOT_TIMEOUT" || ...

if [[ -z "${DEMO_BOOT_TIMEOUT:-}" ]]; then
  if [[ -n "${TIMEOUT:-}" ]]; then
    DEMO_BOOT_TIMEOUT="$TIMEOUT"
  else
    DEMO_BOOT_TIMEOUT=480
  fi
fi
