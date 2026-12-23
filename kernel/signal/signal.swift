// SPDX-License-Identifier: Apache-2.0
// signal.swift — minimal per-process signal support.
//
// M7 scope: enough to make Ctrl-C interrupt a running command. The default
// action is to terminate the process (exit status 128+signo), except that SIGCHLD
// is ignored by default; SIG_IGN is honored; NPM10 added custom handler delivery on
// syscall return via a kernel-built user signal frame and sigreturn.
//
// Pending signals (HC36) and dispositions are per-process; both live with the rest
// of the process state in process.swift, and this file decides what happens. A
// signal is marked pending for a process and delivered in that process's own
// context when it next returns to EL0, from a syscall or from an interrupt. So the
// sender never touches a process that may be running on another CPU. A signal the
// mask blocks stays pending until sigprocmask or sigsuspend lets it through.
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
let SIGSTOP: Int = 17
let SIGCHLD: Int = 20 // newlib's numbers, not Linux's (17 there)

let SIG_DFL: UInt = 0
let SIG_IGN: UInt = 1

let signalCount = 32 // valid signal numbers are 1..<signalCount

// The signals a mask can block: every valid one except SIGKILL and SIGSTOP.
let signalBlockableMask: UInt64 =
    ((1 << UInt64(signalCount)) - 2) & ~((1 << UInt64(SIGKILL)) | (1 << UInt64(SIGSTOP)))

func signalIsValid(_ sig: Int) -> Bool {
    sig > 0 && sig < signalCount
}

/// True if `slot` does nothing about `sig`: it is ignored, or left at a default
/// action that is to ignore it.
func signalIsIgnored(_ slot: Int, _ sig: Int) -> Bool {
    signalIsIgnored(sig, by: processSignalHandler(slot, sig))
}

/// The same for a handler already read. Another thread can change the handler at any
/// time, so code that acts on it must read it once.
func signalIsIgnored(_ sig: Int, by handler: UInt) -> Bool {
    handler == SIG_IGN || (handler == SIG_DFL && sig == SIGCHLD)
}

/// True if `slot` has a pending signal that is neither blocked nor ignored. Only
/// such a signal ends a blocking call.
func signalHasDeliverable(_ slot: Int) -> Bool {
    let bits = processSignalUnblockedBits(slot)
    if bits == 0 { return false }
    for sig in 1..<signalCount where bits & (UInt64(1) << UInt64(sig)) != 0 {
        if !signalIsIgnored(slot, sig) { return true }
    }
    return false
}

/// True if a signal is waiting that the running process can take now. Blocked
/// syscalls poll this to break out and let the syscall-return path deliver it. A
/// signal that has to wait until a running handler returns does not count, or a
/// blocking call made by the handler would fail over and over.
func signalPendingForCurrent() -> Bool {
    let me = processCurrentSlot()
    if me < 0 || !signalHasDeliverable(me) { return false }
    if processSignalIsPending(me, SIGKILL) { return true }
    return !processSignalHandlerRunning(me, userSP: processCurrentSyscallUserSP())
}

/// Mark `sig` pending for `slot`, unless it is ignored. The signal is delivered
/// when that slot next returns to EL0. A blocked signal is always kept: what to do
/// with it is decided when it is unblocked, and there may be a handler by then.
func signalRaiseSlot(_ slot: Int, _ sig: Int) {
    guard signalIsValid(sig) else { return }
    if signalIsIgnored(slot, sig) && !processSignalIsBlocked(slot, sig) { return }
    processSignalMarkPending(slot, sig)
}

/// Deliver what is pending to the running process, on its way back to EL0. A
/// custom handler is entered by rewriting the trap frame, one per return; further
/// ones wait until it has returned. The default action does not return.
func signalDeliverToCurrentFrame(_ frame: UnsafeMutablePointer<UInt>) {
    let me = processCurrentSlot()
    if me < 0 { return }
    processSignalForgetLeftHandler(me, userSP: frame[trapFrameSPIndex])
    signalDeliverUnblocked(me, frame)
    processSignalEndSuspend(me)
}

/// The process may be killed before it has run at all. The assembly stubs that start a
/// process or a thread in user mode do not pass the checks for signals, so they call this.
@_cdecl("signal_before_first_run")
func signalBeforeFirstRun() {
    signalEndIfKilled(processCurrentSlot())
}

/// Does not return if the process of `me` is being terminated. The threads just leave;
/// the leader dies of the signal that was sent, which need not be SIGKILL.
private func signalEndIfKilled(_ me: Int) {
    if !processSignalIsPending(me, SIGKILL) { return }
    processSignalClearPending(me, SIGKILL)
    if processCurrentIsThread() { processExit(0) }
    processTerminateBySignal(processPendingFatalSignal())
}

private func signalDeliverUnblocked(_ me: Int, _ frame: UnsafeMutablePointer<UInt>) {
    let bits = processSignalUnblockedBits(me)
    if bits == 0 { return }

    signalEndIfKilled(me)

    for sig in 1..<signalCount where bits & (UInt64(1) << UInt64(sig)) != 0 {
        let handler = processSignalHandler(me, sig)
        if signalIsIgnored(sig, by: handler) {
            processSignalClearPending(me, sig)
        } else if handler == SIG_DFL {
            processSignalClearPending(me, sig)
            processTerminateBySignal(sig)
        } else if !processSignalHandlerRunning(me, userSP: frame[trapFrameSPIndex]) {
            processSignalClearPending(me, sig)
            if !processInstallSignalFrame(sig: sig, handler: handler,
                                          restorer: processSignalRestorer(me, sig), frame: frame) {
                // No usable stack or no trampoline: the handler cannot run, now or later.
                processTerminateBySignal(SIGSEGV)
            }
        }
    }
}
