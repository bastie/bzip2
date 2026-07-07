// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Foundation

/// Minimal, test-only MD5 implementation (RFC 1321). Used purely so
/// `CorpusTests` can check decoded output against the `.md5` files shipped
/// alongside the `bzip2-tests/` corpus (`md5sum < original > file.md5`)
/// without depending on the original uncompressed files, which -- per that
/// corpus's own README -- are deliberately not checked in. This lives in
/// the test target only; it is not part of the `bzip2` library and has no
/// bearing on the "no external dependencies" constraint for the library
/// itself (MD5 has nothing to do with bzip2's format).
enum MD5 {
    static func hex(of data: [UInt8]) -> String {
        digest(data).map { String(format: "%02x", $0) }.joined()
    }

    private static let s: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    ]

    private static let k: [UInt32] = (0..<64).map { i in
        UInt32(truncatingIfNeeded: Int64(floor(abs(sin(Double(i + 1))) * 4_294_967_296)))
    }

    private static func digest(_ message: [UInt8]) -> [UInt8] {
        var a0: UInt32 = 0x6745_2301
        var b0: UInt32 = 0xefcd_ab89
        var c0: UInt32 = 0x98ba_dcfe
        var d0: UInt32 = 0x1032_5476

        var msg = message
        let originalLenBits = UInt64(message.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in 0..<8 {
            msg.append(UInt8((originalLenBits >> (8 * UInt64(i))) & 0xff))
        }

        var chunkStart = 0
        while chunkStart < msg.count {
            let chunk = msg[chunkStart..<(chunkStart + 64)]
            var m = [UInt32](repeating: 0, count: 16)
            for j in 0..<16 {
                let base = chunk.startIndex + j * 4
                m[j] = UInt32(chunk[base])
                    | (UInt32(chunk[base + 1]) << 8)
                    | (UInt32(chunk[base + 2]) << 16)
                    | (UInt32(chunk[base + 3]) << 24)
            }

            var a = a0, b = b0, c = c0, d = d0
            for i in 0..<64 {
                var f: UInt32 = 0
                var g = 0
                switch i {
                case 0..<16:
                    f = (b & c) | (~b & d)
                    g = i
                case 16..<32:
                    f = (d & b) | (~d & c)
                    g = (5 * i + 1) % 16
                case 32..<48:
                    f = b ^ c ^ d
                    g = (3 * i + 5) % 16
                default:
                    f = c ^ (b | ~d)
                    g = (7 * i) % 16
                }
                f = f &+ a &+ k[i] &+ m[g]
                a = d
                d = c
                c = b
                b = b &+ ((f << s[i]) | (f >> (32 - s[i])))
            }

            a0 = a0 &+ a
            b0 = b0 &+ b
            c0 = c0 &+ c
            d0 = d0 &+ d
            chunkStart += 64
        }

        var out = [UInt8]()
        for word in [a0, b0, c0, d0] {
            out.append(UInt8(word & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 24) & 0xff))
        }
        return out
    }
}
