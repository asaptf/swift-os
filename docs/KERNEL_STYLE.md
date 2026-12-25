# Kernel Style

How kernel source should read. [CONTRIBUTING.md](../CONTRIBUTING.md) has the
project rules (language, freestanding Swift, licensing); this page is about the
code itself. `make kernel-style-test` checks the parts a program can check.

## Names say what a thing does

Milestone codes (`S4a`, `C5b`, `U1d`) belong in [NOTES.md](NOTES.md) and in commit
messages. A reader of the code does not know them and should not have to. This holds
for the programs in `userland/`, for tests, scripts, host tools and make targets too, and
the check covers them.

| Instead of | Write |
| --- | --- |
| `vfsS4bReadinessSelfTest()` | `fileTablesAreSound()` |
| `// U1d: attempt-based rollback.` | `// Roll back after too many failed boot attempts.` |
| `uartPuts("D1 OK: datafs mounted at /data\n")` | `uartPuts("datafs: mounted at /data\n")` |

A log line starts with the subsystem and then says what happened. `klog` prints the
subsystem itself, so the message does not repeat it. A program starts its lines with
its own name: `brkdemo: shrink and regrow OK`.

## Comments say why

Explain a constraint, an ordering, a hardware rule, or a choice that looks wrong at
first sight. Do not retell the code, and do not record what an earlier version did.

## One way to stop

- A fatal check calls `kpanic("reason")`. It prints the reason and the latest log
  entries and reboots, so a remote machine comes back.
- Code that has more to print, such as registers or a lock's name, prints it and
  calls `panicReboot`.
- A check of the machine at boot, such as a CPU that does not start, is one line:
  `bootCheck(passed, orPanic: "reason")`. A check of the kernel's own code belongs in
  `kernel/selftest/`, not in the boot.
- Halt only where a reboot cannot help, and then with `wfi()` in the loop. Never
  write `while true {}`.
- A function that does not return has the type `-> Never`.

## Functions and files have one job

A function over 100 lines usually does several things. Split it where its parts can
be named. When you move code, move it in a commit of its own and change it in
another, or the change cannot be reviewed.

## Test code stays out of the way

Demos, stress runs and their counters should not sit between the functions they
exercise. Test what the kernel does. A test that searches the source for a string
breaks on every rename and proves little.

## Budgets

Older code does not follow all of this yet. `tests/kernel_style_test.swift` holds a
budget for each rule it checks, set to the current count. New code must not raise a
count. When a cleanup lowers one, lower the budget in the same change. To see every
place a rule applies to:

```sh
make kernel-style-test
build/kernel_style_test --list
```
