// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- BZip2-compatible CRC32                                  --*/
/*---                                              CRC32.swift ---*/
/*-------------------------------------------------------------*/
//
// Faithful port of `crctable.c` / the `BZ_UPDATE_CRC` family of macros in
// `bzlib_private.h`. This is *not* the common reflected zlib/CRC-32 variant:
// bzip2 uses the AUTODIN-II / Ethernet / FDDI polynomial 0x04c11db7 with
// most-significant-bit-first shifting, no input/output reflection.
//
// Rather than transcribe the 256-entry literal table from `crctable.c` (and
// risk a silent typo breaking bit-exactness), the table is generated at
// startup using the exact same bit-serial algorithm the reference `mk251.c`
// tool would use to produce that file. See ADR 0003 for the rationale.

/// BZip2's CRC-32 variant (poly 0x04c11db7, non-reflected, MSB first).
///
/// Usage mirrors `BZ_INITIALISE_CRC` / `BZ_UPDATE_CRC` / `BZ_FINALISE_CRC`:
/// ```swift
/// var crc = BZip2CRC32()
/// crc.update(bytes)
/// let finalValue = crc.finalize()
/// ```
struct BZip2CRC32 {
    /// Table equivalent to `BZ2_crc32Table` in crctable.c.
    static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i) << 24
            for _ in 0..<8 {
                if (crc & 0x8000_0000) != 0 {
                    crc = (crc << 1) ^ 0x04c1_1db7
                } else {
                    crc = crc << 1
                }
            }
            t[i] = crc
        }
        return t
    }()

    /// Running CRC register. Matches `BZ_INITIALISE_CRC`.
    private(set) var value: UInt32 = 0xffff_ffff

    init() {}

    /// Matches `BZ_UPDATE_CRC(crcVar, cha)`:
    /// `crcVar = (crcVar << 8) ^ table[(crcVar >> 24) ^ (UChar)cha]`
    @inline(__always)
    mutating func update(_ byte: UInt8) {
        let idx = Int((value >> 24) ^ UInt32(byte))
        value = (value << 8) ^ BZip2CRC32.table[idx]
    }

    mutating func update<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for b in bytes { update(b) }
    }

    /// Matches `BZ_FINALISE_CRC(crcVar)`: `crcVar = ~crcVar`.
    /// Returns the finalized CRC without mutating `self`, so a caller can
    /// keep accumulating if needed (bzip2 itself never does, but it keeps
    /// the type easy to reason about).
    func finalized() -> UInt32 {
        ~value
    }

    /// Combines a just-finalized block CRC into the running stream
    /// (`combinedCRC`) accumulator, matching:
    /// `combinedCRC = (combinedCRC << 1) | (combinedCRC >> 31); combinedCRC ^= blockCRC;`
    static func combine(_ combinedCRC: UInt32, withBlockCRC blockCRC: UInt32) -> UInt32 {
        var c = combinedCRC
        c = (c << 1) | (c >> 31)
        c ^= blockCRC
        return c
    }
}
