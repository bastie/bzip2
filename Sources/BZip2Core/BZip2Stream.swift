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
// their entropy coding is fanned out across a `TaskGroup` (for
// `.multiCore`/`.manyCoreGPU`, see ``BZip2ComputeStrategy`` and
// <doc:ADR-0012>) and the resulting per-block bit buffers are spliced back
// together *in order* with `BitWriter.drain(into:)`, which preserves
// bit-exact output because the splice happens at the bit level, not the
// byte level.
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
//
// Concurrency, part 3 (ADR-0012): `BZip2ComputeStrategy` (replacing the
// original `useGPU: Bool` flag) picks between three shapes for the work
// above -- `.singleCore` skips the `TaskGroup`/lane pool entirely and
// walks every block serially on the calling task; `.multiCore` is the
// lane pool described above, CPU-only; `.manyCoreGPU` is the same lane
// pool with each block's suffix sort additionally attempted on the GPU
// first (ADR-0007). All three produce bit-identical output for the same
// input -- `strategy` is purely a performance knob, never a behavior
// change -- except that `.manyCoreGPU` throws up front
// (``BZip2Error/gpuUnavailable``) if no GPU exists on this system at all,
// rather than silently completing at CPU-only speed.

/// One split block of the input, ready for the encoder's per-block stage
/// (BWT + entropy coding). Produced by the serial RLE1 pass in
/// `BZip2.compress(_:level:strategy:)`.
private struct PendingBlock: Sendable {
    var bytes: [UInt8]
    var blockCRC: UInt32
    var inUse: [Bool]
}

/// One block's fully-encoded bitstream (magic + CRC + randomised-bit +
/// origPtr + entropy-coded body), tagged with its original position so
/// results computed out of order (concurrently, or via a `.manyCoreGPU`
/// block's per-block GPU/CPU split) can be spliced back in the right
/// order.
private struct EncodedBlock: Sendable {
    let index: Int
    let writer: BitWriter
    let blockCRC: UInt32
}

public enum BZip2 {

    /// Encodes one block's header + BWT + entropy-coded body. A pure
    /// function of its arguments -- reads only `block`, writes only
    /// through the given `scratch` -- so it's safe to call either
    /// sequentially (`.singleCore`) or from many concurrent `Task`s at
    /// once (`.multiCore`/`.manyCoreGPU`), each with its own `scratch`:
    /// never share one `BWTScratch` across concurrent callers (see
    /// `BWTScratch`'s own doc comment).
    private static func encodeOneBlock(_ block: PendingBlock, scratch: BWTScratch, useGPU: Bool) -> BitWriter {
        var w = BitWriter()
        w.writeByte(0x31); w.writeByte(0x41); w.writeByte(0x59)
        w.writeByte(0x26); w.writeByte(0x53); w.writeByte(0x59)
        w.writeUInt32(block.blockCRC)
        w.writeBits(1, 0) // randomised bit: reference encoder never sets this

        // Both paths thread this call's own `scratch` through to whichever
        // code ends up doing the CPU sort: `sortedRotationsAccelerated`
        // only actually reaches the GPU for one lane at a time (see
        // `SuffixArrayGPU.gpuGate`, ADR-0007's revision history) -- every
        // other concurrently-running lane takes its CPU fallback, and
        // that fallback must reuse this lane's scratch exactly like the
        // non-GPU path does, or ADR-0010's lane-pooled scratch reuse is
        // silently defeated for most blocks whenever `.manyCoreGPU` is
        // used (this was a real, measured performance regression, not
        // just a missed optimization).
        let ptr = useGPU
            ? BurrowsWheelerTransform.sortedRotationsAccelerated(of: block.bytes, reusing: scratch)
            : BurrowsWheelerTransform.sortedRotations(of: block.bytes, reusing: scratch)
        var origPtr: Int32 = 0
        for (i, p) in ptr.enumerated() where p == 0 { origPtr = Int32(i); break }
        w.writeBits(24, UInt32(origPtr))

        let mtf = BZip2BlockEncoder.generateMTFValues(ptr: ptr, block: block.bytes, inUse: block.inUse)
        BZip2BlockEncoder.sendMTFValues(result: mtf, inUse: block.inUse, writer: &w)
        return w
    }

