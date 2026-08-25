// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Bit-level stream I/O                                   ---*/
/*---                                             BitIO.swift ---*/
/*-------------------------------------------------------------*/
//
// Ports the bit-packing rules from `compress.c` (`bsW`, `bsNEEDW`,
// `bsPutUChar`, `bsPutUInt32`, `bsFinishWrite`) and the bit-unpacking rules
// from `decompress.c` (`GET_BITS`, `GET_UCHAR`, `GET_BIT`). bzip2 packs bits
// most-significant-bit first within each byte, and fields are written/read
// big-endian across byte boundaries. Getting this exactly right is what
// makes the container bit-for-bit compatible with the reference encoder.

/// Errors surfaced while reading a bzip2 bitstream.
///
/// Public because it crosses the `BZip2Core` library boundary: any
/// `throws` call into ``BZip2`` can surface one of these to a consuming
/// Swift project (see the Lastenheft / <doc:ADR-0011>).
public enum BZip2Error: Error, CustomStringConvertible, Sendable {
    case notBzip2
    case unexpectedEndOfStream
    case badBlockHeader
    case badMagic
    case dataError(String)
    case unsupportedBlockSize
    case crcMismatch(expectedBlock: UInt32, gotBlock: UInt32)
    case combinedCRCMismatch(expected: UInt32, got: UInt32)
    case ioError(String)
    case usageError(String)
    /// ``BZip2ComputeStrategy/manyCoreGPU`` was requested, but no usable
    /// GPU exists on this system (no Metal device, or the one-time
    /// correctness probe in `SuffixArrayGPU.isAvailable` failed). Unlike
    /// `.multiCore` vs. `.singleCore` -- which only affect how many CPU
    /// cores are used, always available -- `.manyCoreGPU` names a
    /// specific piece of hardware that may genuinely not exist, so
    /// requesting it explicitly and silently getting CPU-only performance
    /// instead would be a surprising, hard-to-notice regression. See
    /// ``BZip2ComputeStrategy/isManyCoreGPUAvailable`` to check first
    /// without risking this throw, and <doc:ADR-0012>.
    case gpuUnavailable

    public var description: String {
        switch self {
        case .notBzip2: return "input is not in bzip2 format (bad magic header)"
        case .unexpectedEndOfStream: return "unexpected end of compressed stream"
        case .badBlockHeader: return "bad block header"
        case .badMagic: return "bad magic bytes"
        case .dataError(let m): return "data integrity error: \(m)"
        case .unsupportedBlockSize: return "unsupported block size"
        case .crcMismatch(let e, let g): return String(format: "block CRC mismatch: expected %08x got %08x", e, g)
        case .combinedCRCMismatch(let e, let g): return String(format: "stream CRC mismatch: expected %08x got %08x", e, g)
        case .ioError(let m): return "I/O error: \(m)"
        case .usageError(let m): return m
        case .gpuUnavailable: return "GPU-accelerated compression (.manyCoreGPU) was requested, but no usable GPU is available on this system"
        }
    }
}

/// MSB-first bit writer, matching `bsW`/`bsPutUChar`/`bsPutUInt32`/`bsFinishWrite`.
struct BitWriter: Sendable {
    private(set) var bytes: [UInt8] = []
    private var bsBuff: UInt32 = 0
    private var bsLive: Int32 = 0

    init() {
        bytes.reserveCapacity(1 << 16)
    }

    /// Matches `bsNEEDW` + the tail of `bsW`: flush any complete bytes
    /// sitting in the top of `bsBuff`, then OR in the new value.
    @inline(__always)
    mutating func writeBits(_ n: Int32, _ v: UInt32) {
        while bsLive >= 8 {
            bytes.append(UInt8((bsBuff >> 24) & 0xff))
            bsBuff <<= 8
            bsLive -= 8
        }
        bsBuff |= (v << (32 - bsLive - n))
        bsLive += n
    }

    mutating func writeByte(_ c: UInt8) {
        writeBits(8, UInt32(c))
    }

    mutating func writeUInt32(_ u: UInt32) {
        writeBits(8, (u >> 24) & 0xff)
        writeBits(8, (u >> 16) & 0xff)
        writeBits(8, (u >> 8) & 0xff)
        writeBits(8, u & 0xff)
    }

    /// Matches `bsFinishWrite`: pad out the final partial byte with the
    /// remaining live bits (bzip2 leaves zero bits in the padding since
    /// `bsBuff` is only ever shifted, never OR'd with garbage below `bsLive`).
    mutating func finish() {
        while bsLive > 0 {
            bytes.append(UInt8((bsBuff >> 24) & 0xff))
            bsBuff <<= 8
            bsLive -= 8
        }
    }

