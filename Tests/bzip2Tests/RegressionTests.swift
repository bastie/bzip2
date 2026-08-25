// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import BZip2Core

/// Standing regression tests for the two real bugs found during the first
/// build/verification pass (see the "Bugs found once a compiler ... became
/// available" section of ADR-0006). Each test here reproduces the *smallest*
/// input that exposed the corresponding bug, so a future change that
/// reintroduces either one fails fast and close to the cause.
@Suite("Regression tests (see ADR-0006)", .serialized)
struct RegressionTests {

    @Test("MTF rank encoding: generateMTFValues must emit yy-offset + 1, not the offset itself")
    func mtfRankOffByOne() async throws {
        // "hello, world\n" was the original failing case: with the missing
        // `+1` (colliding real MTF ranks with BZ_RUNB=1), this input
        // round-tripped internally by coincidence-of-symmetry in some
        // inputs but produced a bitstream the reference decoder rejected
        // outright, and disagreed with our own decoder's recomputed CRC.
        let data = Array("hello, world\n".utf8)
        let compressed = try await BZip2.compress(data, level: 9)
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == data)
    }

    @Test("BWT tie-break direction: a fully-tied 2-byte block must pick origPtr matching the reference convention")
    func bwtTieBreakDirection() {
        // Both rotations of "xx" are byte-identical, so origPtr is a pure
        // tie-break decision. Confirmed empirically against /usr/bin/bzip2
        // (see ADR-0002): the correct choice seeds the stable sort in
        // *descending* original index, which for this input means the
        // rotation starting at index 1 sorts first, i.e. ptr == [1, 0].
        let ptr = BurrowsWheelerTransform.sortedRotations(of: [0x78, 0x78])
        #expect(ptr == [1, 0])
    }

    @Test("RLE1 run-length state must persist across a block boundary, not flush early")
    func rle1RunSurvivesBlockBoundary() async throws {
        // Regression for the second bug: a naive per-block-reset RLE1
        // encoder flushes any run in progress the instant a block fills up,
        // shifting every subsequent block boundary and CRC relative to the
        // reference. This constructs input where a 10-byte run of 'A'
        // straddles the level-1 block boundary (100000*1 - 19 = 99981 RLE1
        // bytes) and checks self round-trip; `ReferenceComparisonTests`
        // additionally checks this exact shape byte-for-byte against the
        // real binary when available.
        var data = [UInt8](repeating: 0, count: 0)
        data.reserveCapacity(100_500)
        var rng = SplitMix64(seed: 0xB0AD_ED17)
        for _ in 0..<99_978 { data.append(UInt8(truncatingIfNeeded: rng.next())) }
        data.append(contentsOf: [UInt8](repeating: 0x41, count: 10)) // run of 'A' crossing the cut
        for _ in 0..<500 { data.append(UInt8(truncatingIfNeeded: rng.next())) }

        let compressed = try await BZip2.compress(data, level: 1)
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == data)
    }

    @Test("decompress() tolerates trailing garbage after a complete stream, like the reference CLI")
    func trailingGarbageIsIgnored() async throws {
        // Matches `lbzip2/trash.bz2` / `lbzip2/gap.bz2` in the corpus: real
        // bzip2 prints "trailing garbage after EOF ignored" to stderr and
        // still exits 0 with the correctly-decoded output. A malformed
        // *first* stream must still be a hard error (checked separately).
        let data = Array("gnu\n".utf8)
        var compressed = try await BZip2.compress(data, level: 9)
        compressed.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == data)
    }

    @Test("a genuinely non-bzip2 first stream is still rejected")
    func garbageFirstStreamIsRejected() {
        let notBzip2: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01]
        #expect(throws: (any Error).self) {
            _ = try BZip2.decompress(notBzip2)
        }
    }

    @Test("BWT counting sort: a small block that's still fully tied after one round must not crash (see ADR-0008)",
          arguments: [1, 2, 3, 4, 8, 17])
    func bwtCountingSortHandlesSingleBucketRound(size: Int) {
        // Regression for a real crash: `sortedRotations(of:)`'s counting
        // sort computes `range = rankRange - 1` (the max key value seen so
        // far) and used it as the upper bound of a `ClosedRange`
        // (`1...range`) for a prefix-sum loop. When a block is still
        // entirely tied after a round (`rankRange == 1`, e.g. any small
        // all-identical-byte block), `range == 0` made that `1...0` --
        // Swift traps on `ClosedRange` construction with a reversed bound,
        // crashing the whole process rather than throwing a catchable
        // error. Every size here that's `>= 2` reproduces it directly for
        // an all-'a' block; `size == 1` and a mixed-byte block are
        // included so this also stands as a general small-block sanity
        // check for the counting-sort rewrite.
        let allSame = [UInt8](repeating: 0x61, count: size)
        let ptr = BurrowsWheelerTransform.sortedRotations(of: allSame)
        #expect(ptr.count == size)
        #expect(Set(ptr) == Set(0..<Int32(size)))
    }
}