    /// Compresses `input` into a complete, self-contained `.bz2` byte
    /// stream at the given block-size level (`1...9`, i.e. 100k...900k).
    ///
    /// - Parameters:
    ///   - level: block size, `1...9` (100k...900k), matching the
    ///     reference `-1`...`-9` flags.
    ///   - strategy: which hardware resources this call may use for the
    ///     per-block suffix sort -- see ``BZip2ComputeStrategy``. Defaults
    ///     to ``BZip2ComputeStrategy/multiCore``, matching this port's
    ///     behavior from before `strategy` existed (every level already
    ///     fanned per-block entropy coding out across a `TaskGroup`; only
    ///     the suffix sort's hardware path is new to control here). See
    ///     <doc:ADR-0012>.
    /// - Throws: ``BZip2Error/gpuUnavailable`` if `strategy` is
    ///   ``BZip2ComputeStrategy/manyCoreGPU`` and no usable GPU exists on
    ///   this system -- check ``BZip2ComputeStrategy/isManyCoreGPUAvailable``
    ///   first to avoid that risk.
    public static func compress(_ input: [UInt8], level: Int = 9, strategy: BZip2ComputeStrategy = .multiCore) async throws -> [UInt8] {
        precondition((1...9).contains(level), "bzip2 block size level must be 1...9")

        if strategy == .manyCoreGPU {
            guard BZip2ComputeStrategy.isManyCoreGPUAvailable else {
                throw BZip2Error.gpuUnavailable
            }
        }

        var master = BitWriter()
        master.writeByte(0x42) // 'B'
        master.writeByte(0x5a) // 'Z'
        master.writeByte(0x68) // 'h'
        master.writeByte(UInt8(0x30 + level))

        let maxBlockBytes = 100_000 * level - 19

        // --- Serial RLE1 pass: split input into blocks ---
        // Built as a `let` (via an immediately-invoked closure), not a
        // `var` mutated in place: the `.multiCore`/`.manyCoreGPU` lane
        // pool below captures `pendingBlocks` directly (each lane indexes
        // into the whole array, rather than each task capturing its own
        // one-block slice), and Swift's strict concurrency checker flags
        // a `var` captured by multiple concurrently-running closures as a
        // data-race risk even when -- as here -- every capture is
        // read-only after this point. Finishing construction into a `let`
        // before any task exists proves that to the compiler directly,
        // without needing `nonisolated(unsafe)`.
        let pendingBlocks: [PendingBlock] = {
            var blocks: [PendingBlock] = []
            var rle = RLE1Encoder(input)
            while let next = rle.nextBlock(maxBlockBytes: maxBlockBytes) {
                blocks.append(PendingBlock(bytes: next.block, blockCRC: next.blockCRC, inUse: next.inUse))
            }
            return blocks
        }()

        var encoded = [EncodedBlock?](repeating: nil, count: pendingBlocks.count)

        switch strategy {
        case .singleCore:
            // No `Task`/`TaskGroup` at all: one block after another, on
            // the calling task, reusing a single `BWTScratch` across the
            // whole stream -- exactly like one lane of the `.multiCore`
            // pool would across its share of the blocks (ADR-0010), just
            // with every block assigned to that one "lane" instead of
            // striping them across several.
            let scratch = BWTScratch()
            for (idx, block) in pendingBlocks.enumerated() {
                let w = encodeOneBlock(block, scratch: scratch, useGPU: false)
                encoded[idx] = EncodedBlock(index: idx, writer: w, blockCRC: block.blockCRC)
            }

        case .multiCore, .manyCoreGPU:
            // One lane per available core (never more lanes than blocks,
            // no point idling extra lanes on a small file). Each lane
            // gets its own `BWTScratch`, reused across every block
            // striped to it -- see the file-level comment above and
            // ADR-0010. `.manyCoreGPU` additionally tries the GPU path
            // per block (ADR-0007); the upfront `isManyCoreGPUAvailable`
            // guard above only rules out "no GPU at all" -- per-block/
            // per-round declines from here on are a normal, silent part
            // of this path, not an error.
            if !pendingBlocks.isEmpty {
                let useGPU = (strategy == .manyCoreGPU)
                let laneCount = min(pendingBlocks.count, max(1, ProcessInfo.processInfo.activeProcessorCount))
                await withTaskGroup(of: [EncodedBlock].self) { group in
                    for lane in 0..<laneCount {
                        group.addTask {
                            let scratch = BWTScratch()
                            var laneResults: [EncodedBlock] = []
                            var idx = lane
                            while idx < pendingBlocks.count {
                                let block = pendingBlocks[idx]
                                let w = encodeOneBlock(block, scratch: scratch, useGPU: useGPU)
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
