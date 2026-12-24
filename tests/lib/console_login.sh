# SPDX-License-Identifier: Apache-2.0
#
# console_login.sh — log in on the serial console of a guest that has just been
# started. The one place that knows what a boot prints and asks before a shell is
# there; a test that needs a shell calls console_login and nothing else.
#
# Usage (after ROOT is set; QEMU reads its input from fd 3, see send_line.sh):
#   # shellcheck source=tests/lib/console_login.sh
#   source "$ROOT/tests/lib/console_login.sh"
#   console_login root "$LOG" "$QP" || fail "$LOGIN_ERROR"
#
# console_login USER LOG QEMU_PID [FROM_BYTE]
#   Wait for the login prompt, log in with the development image's factory
#   password, wait until the shell reads its input.
# console_enter_password USER LOG QEMU_PID [FROM_BYTE] [PASSWORD]
#   The same without the shell: for a login that must fail, or for a login shell
#   that is itself the program under test.
#
# Both look only at what LOG holds after FROM_BYTE (default 0), so they also work
# for a second login in the same log. Both return 1 and put the reason into
# LOGIN_ERROR when the step does not happen; a kernel panic or a QEMU that is gone
# ends the wait at once.

# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"

LOGIN_ERROR=""

# _login_await TEXT SECONDS LOG QEMU_PID FROM_BYTE WHAT
_login_await() {
  local text="$1" deadline=$((SECONDS + $2)) log="$3" pid="$4" from="$5" what="$6"
  while true; do
    tail -c "+$((from + 1))" "$log" 2>/dev/null | grep -qaF -- "$text" && return 0
    if tail -c "+$((from + 1))" "$log" 2>/dev/null | grep -qaF "panic:"; then
      LOGIN_ERROR="kernel panic before $what"; return 1
    fi
    kill -0 "$pid" 2>/dev/null || { LOGIN_ERROR="QEMU exited before $what"; return 1; }
    (( SECONDS < deadline )) || { LOGIN_ERROR="timed out waiting for $what"; return 1; }
    sleep 0.1
  done
}

console_enter_password() {
  local user="$1" log="$2" pid="$3" from="${4:-0}" password="${5:-}"
  if [[ -z "$password" ]]; then
    password=swordfish
    [[ "$user" == guest ]] && password=guest
  fi
  if (( from == 0 )); then
    # The kernel runs an interactive demo once per boot, before the login prompt.
    _login_await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" "$log" "$pid" 0 \
      "tty line prompt" || return 1
    send_line 'tty-line'
    _login_await "M7 tty: running; press Ctrl-C" 60 "$log" "$pid" 0 "tty Ctrl-C prompt" || return 1
    printf '\003' >&3
  fi
  _login_await "swift-os login:" 180 "$log" "$pid" "$from" "login prompt" || return 1
  send_line "$user"
  _login_await "Password:" 90 "$log" "$pid" "$from" "password prompt" || return 1
  send_line "$password"
}

console_login() {
  console_enter_password "$@" || return 1
  # Printed when the password was right, just before the shell is started.
  _login_await "M12c: shell ready" 180 "$2" "$3" "${4:-0}" "shell of $1" || return 1
  await_shell_ready "$2" 60
}
