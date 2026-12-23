// SPDX-License-Identifier: Apache-2.0
// datafs_check.swift — offline consistency check of datafs disk images.
//
//   datafs_check IMAGE...
//
// Every block an inode points at must be marked used in the bitmap and belong to
// one file only; otherwise a later write would destroy that file's data. Blocks
// marked used that nothing points at only waste space, so they are counted but are
// not errors. So are deleted files that were still open when the machine stopped
// (parent 0xffff); the next mount frees them. Prints one line per image and exits 1
// if any image has errors.
import Foundation

private func check(_ path: String) throws -> Bool {
    let disk = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
    func u32(_ off: Int) -> Int {
        (0..<4).reduce(0) { $0 | Int(disk[off + $1]) << ($1 * 8) }
    }
    let blockSize = 4096
    guard disk.count >= blockSize, disk.starts(with: Array("SWDATAFS".utf8)), u32(8) == 2 else {
        print("\(path): not a formatted datafs image")
        return false
    }
    let total = u32(16), inodeCount = u32(20), bitmap = u32(32) * blockSize, dataStart = u32(40)
    func used(_ b: Int) -> Bool { disk[bitmap + b / 8] >> (b % 8) & 1 == 1 }

    var owner = [Int: Int]() // block -> inode
    var errors = 0, deleted = 0
    func claim(_ b: Int, _ ino: Int) {
        if b < dataStart || b >= total {
            print("\(path): inode \(ino) points at block \(b), outside the data area"); errors += 1
            return
        }
        if let other = owner[b] {
            print("\(path): block \(b) belongs to inodes \(other) and \(ino)"); errors += 1
        }
        if !used(b) { print("\(path): block \(b) of inode \(ino) is marked free"); errors += 1 }
        owner[b] = ino
    }
    for ino in 0..<inodeCount {
        let at = blockSize + ino * 128
        let index = u32(at + 12)
        if disk[at] != 0 && disk[at + 2] == 0xff && disk[at + 3] == 0xff { deleted += 1 }
        if disk[at] == 0 || index == 0 { continue } // free, or no data
        claim(index, ino)
        if index < dataStart || index >= total { continue }
        for k in 0..<(blockSize / 4) {
            let b = u32(index * blockSize + k * 4)
            if b != 0 { claim(b, ino) }
        }
    }
    let wasted = (dataStart..<total).filter { used($0) && owner[$0] == nil }.count
    print("\(URL(fileURLWithPath: path).lastPathComponent): errors=\(errors) wasted=\(wasted) deleted=\(deleted)")
    return errors == 0
}

@main struct DatafsCheck {
    static func main() throws {
        var ok = true
        for path in CommandLine.arguments.dropFirst() where try !check(path) { ok = false }
        exit(ok && CommandLine.argc > 1 ? 0 : 1)
    }
}
