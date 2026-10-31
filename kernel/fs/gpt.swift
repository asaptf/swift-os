// SPDX-License-Identifier: Apache-2.0
// Bounded GPT reader for SwiftOS storage partitions. Pure parsing shared with
// host tests; caller reads the advertised table only after header validation.
struct GptHeader {
    var entriesLBA: UInt64
    var entryCount: Int
    var tableCRC: UInt32
    var firstUsable: UInt64
    var lastUsable: UInt64
}
struct GptPartition {
    var first: UInt64
    var count: UInt64
    var kind: UInt8 // 1 = A/B store, 2 = datafs
}

private func gptU32(_ p: UnsafeRawPointer, _ off: Int) -> UInt32 {
    var n: UInt32 = 0
    for i in 0..<4 { n |= UInt32(p.load(fromByteOffset: off + i, as: UInt8.self)) << (i * 8) }
    return n
}
private func gptU64(_ p: UnsafeRawPointer, _ off: Int) -> UInt64 {
    UInt64(gptU32(p, off)) | (UInt64(gptU32(p, off + 4)) << 32)
}

func gptHeader(_ p: UnsafeRawPointer, sectors: UInt64) -> GptHeader? {
    if sectors < 68 { return nil }
    let magic: [UInt8] = [69, 70, 73, 32, 80, 65, 82, 84]
    for i in 0..<8 { if p.load(fromByteOffset: i, as: UInt8.self) != magic[i] { return nil } }
    let size = Int(gptU32(p, 12))
    if gptU32(p, 8) != 0x10000 || size < 92 || size > 512 || gptU32(p, 20) != 0 { return nil }
    var copy = [UInt8](repeating: 0, count: size)
    for i in 0..<size { copy[i] = (16..<20).contains(i) ? 0 : p.load(fromByteOffset: i, as: UInt8.self) }
    if copy.withUnsafeBytes({ swosbootCrc32($0.baseAddress!, size) }) != gptU32(p, 16) { return nil }
    let first = gptU64(p, 40), last = gptU64(p, 48)
    let table = gptU64(p, 72), count = Int(gptU32(p, 80))
    if gptU64(p, 24) != 1 || gptU64(p, 32) >= sectors || gptU64(p, 32) <= last ||
       first < 34 || first > last || last >= sectors || count < 1 || count > 128 ||
       gptU32(p, 84) != 128 || table < 2 || table >= first ||
       UInt64((count * 128 + 511) / 512) > first - table { return nil }
    return GptHeader(entriesLBA: table, entryCount: count, tableCRC: gptU32(p, 88),
                     firstUsable: first, lastUsable: last)
}

func gptPartitions(_ p: UnsafeRawPointer, header h: GptHeader) -> [GptPartition]? {
    if swosbootCrc32(p, h.entryCount * 128) != h.tableCRC { return nil }
    // Private partition type GUIDs, serialized in GPT mixed-endian form:
    // 53574f53-424f-4f54-8000-000000000001 (store), ...0002 (data).
    let prefix: [UInt8] = [0x53,0x4f,0x57,0x53,0x4f,0x42,0x54,0x4f,0x80,0,0,0,0,0,0]
    var ranges: [(UInt64, UInt64)] = []
    var result: [GptPartition] = []
    for i in 0..<h.entryCount {
        let e = p.advanced(by: i * 128)
        var empty = true
        for j in 0..<16 { if e.load(fromByteOffset: j, as: UInt8.self) != 0 { empty = false } }
        if empty { continue }
        let first = gptU64(e, 32), last = gptU64(e, 40)
        if first < h.firstUsable || last > h.lastUsable || last < first { return nil }
        for r in ranges { if first <= r.1 && last >= r.0 { return nil } }
        ranges.append((first, last))
        var matches = true
        for j in 0..<15 { if e.load(fromByteOffset: j, as: UInt8.self) != prefix[j] { matches = false } }
        let kind = e.load(fromByteOffset: 15, as: UInt8.self)
        if matches && (kind == 1 || kind == 2) {
            result.append(GptPartition(first: first, count: last - first + 1, kind: kind))
        }
    }
    return result
}
