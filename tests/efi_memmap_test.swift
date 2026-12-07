// SPDX-License-Identifier: Apache-2.0
// Host unit test for kernel/mm/efi_memmap.swift: the UEFI memory map the loader
// hands the kernel through its image's handoff slot. Builds a fake physical memory holding a handoff block
// and a descriptor array shaped like the Hetzner VM's (4 GiB at 0x4000_0000,
// firmware regions at the top, unsorted), then checks the RAM run, the reserved
// ranges, and the handoff validation.

@main
struct EfiMemmapTest {
    static var failures = 0

    static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            print("FAIL: \(message)")
            failures += 1
        }
    }

    // Fake physical memory: word-addressed from `fakeBase`.
    static let fakeBase: UInt = 0x10_0000
    static var words = [UInt64](repeating: 0, count: 4096)

    static func load(_ pa: UInt) -> UInt64 {
        precondition(pa & 7 == 0, "unaligned load at \(pa)")
        precondition(pa >= fakeBase && (pa - fakeBase) / 8 < UInt(words.count), "load outside fake memory")
        return words[Int((pa - fakeBase) / 8)]
    }

    static func store(_ pa: UInt, _ v: UInt64) { words[Int((pa - fakeBase) / 8)] = v }

    static let handoff = fakeBase
    static let mapBase = fakeBase + 64
    static let descSize: UInt = 48   // what edk2/AAVMF reports (40-byte struct, padded)

    /// Write a descriptor table and the handoff block pointing at it.
    static func install(_ descs: [(UInt32, UInt, UInt)], magic: UInt64 = efiMemmapHandoffMagic,
                        descSize ds: UInt = descSize, sizeOverride: UInt? = nil) {
        for i in 0..<words.count { words[i] = 0 }
        var at = mapBase
        for (type, start, end) in descs {
            store(at, UInt64(type) | (0xDEAD_BEEF << 32))   // garbage in Pad must be ignored
            store(at + 8, UInt64(start))
            store(at + 16, 0)
            store(at + 24, UInt64((end - start) >> 12))
            store(at + 32, 0xF)
            at += ds
        }
        store(handoff, magic)
        store(handoff + 8, UInt64(mapBase))
        store(handoff + 16, UInt64(sizeOverride ?? UInt(descs.count) * ds))
        store(handoff + 24, UInt64(ds))
    }

    static let hetzner: [(UInt32, UInt, UInt)] = [
        (11, 0x0900_0000, 0x0900_1000),               // UART (MMIO)
        (7, 0x4200_0000, 0x5000_0000),
        (4, 0x4000_0000, 0x4008_0000),                 // boot services data
        (0, 0x5000_0000, 0x5000_1000),                 // reserved hole inside RAM
        (7, 0x5000_1000, 0x7C00_0000),
        (2, 0x7C00_0000, 0x7EE0_0000),                 // loader data: the base image
        (2, 0x4008_0000, 0x4200_0000),                 // loader data: the kernel
        (6, 0x1_3F00_0000, 0x1_3F10_0000),             // runtime services data
        (9, 0x1_3F10_0000, 0x1_3F20_0000),             // ACPI tables
        (3, 0x1_3F20_0000, 0x1_4000_0000),             // boot services code
        (7, 0x7EE0_0000, 0x1_3F00_0000),
        (11, 0x40_1000_0000, 0x40_2000_0000),          // PCIe ECAM (MMIO)
        (7, 0x8_8000_0000, 0x8_9000_0000),             // a second bank behind a gap
    ]

    static func main() {
        // Handoff validation.
        var m = EfiMemmap()
        install(hetzner)
        expect(efiMemmapRead(handoff: handoff, load: load, into: &m), "valid handoff accepted")
        expect(m.map == mapBase && m.descSize == descSize && m.count == UInt(hetzner.count),
               "handoff fields decoded")
        expect(!efiMemmapRead(handoff: 0, load: load, into: &m) && !m.valid, "an empty slot means no map")
        expect(!efiMemmapRead(handoff: handoff + 4, load: load, into: &m), "misaligned handoff rejected")
        install(hetzner, magic: 0x1234)
        expect(!efiMemmapRead(handoff: handoff, load: load, into: &m), "bad magic rejected")
        install(hetzner, descSize: 36)
        expect(!efiMemmapRead(handoff: handoff, load: load, into: &m), "descriptor smaller than the struct rejected")
        install(hetzner, sizeOverride: 100)
        expect(!efiMemmapRead(handoff: handoff, load: load, into: &m), "size not a multiple of descSize rejected")
        install(hetzner, sizeOverride: 0)
        expect(!efiMemmapRead(handoff: handoff, load: load, into: &m), "empty map rejected")
        install(hetzner, sizeOverride: 128 * 1024)
        expect(!efiMemmapRead(handoff: handoff, load: load, into: &m), "oversized map rejected")

        install(hetzner)
        _ = efiMemmapRead(handoff: handoff, load: load, into: &m)

        // The run the kernel lives in spans all 4 GiB, across the reserved hole
        // and the firmware regions, but not into the second bank or MMIO.
        var base: UInt = 0
        var end: UInt = 0
        expect(efiMemmapRamRun(m, containing: 0x4008_0000, load: load, base: &base, end: &end),
               "run containing the kernel found")
        expect(base == 0x4000_0000 && end == 0x1_4000_0000,
               "run is [0x4000_0000, 0x1_4000_0000), got [\(String(base, radix: 16)), \(String(end, radix: 16)))")
        expect(!efiMemmapRamRun(m, containing: 0x0900_0000, load: load, base: &base, end: &end),
               "an MMIO address is not RAM")
        expect(efiMemmapRamRun(m, containing: 0x8_8000_1000, load: load, base: &base, end: &end)
               && base == 0x8_8000_0000 && end == 0x8_9000_0000, "a separate bank is its own run")
        expect(!efiMemmapRamRun(m, containing: 0x2_0000_0000, load: load, base: &base, end: &end),
               "an address in no descriptor has no run")

        // Reserved parts of the run: the hole, runtime data and ACPI tables. Boot
        // services and loader memory are free once the kernel runs.
        var reserved: [(UInt, UInt)] = []
        efiMemmapForEachReserved(m, from: 0x4000_0000, to: 0x1_4000_0000, load: load) { s, e in
            reserved.append((s, e))
        }
        reserved.sort { $0.0 < $1.0 }
        expect(reserved.count == 3, "three reserved ranges, got \(reserved.count)")
        if reserved.count == 3 {
            expect(reserved[0] == (0x5000_0000, 0x5000_1000), "reserved hole")
            expect(reserved[1] == (0x1_3F00_0000, 0x1_3F10_0000), "runtime services data")
            expect(reserved[2] == (0x1_3F10_0000, 0x1_3F20_0000), "ACPI tables")
        }
        // Clipping to a sub-range.
        reserved = []
        efiMemmapForEachReserved(m, from: 0x5000_0800, to: 0x1_3F08_0000, load: load) { s, e in
            reserved.append((s, e))
        }
        reserved.sort { $0.0 < $1.0 }
        expect(reserved.count == 2 && reserved[0] == (0x5000_0800, 0x5000_1000)
               && reserved[1] == (0x1_3F00_0000, 0x1_3F08_0000), "reserved ranges are clipped")

        // A descriptor whose page count overflows the address space is skipped,
        // not wrapped into a bogus range.
        install([(7, 0x4000_0000, 0x5000_0000), (7, 0x5000_0000, 0x5000_1000)])
        store(mapBase + descSize + 24, UInt64.max)
        _ = efiMemmapRead(handoff: handoff, load: load, into: &m)
        expect(efiMemmapRamRun(m, containing: 0x4008_0000, load: load, base: &base, end: &end)
               && end == 0x5000_0000, "an overflowing descriptor does not extend the run")

        if failures > 0 {
            print("efi_memmap_test: \(failures) failure(s)")
            exit(1)
        }
        print("efi_memmap_test: OK")
    }
}

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
