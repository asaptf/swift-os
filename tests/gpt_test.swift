// SPDX-License-Identifier: Apache-2.0
import Foundation
@main struct GptTests {
    static func main() {
        func put(_ bytes: inout [UInt8], _ off: Int, _ value: UInt64, _ n: Int = 8) {
            for i in 0..<n { bytes[off + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        func crc(_ bytes: [UInt8]) -> UInt32 { bytes.withUnsafeBytes { swosbootCrc32($0.baseAddress!, bytes.count) } }
        var table = [UInt8](repeating: 0, count: 128 * 128)
        let type: [UInt8] = [0x53,0x4f,0x57,0x53,0x4f,0x42,0x54,0x4f,0x80,0,0,0,0,0,0,1]
        for i in 0..<16 { table[i] = type[i] }
        put(&table, 32, 2048); put(&table, 40, 4095)
        var header = [UInt8](repeating: 0, count: 512)
        for (i, b) in Array("EFI PART".utf8).enumerated() { header[i] = b }
        put(&header, 8, 0x10000, 4); put(&header, 12, 92, 4)
        put(&header, 24, 1); put(&header, 32, 99999)
        put(&header, 40, 34); put(&header, 48, 99966)
        put(&header, 72, 2); put(&header, 80, 128, 4); put(&header, 84, 128, 4)
        put(&header, 88, UInt64(crc(table)), 4)
        func sign(_ h: inout [UInt8]) { put(&h, 16, 0, 4); put(&h, 16, UInt64(crc(Array(h.prefix(92)))), 4) }
        sign(&header)
        func parse(_ h: [UInt8]) -> GptHeader? { h.withUnsafeBytes { gptHeader($0.baseAddress!, sectors: 100000) } }
        let h = parse(header)!
        let parts = table.withUnsafeBytes { gptPartitions($0.baseAddress!, header: h) }!
        precondition(parts.count == 1 && parts[0].first == 2048 && parts[0].count == 2048)
        var bad = header; bad[16] ^= 1; precondition(parse(bad) == nil)
        for (offset, value) in [(24, UInt64(2)), (32, UInt64(100000)), (40, UInt64(1)), (48, UInt64.max), (72, UInt64.max)] {
            bad = header; put(&bad, offset, value); sign(&bad); precondition(parse(bad) == nil)
        }
        bad = header; put(&bad, 80, 129, 4); sign(&bad); precondition(parse(bad) == nil)
        bad = header; put(&bad, 84, 256, 4); sign(&bad); precondition(parse(bad) == nil)
        var corrupt = table; corrupt[40] ^= 1
        precondition(corrupt.withUnsafeBytes { gptPartitions($0.baseAddress!, header: h) } == nil)
        for i in 0..<128 { corrupt[128 + i] = table[i] }
        var overlapHeader = h; overlapHeader.tableCRC = crc(corrupt)
        precondition(corrupt.withUnsafeBytes { gptPartitions($0.baseAddress!, header: overlapHeader) } == nil)
        var outside = table; put(&outside, 40, 100000)
        var outsideHeader = h; outsideHeader.tableCRC = crc(outside)
        precondition(outside.withUnsafeBytes { gptPartitions($0.baseAddress!, header: outsideHeader) } == nil)
        print("PASS: GPT CRC, bounds, overlap, partition type and geometry")
    }
}
