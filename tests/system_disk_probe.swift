// SPDX-License-Identifier: Apache-2.0
// Guest-side durability proof, independent of shell redirection or libc.
@_cdecl("main")
func main(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ env: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    let marker: StaticString = "SYSTEM-DISK-PERSIST\n"
    let write = argc > 1 && argv?[1]?[0] == 119
    let fd = swiftos_open("/data/proof", write ? 0xc1 : 0)
    if fd < 0 { swiftos_puts("probe: open failed\n"); return 1 }
    defer { _ = swiftos_close(fd) }
    if write {
        let count = marker.withUTF8Buffer { swiftos_write(fd, $0.baseAddress!, UInt($0.count)) }
        if count != marker.utf8CodeUnitCount || swiftos_fsync(fd) != 0 {
            swiftos_puts("probe: write/fsync failed\n"); return 1
        }
    } else {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = buffer.withUnsafeMutableBytes { swiftos_read(fd, $0.baseAddress!, UInt($0.count)) }
        if count != marker.utf8CodeUnitCount { return 1 }
        var valid = true
        marker.withUTF8Buffer { expected in
            for i in 0..<expected.count { if expected[i] != buffer[i] { valid = false } }
        }
        if !valid { return 1 }
    }
    // Cross the old 256-inode ceiling, then verify after both update and rollback.
    let items = argc > 2 ? 100 : 300
    for i in 0..<items {
        var path: [CChar] = Array("/data/item000".utf8).map { CChar($0) } + [0]
        path[10] = CChar(48 + i / 100)
        path[11] = CChar(48 + (i / 10) % 10)
        path[12] = CChar(48 + i % 10)
        let item = path.withUnsafeBufferPointer { swiftos_open($0.baseAddress!, write ? 0xc1 : 0) }
        if item < 0 { swiftos_puts("probe: inode capacity/persistence failed\n"); return 1 }
        if write && swiftos_fsync(item) != 0 { _ = swiftos_close(item); return 1 }
        _ = swiftos_close(item)
    }
    swiftos_puts("SYSTEM-DISK-PERSIST OK\n")
    return 0
}
