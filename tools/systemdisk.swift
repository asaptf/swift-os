// SPDX-License-Identifier: Apache-2.0
// Build a single GPT disk: ESP (kernel A/B), SWOSBOOT (base A/B), datafs.
// sgdisk/mtools provide GPT/FAT formatting; no mount or privileged host writes.
import Foundation

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("systemdisk: \(message)\n".utf8)); exit(1)
}
private func run(_ args: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["MTOOLS_SKIP_CHECK"] = "1"
    process.environment = env
    try process.run(); process.waitUntilExit()
    if process.terminationStatus != 0 { fail("tool failed: \(args[0])") }
}
private func copy(_ input: URL, into output: FileHandle, offset: UInt64) throws {
    let src = try FileHandle(forReadingFrom: input); defer { try? src.close() }
    try output.seek(toOffset: offset)
    while let bytes = try src.read(upToCount: 1024 * 1024), !bytes.isEmpty { try output.write(contentsOf: bytes) }
}
@main struct SystemDisk {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 5, let dataMiB = UInt64(args[4]), dataMiB >= 16, dataMiB <= 32768 else {
            fail("usage: systemdisk NEW.img ESP_DIRECTORY STORE.img DATA_MiB (16...32768)")
        }
        let fm = FileManager.default
        let image = URL(fileURLWithPath: args[1]).standardizedFileURL
        let esp = URL(fileURLWithPath: args[2], isDirectory: true)
        let store = URL(fileURLWithPath: args[3])
        guard image.pathExtension == "img", !image.path.hasPrefix("/dev/"), !fm.fileExists(atPath: image.path) else {
            fail("output must be a new .img file, never a device or existing file")
        }
        for name in ["EFI/BOOT/BOOTAA64.EFI", "EFI/swift-os/kernelA.bin", "EFI/swift-os/kernelB.bin", "EFI/swift-os/kernel-boot", "EFI/swift-os/base.img"] {
            guard fm.fileExists(atPath: esp.appendingPathComponent(name).path) else { fail("missing \(name)") }
        }
        let size = try fm.attributesOfItem(atPath: store.path)[.size] as! UInt64
        let signature = try FileHandle(forReadingFrom: store)
        guard try signature.read(upToCount: 8) == Data("SWOSBOOT".utf8) else { fail("not a SWOSBOOT store") }
        try signature.close()
        let mib: UInt64 = 1024 * 1024
        let espFirst: UInt64 = 2048, espCount: UInt64 = 256 * 2048
        let storeFirst = espFirst + espCount
        let storeCount = ((size + mib - 1) / mib) * 2048
        let dataFirst = storeFirst + storeCount
        let dataCount = dataMiB * 2048
        let total = (dataFirst + dataCount + 2048) * 512
        guard fm.createFile(atPath: image.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { fail("create output") }
        let out = try FileHandle(forWritingTo: image); defer { try? out.close() }
        try out.truncate(atOffset: total)
        try run(["sgdisk", "--clear", "--new=1:\(espFirst):\(espFirst + espCount - 1)", "--typecode=1:EF00", "--change-name=1:SwiftOS ESP",
                 "--new=2:\(storeFirst):\(storeFirst + storeCount - 1)", "--typecode=2:53574F53-424F-4F54-8000-000000000001", "--change-name=2:SwiftOS base A-B",
                 "--new=3:\(dataFirst):\(dataFirst + dataCount - 1)", "--typecode=3:53574F53-424F-4F54-8000-000000000002", "--change-name=3:SwiftOS data", image.path])
        let drive = "\(image.path)@@\(espFirst * 512)"
        try run(["mformat", "-i", drive, "-T", "\(espCount)", "-F", "-v", "SWIFTOS", "::"])
        try run(["mcopy", "-i", drive, "-s", esp.appendingPathComponent("EFI").path, "::/"])
        try copy(store, into: out, offset: storeFirst * 512)
        try out.seek(toOffset: dataFirst * 512)
        try out.write(contentsOf: Data("SWDATAFS".utf8))
        try out.synchronize()
        try run(["sgdisk", "--verify", image.path])
        print("systemdisk: \(image.path) — ESP 256 MiB, base A/B \(storeCount / 2048) MiB, data \(dataMiB) MiB")
    }
}
