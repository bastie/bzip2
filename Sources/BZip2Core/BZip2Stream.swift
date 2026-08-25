// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

// `Foundation` is used only for `ProcessInfo.processInfo.activeProcessorCount`
// (sizing the lane pool below, ADR-0010) -- it ships with the Swift
// toolchain itself, so this keeps to the "pure Swift, no external
// dependencies" constraint in spirit as well as in `Package.swift`, the
// same reasoning already applied to `Foundation`'s use in `bzip2.swift`.
import Foundation

/*-------------------------------------------------------------*/
/*--- Stream-level orchestration: header/footer, block       ---*/
/*--- splitting, multi-block concurrency                     ---*/
/*---                                       BZip2Stream.swift ---*/
/*-------------------------------------------------------------*/
//
// Ports the stream-level structure of `BZ2_compressBlock` /
// `BZ2_decompress` / `BZ2_bzDecompress`: the "BZh<level>" header, the
// per-block `0x314159265359` magic, the stream-trailer `0x177245385090`
// magic + combined CRC, and RLE1's `nblockMAX = 100000*level - 19`
// block-splitting budget.
//
// Concurrency (ADR-0005): RLE1 pre-processing must run serially (each
// block's boundary depends on how many raw bytes the previous block
// consumed), but everything downstream of that -- BWT, MTF/RLE2, and
// Huffman table construction/bit emission -- is a pure function of a single
// block's bytes. Once the serial RLE1 pass has produced the list of blocks,
// their entropy coding is fanned out across a `TaskGroup` and the resulting
// per-block bit buffers are spliced back together *in order* with
// `BitWriter.drain(into:)`, which preserves bit-exact output because the
// splice happens at the bit level, not the byte level.
//
// Concurrency, part 2 (ADR-0010): the fan-out below is a fixed-size pool
// of "lanes" (one `Task` per lane, not one per block) rather than one
// `Task` per block. Each lane owns a single `BWTScratch` (see `BWT.swift`)
// that it reuses across every block *it* processes, since it processes
// its assigned blocks strictly one at a time -- this turns what used to
// be one fresh set of O(block size) BWT scratch allocations *per block*
// into one set *per lane*, reused for the rest of the stream. Blocks are
// striped across lanes (`block index % laneCount`) purely so each lane's
// share of the total work is roughly even; which lane handles which block
// has no bearing on output; the result array is written back by
// `result.index` regardless of processing order, exactly as before.

public enum BZip2 {

