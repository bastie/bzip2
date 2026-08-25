// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import BZip2Core

/// Targeted coverage for the ADR-0010 performance pass: `BWTScratch` reuse
/// across differently-sized blocks, and `BitReader`'s non-destructive
/// peek/drop pair (which the table-driven Huffman decode fast path relies
/// on). The Huffman fast-path table itself isn't tested directly here --
/// it's exercised on every symbol decoded by the existing
/// `RoundTripTests`/`ReferenceComparisonTests`/`FuzzReferenceTests`/
/// `CorpusTests` suite, which is the intended regression net for it (see
/// ADR-0010): those tests already cover a wide range of code-length
/// distributions, including ones with codes longer than the fast table's
/// 12-bit width.
///
/// The BWT's combined-key first round (originally also part of ADR-0010)
/// was reverted after causing a test crash; see ADR-0010's revision
/// history. The two tests below that reference it by name
/// (`combinedRoundThresholdBoundary`/`combinedRoundMatchesFullPipeline`)
/// still pass -- they check the general permutation/round-trip
/// invariants of `sortedRotations(of:)`, not the reverted code path
/// specifically -- and are kept as regression coverage around the sizes
/// that path used to special-case.
@Suite("Performance pass correctness (ADR-0010)", .serialized)
struct PerformancePassTests {

    @Test("BWT sizes around the old combined first-round threshold produce valid, self-consistent results",
          arguments: [4094, 4095, 4096, 4097, 4098])
    func combinedRoundThresholdBoundary(size: Int) {
        // These sizes straddled the size threshold used by the now-
        // reverted combined-key first round (see ADR-0010's revision
        // history). `sortedRotations(of:)` no longer branches on size at
        // all, but the sizes are still a reasonable set of boundary
        // values to pin: the result must be a genuine permutation of
        // 0..<size, and it must self-consistently round-trip through
        // `inverse(l:origPtr:)`.
        var rng = SplitMix64(seed: 0x4242_0000_0000_0000 &+ UInt64(size))
        let block = (0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        let ptr = BurrowsWheelerTransform.sortedRotations(of: block)
        #expect(ptr.count == size)
        #expect(Set(ptr) == Set(0..<Int32(size)))

        let l = ptr.map { block[(Int($0) + size - 1) % size] }
        var origPtr = 0
        for (i, p) in ptr.enumerated() where p == 0 { origPtr = i; break }
        let recovered = BurrowsWheelerTransform.inverse(l: l, origPtr: origPtr)
        #expect(recovered == block)
    }

    @Test("A 50,000-byte block round-trips correctly through the full compress/decompress pipeline")
    func combinedRoundMatchesFullPipeline() async throws {
        // Exercises this size (above the old, now-reverted combined-key
        // round's threshold) through the real compress entry point
        // (BZip2Stream's lane pool + BWTScratch reuse), not just
        // BurrowsWheelerTransform in isolation.
        var rng = SplitMix64(seed: 0x9999_AAAA_BBBB_CCCC)
        let data = (0..<50_000).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        let compressed = try await BZip2.compress(data, level: 9)
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == data)
    }

    @Test("BWTScratch reuse across differently-sized blocks matches the no-reuse result")
    func scratchReuseMatchesFreshAllocation() {
        // Feeds a shrinking-then-growing sequence of block sizes through
        // one shared `BWTScratch` (mirroring how one lane in
        // `BZip2Stream`'s pool processes several differently-sized
        // blocks in sequence), and checks each result against calling
        // `sortedRotations(of:)` with no scratch at all (a fresh
        // allocation every time -- the pre-ADR-0010 behavior). Sizes
        // deliberately straddle 4096 (the old, now-reverted combined-
        // first-round threshold) in both directions to exercise growth
        // *and* shrink-then-grow of the bucket array specifically.
        let scratch = BWTScratch()
        let sizes = [10_000, 100, 8_000, 4_095, 4_096, 1, 20_000]
        for size in sizes {
            var rng = SplitMix64(seed: 0x1111_2222_3333_4444 &+ UInt64(size))
            let block = (0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            let reused = BurrowsWheelerTransform.sortedRotations(of: block, reusing: scratch)
            let fresh = BurrowsWheelerTransform.sortedRotations(of: block)
            #expect(reused == fresh, "mismatch at size \(size)")
        }
    }

    @Test("BitReader peekBits/dropBits agrees with readBits")
    func peekBitsMatchesReadBits() throws {
        var writer = BitWriter()
        let widths: [Int32] = [3, 12, 1, 20, 7, 12, 24]
        var values: [UInt32] = []
        var rng = SplitMix64(seed: 0xFEED_FACE_0000_0001)
        for w in widths {
            let v = UInt32(truncatingIfNeeded: rng.next()) & ((w >= 32) ? .max : (1 << w) - 1)
            values.append(v)
            writer.writeBits(w, v)
        }
        writer.finish()

        var viaReadBits = BitReader(writer.bytes)
        var decodedReadBits: [UInt32] = []
        for w in widths { decodedReadBits.append(try viaReadBits.readBits(w)) }

        var viaPeek = BitReader(writer.bytes)
        var decodedPeek: [UInt32] = []
        for w in widths {
            let (peeked, available) = viaPeek.peekBits(w)
            #expect(available == w)
            viaPeek.dropBits(w)
            decodedPeek.append(peeked)
        }

        #expect(decodedReadBits == values)
        #expect(decodedPeek == values)
    }

    @Test("BitReader peekBits reports fewer available bits than requested near end of stream, without throwing")
    func peekBitsNearEndOfStreamReportsShortfall() throws {
        var writer = BitWriter()
        writer.writeBits(5, 0b10101)
        writer.finish() // pads to a whole byte -- at most 8 live bits total

        var reader = BitReader(writer.bytes)
        _ = try reader.readBits(3) // consume some, leaving only a handful of bits
        let (_, available) = reader.peekBits(24) // ask for far more than remains
        #expect(available < 24)
        #expect(available >= 0)
    }
}