    /// Feeds this writer's *unfinished* bit content (whole bytes plus any
    /// trailing partial byte still buffered) into `master`, continuing the
    /// bit position seamlessly -- i.e. without byte-aligning at the
    /// boundary. This lets independently-produced per-block bitstreams
    /// (e.g. built concurrently) be spliced back together exactly as if
    /// they had all been written serially into one `BitWriter`.
    func drain(into master: inout BitWriter) {
        for b in bytes { master.writeBits(8, UInt32(b)) }
        if bsLive > 0 {
            let v = bsBuff >> (32 - bsLive)
            master.writeBits(bsLive, v)
        }
    }
}

/// MSB-first bit reader, matching `GET_BITS`/`GET_UCHAR`/`GET_BIT`.
struct BitReader: Sendable {
    private let bytes: [UInt8]
    private var pos: Int = 0
    private var bsBuff: UInt32 = 0
    private var bsLive: Int32 = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { pos >= bytes.count && bsLive == 0 }
    var bytesConsumed: Int { pos }

    /// Discards any leftover sub-byte bits (always end-of-stream padding
    /// zeros written by `bsFinishWrite`). Used between concatenated bzip2
    /// streams, each of which is independently byte-aligned at its end, so
    /// the next stream's header must be read starting at the next whole
    /// byte rather than continuing mid-buffer.
    mutating func alignToByteBoundary() {
        bsLive = 0
        bsBuff = 0
    }

    /// Matches `GET_BITS(lll,vvv,nnn)`: refill until enough live bits are
    /// buffered, then peel `n` bits off the top.
    ///
    /// Refilling is batched (ADR-0010) rather than always looping one
    /// byte at a time: when enough whole bytes are known to remain (the
    /// overwhelmingly common case except right at end-of-stream), this
    /// refills in one pass with a single upfront bounds check instead of
    /// re-checking `pos < bytes.count` before every single byte. This
    /// matters because `readBits` is called on the order of once per bit
    /// of Huffman code probed during decode -- one of the hottest
    /// functions in the whole decoder. Falls back to the original
    /// byte-at-a-time loop (which still throws correctly) whenever the
    /// fast path can't prove up front that enough bytes remain.
    mutating func readBits(_ n: Int32) throws -> UInt32 {
        if bsLive < n {
            let bytesNeeded = Int((n - bsLive + 7) / 8)
            if pos + bytesNeeded <= bytes.count {
                var buff = bsBuff
                var live = bsLive
                var p = pos
                for _ in 0..<bytesNeeded {
                    buff = (buff << 8) | UInt32(bytes[p])
                    p += 1
                    live += 8
                }
                bsBuff = buff
                bsLive = live
                pos = p
            } else {
                while bsLive < n {
                    guard pos < bytes.count else { throw BZip2Error.unexpectedEndOfStream }
                    bsBuff = (bsBuff << 8) | UInt32(bytes[pos])
                    pos += 1
                    bsLive += 8
                }
            }
        }
        let v = (bsBuff >> (bsLive - n)) & ((1 << n) - 1)
        bsLive -= n
        return v
    }

    mutating func readByte() throws -> UInt8 {
        UInt8(try readBits(8))
    }

    mutating func readBit() throws -> UInt32 {
        try readBits(1)
    }

    mutating func readUInt32() throws -> UInt32 {
        let a = try readBits(8)
        let b = try readBits(8)
        let c = try readBits(8)
        let d = try readBits(8)
        return (a << 24) | (b << 16) | (c << 8) | d
    }

    /// Non-destructively inspects up to `n` bits without consuming them --
    /// unlike `readBits`, running out of input here is not an error: it
    /// just means fewer bits are available than asked for (only possible
    /// near the true end of the stream), reported via `available`. Used
    /// by `BZip2BlockDecoder`'s table-driven Huffman fast path (ADR-0010)
    /// to peek several bits at once and only actually consume however
    /// many a matched code turned out to need.
    mutating func peekBits(_ n: Int32) -> (value: UInt32, available: Int32) {
        while bsLive < n, pos < bytes.count {
            bsBuff = (bsBuff << 8) | UInt32(bytes[pos])
            pos += 1
            bsLive += 8
        }
        let available = min(n, bsLive)
        guard available > 0 else { return (0, 0) }
        let value = (bsBuff >> (bsLive - available)) & ((1 << available) - 1)
        return (value, available)
    }

    /// Consumes `n` bits already known (via `peekBits`) to be buffered.
    /// Only valid when a prior `peekBits(n)` on this reader (with no
    /// intervening consuming call) reported at least `n` bits available.
    mutating func dropBits(_ n: Int32) {
        bsLive -= n
    }

    /// True once no more whole bytes remain and any partial byte in the
    /// buffer is exhausted -- used to detect end-of-file vs. mid-stream.
    var hasMoreBytes: Bool { pos < bytes.count || bsLive >= 8 }
}
