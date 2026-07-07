// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Stage-1 run-length encoding (pre-BWT)                  ---*/
/*---                                              RLE1.swift ---*/
/*-------------------------------------------------------------*/
//
// Ports `ADD_CHAR_TO_BLOCK` / `add_pair_to_block` (encode side, bzlib.c) and
// `unRLE_obuf_to_output_FAST` (decode side, bzlib.c). This is the "obligatory"
// run-length pass bzip2 always performs *before* the BWT: runs of 1-3 equal
// bytes are passed through unchanged; a run of exactly 4 is followed by a
// length byte in `0...251` giving the extra repeat count (so the longest
// encodable run is 4 + 251 = 255 bytes), after which the run always breaks
// even if the source run continues (so a 400-byte run of 'x' becomes
// "xxxx"+251 followed immediately by a fresh run "xxxx"+... etc).

/// Stateful, cross-block RLE1 encoder.
///
/// This is *not* just a per-block function: the reference encoder's
/// run-in-progress state (`state_in_ch`/`state_in_len`) is reset only once,
/// at stream start (`init_RL`, called from `BZ2_bzCompressInit`) -- it is
/// deliberately **not** reset when a block is cut because it hit
/// `nblockMAX`. Looking at `handle_compress` in bzlib.c:
///
/// ```c
/// if (s->mode != BZ_M_RUNNING && s->avail_in_expect == 0) {
///    flush_RL(s);                                   // only on true finish
///    BZ2_compressBlock(s, ...);
/// } else if (s->nblock >= s->nblockMAX) {
///    BZ2_compressBlock(s, False);                    // NOT preceded by flush_RL
/// }
/// ```
///
/// So when a block boundary is hit mid-run, the pending run is carried
/// forward untouched into the next block, and is only ever flushed (a) when
/// a differing byte arrives, wherever that happens to land, or (b) at the
/// very end of the whole input. Concretely: if byte 99,981 of the stream is
/// the third 'x' in a run of four, that run's fourth 'x' and its
/// RLE1 length byte become the *first two bytes* of the *next* block, and
/// their CRC contribution counts toward the next block's `blockCRC`, not
/// the block that was just closed off. A naive "flush at every block cut"
/// implementation (this module's first draft) shifts every subsequent
/// block boundary by however many bytes the flush spuriously emitted early
/// -- it round-trips fine against its own decoder, but does not match the
/// reference's block boundaries or CRCs byte-for-byte.
struct RLE1Encoder {
    private let input: [UInt8]
    private var pos: Int = 0
    private var stateChar: Int32 = 256 // 256 == "no run in progress" (state_in_ch)
    private var stateLen: Int32 = 0

    init(_ input: [UInt8]) {
        self.input = input
    }

    /// True once every input byte has been consumed *and* any run in
    /// progress has been flushed (i.e. there is truly nothing left to
    /// encode into a further block).
    var isFinished: Bool { pos >= input.count && stateChar >= 256 }

    /// Produces the next block's worth of RLE1-encoded bytes.
    ///
    /// - Parameter maxBlockBytes: mirrors `nblockMAX = 100000*blockSize100k
    ///   - 19`. Encoding stops once the block reaches this many bytes,
    ///   *without* flushing a run still in progress (see type-level docs).
    /// - Returns: `nil` if `isFinished` was already true; otherwise a block
    ///   with its own freshly-accumulated CRC and symbol-usage table
    ///   (matching `prepare_new_block` resetting `blockCRC`/`inUse` per
    ///   block), plus whether this was the final block (all input consumed
    ///   and any trailing run flushed into it).
    mutating func nextBlock(maxBlockBytes: Int) -> (block: [UInt8], blockCRC: UInt32, inUse: [Bool], isLast: Bool)? {
        if isFinished { return nil }

        var block: [UInt8] = []
        block.reserveCapacity(maxBlockBytes)
        var crc = BZip2CRC32()
        var inUse = [Bool](repeating: false, count: 256)

        func flushPair() {
            guard stateChar < 256 else { return }
            let ch = UInt8(stateChar)
            for _ in 0..<stateLen { crc.update(ch) }
            inUse[Int(stateChar)] = true
            switch stateLen {
            case 1:
                block.append(ch)
            case 2:
                block.append(ch); block.append(ch)
            case 3:
                block.append(ch); block.append(ch); block.append(ch)
            default:
                inUse[Int(stateLen - 4)] = true
                block.append(ch); block.append(ch); block.append(ch); block.append(ch)
                block.append(UInt8(stateLen - 4))
            }
        }

        let n = input.count
        while pos < n {
            if block.count >= maxBlockBytes {
                // Block is full: stop *without* flushing a run in progress --
                // it carries over to the next block untouched.
                return (block, crc.finalized(), inUse, false)
            }
            let c = UInt32(input[pos])

            if c != UInt32(stateChar) && stateLen == 1 {
                // fast track: single-byte run broken by a different byte
                let ch = UInt8(stateChar)
                crc.update(ch)
                inUse[Int(stateChar)] = true
                block.append(ch)
                stateChar = Int32(c)
            } else if c != UInt32(stateChar) || stateLen == 255 {
                flushPair()
                stateChar = Int32(c)
                stateLen = 1
            } else {
                stateLen += 1
            }
            pos += 1
        }

        // All input consumed: this is the final block, so flush any
        // trailing run (matches `flush_RL` at true stream end).
        flushPair()
        stateChar = 256
        stateLen = 0
        return (block, crc.finalized(), inUse, true)
    }

    /// Undoes RLE1 on the inverse-BWT output ("FAST" path of
    /// `unRLE_obuf_to_output_FAST`), simultaneously recomputing the block
    /// CRC so it can be checked against the stored value.
    static func decode(_ l: [UInt8], blockCRC: inout BZip2CRC32) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(l.count)
        var i = 0
        let n = l.count
        while i < n {
            let k0 = l[i]
            i += 1
            var runLen = 1
            let b = k0
            // Read up to 3 more of the same byte (positions 2,3,4 of the run).
            while runLen < 4 && i < n && l[i] == b {
                runLen += 1
                i += 1
            }
            for _ in 0..<runLen { blockCRC.update(b) }
            out.append(contentsOf: repeatElement(b, count: runLen))

            if runLen == 4 {
                guard i < n else {
                    throw BZip2Error.dataError("truncated RLE1 run-length byte")
                }
                let extra = Int(l[i])
                i += 1
                if extra > 0 {
                    blockCRC.update(repeatElement(b, count: extra))
                    out.append(contentsOf: repeatElement(b, count: extra))
                }
            }
        }
        return out
    }
}
