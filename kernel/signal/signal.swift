// SPDX-License-Identifier: Apache-2.0
// signal.swift — minimal per-process signal support.
//
// M7 scope: enough to make Ctrl-C interrupt a running command. The default
// action for an uncaught SIGINT is to terminate the process (exit status
// 128+signo); SIG_IGN is honored; NPM10 added custom handler delivery on
// syscall return via a kernel-built user signal frame and sigreturn.
//
// Pending signals (HC36) and dispositions are per-process; both live with the rest
// of the process state in process.swift, and this file decides what happens. A
// signal is marked pending for a process and delivered in that process's own
// context when it next returns to EL0, from a syscall or from an interrupt. So the
// sender never touches a process that may be running on another CPU.
//
// Promptness: a process running in EL0 takes a timer interrupt every tick. One that
// blocks in EL1 either wakes every tick by itself or is woken by the tick (see
// processOnTick), finds signalPendingForCurrent() true and returns -EINTR.

let SIGINT: Int = 2
let SIGILL: Int = 4
let SIGTRAP: Int = 5
let SIGBUS: Int = 7
let SIGKILL: Int = 9
let SIGSEGV: Int = 11
let SIGPIPE: Int = 13
let SIGTERM: Int = 15
let SIGCHLD: Int = 17

let SIG_DFL: UInt = 0
let SIG_IGN: UInt = 1

let signalCount = 32 // valid signal numbers are 1..<signalCount

func signalIsValid(_ sig: Int) -> Bool {
    sig > 0 && sig < signalCount
}

/// True if a signal is waiting that the running process can take now. Blocked
/// syscalls poll this to break out and let the syscall-return path deliver it. A
/// signal that has to wait until a running handler returns does not count, or a
/// blocking call made by the handler would fail over and over.
func signalPendingForCurrent() -> Bool {
    let me = processCurrentSlot()
    if me < 0 || !processSignalHasPending(me) { return false }
    if processSignalIsPending(me, SIGKILL) { return true }
    return !processSignalHandlerRunning(me, userSP: processCurrentSyscallUserSP())
}

/// Mark `sig` pending for `slot`, unless it is ignored. The signal is delivered
/// when that slot next returns to EL0.
func signalRaiseSlot(_ slot: Int, _ sig: Int) {
    guard signalIsValid(sig) else { return }
    if processSignalHandler(slot, sig) == SIG_IGN { return }
    processSignalMarkPending(slot, sig)
}

/// Mark a signal pending for the running process (raise() with a handler).
func signalRaise(_ sig: Int) {
    let me = processCurrentSlot()
    if me < 0 { return }
    signalRaiseSlot(me, sig)
}

/// Deliver what is pending to the running process, on its way back to EL0. A
/// custom handler is entered by rewriting the trap frame, one per return; further
/// ones wait until it has returned. The default action does not return.
func signalDeliverToCurrentFrame(_ frame: UnsafeMutablePointer<UInt>) {
    let me = processCurrentSlot()
    if me < 0 { return }
    processSignalForgetLeftHandler(me, userSP: frame[trapFrameSPIndex])
    if !processSignalHasPending(me) { return }

    if processSignalIsPending(me, SIGKILL) {
        // Raised only for the threads of a process that is being terminated, and for
        // its leader when one of the threads died of a signal.
        processSignalClearPending(me, SIGKILL)
        if processCurrentIsThread() { processExit(0) }
        processTerminateBySignal(processPendingFatalSignal()) // never returns
    }

    for sig in 1..<signalCount where processSignalIsPending(me, sig) {
        let handler = processSignalHandler(me, sig)
        if handler == SIG_IGN {
            processSignalClearPending(me, sig)
        } else if handler == SIG_DFL {
            processSignalClearPending(me, sig)
            processTerminateBySignal(sig) // never returns
        } else if !processSignalHandlerRunning(me, userSP: frame[trapFrameSPIndex]) {
            processSignalClearPending(me, sig)
            if !processInstallSignalFrame(sig: sig, handler: handler,
                                          restorer: processSignalRestorer(me, sig), frame: frame) {
                // No usable stack or no trampoline: the handler cannot run, now or later.
                processTerminateBySignal(SIGSEGV) // never returns
            }
        }
    }
}
