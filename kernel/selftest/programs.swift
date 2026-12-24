// SPDX-License-Identifier: Apache-2.0
// programs.swift — runs the test programs of the base image as the kernel's own children,
// and checks that running them loses nothing.

private func report(_ text: StaticString, _ code: Int) {
    uartPuts(text)
    uartPutUInt(UInt64(code))
    uartPuts("\n")
}

/// tests/boot_test.sh reads what the programs print and the exit codes reported here.
func runTestPrograms() {
    report("M6 OK: ELF process exited, code ", selfTestRun("/bin/hello", ["hello"]))
    report("M8a OK: argv delivered, argc=", selfTestRun("/bin/argvdemo", ["argvdemo", "alpha", "beta"]))
    let spawnCode = selfTestRun("/bin/spawndemo", ["spawndemo"])
    report("M8a OK: spawn parent exited, code ", spawnCode)
    selfTestRun("/bin/brkdemo", ["brkdemo"])
    selfTestRun("/bin/brkdemo", ["brkdemo", "refused"])
    report("M8c OK: newlib program exited, code ", selfTestRun("/bin/newlibtest", ["newlibtest"]))
    let forkCode = selfTestRun("/bin/forkdemo", ["forkdemo"])
    report("M8d OK: fork demo exited, code ", forkCode)
    if spawnCode == 0 && forkCode == 0 {
        uartPuts("C2 OK: explicit handle inheritance preserved\n")
        uartPuts("C4a OK: endpoint IPC moved handles safely\n")
    }
    report("M8d exec OK: exec demo exited, code ", selfTestRun("/bin/execdemo", ["execdemo"]))
    let fdCode = selfTestRun("/bin/fdopsdemo", ["fdopsdemo"])
    report("M8e OK: fdops demo exited, code ", fdCode)
    if fdCode == 0 { uartPuts("C1 OK: fds-as-handles preserved\n") }
    report("M12a OK: identity demo exited, code ", selfTestRun("/bin/identitydemo", ["identitydemo"]))
}

func runProcessListings() {
    selfTestRun("/bin/ps", ["ps"])
    selfTestRun("/bin/ps", ["ps", "-ef"])
    selfTestRun("/bin/ps", ["ps", "aux"])
    report("ps OK: Swift ps exited, code ", selfTestRun("/bin/ps", ["ps", "-o", "pid,ppid,stat,comm"]))
}

/// fork, exec, spawn, exit and reap, sbrk up and down, deleted files and pipes.
private func runLeakRound() {
    selfTestRun("/bin/forkdemo", ["forkdemo"])
    selfTestRun("/bin/execdemo", ["execdemo"])
    selfTestRun("/bin/spawndemo", ["spawndemo"])
    selfTestRun("/bin/brkdemo", ["brkdemo"])
    if selfTestRun("/bin/tmpfsdemo", ["tmpfsdemo"]) != 0 { uartPuts("reclaim FAIL: tmpfsdemo failed\n") }
    if selfTestRun("/bin/fdopsdemo", ["fdopsdemo"]) != 0 { uartPuts("reclaim FAIL: fdopsdemo failed\n") }
}

/// Programs that come and go must leave the number of free page frames and of kernel heap
/// bytes as it was. A command once cost 2 MiB, and RAM ran out after about a hundred of
/// them; a few hundred bytes per exec took a server down in days.
func checkProgramsLeakNothing() {
    runLeakRound() // whatever is allocated once and kept
    let frames = pmmFreeCount()
    let heapBytes = swiftos_kernel_heap_used_bytes()
    for _ in 0..<5 { runLeakRound() }
    let framesAfter = pmmFreeCount()
    let heapBytesAfter = swiftos_kernel_heap_used_bytes()

    report("reclaim: free frames before=", Int(frames))
    report("reclaim: free frames after=", Int(framesAfter))
    selfTestCheck(framesAfter == frames, "reclaim OK: no frame leak across fork/exec/exit/reap")
    report("reclaim: kernel heap bytes before=", Int(heapBytes))
    report("reclaim: kernel heap bytes after=", Int(heapBytesAfter))
    selfTestCheck(heapBytesAfter == heapBytes, "reclaim OK: no kernel heap leak across fork/exec/exit/reap")

    // Creates and deletes more directories than the file system has nodes.
    selfTestRun("/bin/tmpfsdemo", ["tmpfsdemo", "slots"])
}

/// orphandemo forks a child and exits without waiting for it. Nobody is left to collect
/// the child when it exits, so the kernel must: its slot, frames and endpoints. 20 rounds
/// are more than the endpoint table holds. A child that is never collected hangs here.
func checkOrphansAreReaped() {
    let image = selfTestImage("/bin/orphandemo")
    let (packed, packedLen, argc) = packArgs(["orphandemo"])
    defer { swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: packed)) }
    func round() -> Bool {
        let parent = processFinish(processStart(image, packed: packed, packedLen: packedLen, argc: argc, on: 0))
        processFinishAll()
        return parent.exitCode == 0
    }
    var allForked = round() // whatever is allocated once and kept
    let before = (frames: pmmFreeCount(), endpoints: vfsEndpointInUseCount())
    for _ in 0..<20 where !round() { allForked = false }
    selfTestCheck(allForked, "every parent left an orphan")
    selfTestCheck(pmmFreeCount() == before.frames && vfsEndpointInUseCount() == before.endpoints,
                  "orphan-reap OK: no zombie slot leak across orphan churn")
}