    /// Compresses `input` into a complete, self-contained `.bz2` byte
    /// stream at the given block-size level (`1...9`, i.e. 100k...900k).
    ///
    /// - Parameter useGPU: when `true`, each block's suffix sort is
    ///   attempted on the GPU first (see ADR-0007), transparently falling
    ///   back to the CPU path per block whenever the GPU path declines.
    ///   Output is bit-identical either way -- this is purely a speedup
    ///   knob, not a behavior change.
    public static func compress(_ input: [UInt8], level: Int = 9, useGPU: Bool = false) async -> [UInt8] {
        precondition((1...9).contains(level), "bzip2 block size level must be 1...9")

        var master = BitWriter()
        master.writeByte(0x42) // 'B'
        master.writeByte(0x5a) // 'Z'
        master.writeByte(0x68) // 'h'
        master.writeByte(UInt8(0x30 + level))

        let maxBlockBytes = 100_000 * level - 19

        // --- Serial RLE1 pass: split input into blocks ---
        struct PendingBlock: Sendable {
            var bytes: [UInt8]
            var blockCRC: UInt32
            var inUse: [Bool]
        }
        // Built as a `let` (via an immediately-invoked closure), not a
        // `var` mutated in place: the lane pool below captures
        // `pendingBlocks` directly (each lane indexes into the whole
        // array, rather than each task capturing its own one-block
        // slice, as the previous one-task-per-block version did), and
        // Swift's strict concurrency checker flags a `var` captured by
        // multiple concurrently-running closures as a data-race risk even
        // when -- as here -- every capture is read-only after this point.
        // Finishing construction into a `let` before any task exists
        // proves that to the compiler directly, without needing `nonisolated(unsafe)`.
        let pendingBlocks: [PendingBlock] = {
            var blocks: [PendingBlock] = []
            var rle = RLE1Encoder(input)
            while let next = rle.nextBlock(maxBlockBytes: maxBlockBytes) {
                blocks.append(PendingBlock(bytes: next.block, blockCRC: next.blockCRC, inUse: next.inUse))
            }
            return blocks
        }()

        // --- Concurrent per-block BWT + entropy coding ---
        struct EncodedBlock: Sendable {
            let index: Int
            let writer: BitWriter
            let blockCRC: UInt32
        }

        var encoded = [EncodedBlock?](repeating: nil, count: pendingBlocks.count)
        if !pendingBlocks.isEmpty {
            // One lane per available core (never more lanes than blocks,
            // no point idling extra lanes on a small file). Each lane
            // gets its own `BWTScratch`, reused across every block striped
            // to it -- see the file-level comment above and ADR-0010.
            let laneCount = min(pendingBlocks.count, max(1, ProcessInfo.processInfo.activeProcessorCount))
            await withTaskGroup(of: [EncodedBlock].self) { group in
                for lane in 0..<laneCount {
                    group.addTask {
                        let scratch = BWTScratch()
                        var laneResults: [EncodedBlock] = []
                        var idx = lane
                        while idx < pendingBlocks.count {
                            let block = pendingBlocks[idx]
                            var w = BitWriter()
                            w.writeByte(0x31); w.writeByte(0x41); w.writeByte(0x59)
                            w.writeByte(0x26); w.writeByte(0x53); w.writeByte(0x59)
                            w.writeUInt32(block.blockCRC)
                            w.writeBits(1, 0) // randomised bit: reference encoder never sets this

                            // Both paths thread this lane's own `scratch`
                            // through to whichever code ends up doing the
                            // CPU sort: `sortedRotationsAccelerated` only
                            // actually reaches the GPU for one lane at a
                            // time (see `SuffixArrayGPU.gpuGate`,
                            // ADR-0007's revision history) -- every other
                            // concurrently-running lane takes its CPU
                            // fallback, and that fallback must reuse this
                            // lane's scratch exactly like the non-GPU path
                            // does, or ADR-0010's lane-pooled scratch reuse
                            // is silently defeated for most blocks whenever
                            // `--gpu` is passed (this was a real, measured
                            // performance regression, not just a missed
                            // optimization).
                            let ptr = useGPU
                                ? BurrowsWheelerTransform.sortedRotationsAccelerated(of: block.bytes, reusing: scratch)
                                : BurrowsWheelerTransform.sortedRotations(of: block.bytes, reusing: scratch)
                            var origPtr: Int32 = 0
                            for (i, p) in ptr.enumerated() where p == 0 { origPtr = Int32(i); break }
                            w.writeBits(24, UInt32(origPtr))

                            let mtf = BZip2BlockEncoder.generateMTFValues(ptr: ptr, block: block.bytes, inUse: block.inUse)
                            BZip2BlockEncoder.sendMTFValues(result: mtf, inUse: block.inUse, writer: &w)

                            laneResults.append(EncodedBlock(index: idx, writer: w, blockCRC: block.blockCRC))
                            idx += laneCount
                        }
                        return laneResults
                    }
                }
                for await laneResults in group {
                    for result in laneResults {
                        encoded[result.index] = result
                    }
                }
            }
        }

        var combinedCRC: UInt32 = 0
        for maybeBlock in encoded {
            guard let block = maybeBlock else { continue }
            block.writer.drain(into: &master)
            combinedCRC = BZip2CRC32.combine(combinedCRC, withBlockCRC: block.blockCRC)
        }

        master.writeByte(0x17); master.writeByte(0x72); master.writeByte(0x45)
        master.writeByte(0x38); master.writeByte(0x50); master.writeByte(0x90)
        master.writeUInt32(combinedCRC)
        master.finish()

        return master.bytes
    }

    /// Decompresses a `.bz2` byte stream. Supports the (widely relied upon)
    /// convention that multiple concatenated bzip2 streams decompress to
    /// the concatenation of their contents, exactly as the reference
    /// `bzip2`/`bunzip2` CLI behaves. Also matches the reference CLI's
    /// tolerance of trailing non-bzip2 bytes *after* at least one complete
    /// stream has been decoded: real bzip2 emits "trailing garbage after
    /// EOF ignored" to stderr and still exits successfully in that case
    /// (verified against fixtures such as `lbzip2/trash.bz2` and
    /// `lbzip2/gap.bz2` in the `bzip2-tests/` corpus -- see
    /// `CorpusTests`). A malformed *first* stream is still a hard error.
    public static func decompress(_ input: [UInt8]) throws -> [UInt8] {
        var reader = BitReader(input)
        var output: [UInt8] = []

        guard !input.isEmpty else {
            throw BZip2Error.notBzip2
        }

        var isFirstStream = true
        while true {
            reader.alignToByteBoundary()
            guard let level = try readStreamHeader(&reader, isFirstStream: isFirstStream) else { break }
            try decompressOneStream(&reader, level: level, into: &output)
            isFirstStream = false
            if !reader.hasMoreBytes { break }
        }

        return output
    }

    /// Reads "BZh<level>"; returns the parsed level.
    ///
    /// - Parameter isFirstStream: when `true`, a bad magic throws
    ///   `BZip2Error.notBzip2` (the input isn't bzip2 data at all). When
    ///   `false` (checking for a *further* concatenated stream after at
    ///   least one has already decoded successfully), a bad magic instead
    ///   returns `nil` -- the remaining bytes are treated as trailing
    ///   garbage and silently ignored, matching the reference CLI.
    private static func readStreamHeader(_ reader: inout BitReader, isFirstStream: Bool) throws -> Int? {
        guard reader.hasMoreBytes else { return nil }

        if isFirstStream {
            return try parseHeaderBytes(&reader)
        }

        // For a *further* stream after at least one has already decoded:
        // any failure here (bad magic, or too few trailing bytes to even
        // form a header) means what's left is trailing garbage, not a real
        // stream -- silently ignore it, matching the reference CLI's
        // "trailing garbage after EOF ignored" behaviour.
        return try? parseHeaderBytes(&reader)
    }

    private static func parseHeaderBytes(_ reader: inout BitReader) throws -> Int? {
        guard try reader.readByte() == 0x42 else { throw BZip2Error.notBzip2 } // 'B'
        guard try reader.readByte() == 0x5a else { throw BZip2Error.notBzip2 } // 'Z'
        guard try reader.readByte() == 0x68 else { throw BZip2Error.notBzip2 } // 'h'
        let levelByte = try reader.readByte()
        guard levelByte >= 0x31, levelByte <= 0x39 else { throw BZip2Error.unsupportedBlockSize }
        return Int(levelByte - 0x30)
    }

    private static func decompressOneStream(_ reader: inout BitReader, level blockSize100k: Int, into output: inout [UInt8]) throws {
        var combinedCRC: UInt32 = 0

        while true {
            let m0 = try reader.readByte()
            if m0 == 0x17 {
                guard try reader.readByte() == 0x72,
                      try reader.readByte() == 0x45,
                      try reader.readByte() == 0x38,
                      try reader.readByte() == 0x50,
                      try reader.readByte() == 0x90
                else { throw BZip2Error.dataError("bad stream footer") }
                let storedCombinedCRC = try reader.readUInt32()
                guard storedCombinedCRC == combinedCRC else {
                    throw BZip2Error.combinedCRCMismatch(expected: storedCombinedCRC, got: combinedCRC)
                }
                break
            }
            guard m0 == 0x31,
                  try reader.readByte() == 0x41,
                  try reader.readByte() == 0x59,
                  try reader.readByte() == 0x26,
                  try reader.readByte() == 0x53,
                  try reader.readByte() == 0x59
            else { throw BZip2Error.badBlockHeader }

            let body = try BZip2BlockDecoder.decodeBody(reader: &reader, blockSize100k: blockSize100k)
            var original = BurrowsWheelerTransform.inverse(l: body.lColumn, origPtr: body.origPtr)

            if body.randomised {
                var rnd = BZipRandomMask()
                for i in 0..<original.count {
                    rnd.advance()
                    original[i] ^= rnd.mask
                }
            }

            var blockCRC = BZip2CRC32()
            let bytes = try RLE1Encoder.decode(original, blockCRC: &blockCRC)
            let computed = blockCRC.finalized()
            guard computed == body.storedBlockCRC else {
                throw BZip2Error.crcMismatch(expectedBlock: body.storedBlockCRC, gotBlock: computed)
            }
            combinedCRC = BZip2CRC32.combine(combinedCRC, withBlockCRC: computed)
            output.append(contentsOf: bytes)
        }
    }
}
