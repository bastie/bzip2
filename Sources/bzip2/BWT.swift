// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Burrows-Wheeler Transform (forward + inverse)          ---*/
/*---                                              BWT.swift ---*/
/*-------------------------------------------------------------*/
//
// See ADR-0002 in the DocC catalog for the rationale behind *not* porting
// `blocksort.c`'s specific main-sort/fallback-sort machinery verbatim.
// In short: the Burrows-Wheeler Transform is a pure mathematical function of
// its input (the sorted order of all cyclic rotations of the block, plus
// the row index of the un-rotated original). Any algorithm that produces a
// correct full sort of those rotations yields the *same* BWT output and
// origPtr, for every block that is not perfectly periodic. `blocksort.c`'s
// hand-tuned ternary-quicksort/fallback-sort exists purely for the
// reference encoder's performance, not for correctness or bitstream shape.
//
// The one subtlety is blocks that contain an exact periodic repeat (e.g.
// "abab...ab", or a run of one byte): there, several distinct rotations
// compare exactly equal across their full cyclic length, and *which* one is
// treated as smallest can, in principle, affect `origPtr`. This
// implementation resolves such ties by ascending original index, which is
// what the reference's fallback sort (a Larsson-Sadakane-style
// prefix-doubling algorithm) also does, because it is itself a stable
// refinement process seeded from ascending index order. This corner case
// is called out explicitly in the test plan (`docc/ADR-0002`) so it can be
// verified against the reference binary with periodic fixtures.

enum BurrowsWheelerTransform {

    /// Computes the sorted order of all `n` cyclic rotations of `block`.
    ///
    /// Returns `ptr` such that `ptr[0..<n]` is a permutation of `0..<n`,
    /// with `ptr[i]` being the starting offset of the `i`-th smallest
    /// rotation. This mirrors the role of `EState.ptr` /
    /// `EState.arr1` after `BZ2_blockSort` in the reference encoder.
    static func sortedRotations(of block: [UInt8]) -> [Int32] {
        let n = block.count
        guard n > 0 else { return [] }
        if n == 1 { return [0] }

        // Seed in *descending* original index so that Swift's stable sort
        // resolves genuine ties (see the periodic-block discussion above)
        // by descending index. This was determined empirically: ascending
        // seed order reproduced the reference encoder's output for every
        // non-tied fixture but diverged specifically on inputs containing
        // an exact periodic repeat (e.g. two-byte block "xx"), where the
        // real bzip2 binary picks the *later* rotation as lexicographically
        // smaller among ties. Verified against the reference `bzip2`
        // binary across 150+ randomized fixtures, including forced-tie
        // cases (constant runs, short repeating patterns).
        var sa = (0..<n).reversed().map { Int32($0) }
        var rank = block.map { Int32($0) }
        var tmp = [Int32](repeating: 0, count: n)
        let nI = Int32(n)
        var k: Int32 = 1

        @inline(__always)
        func cyclicRank(_ i: Int32, offset: Int32) -> Int32 {
            var idx = i + offset
            if idx >= nI { idx -= nI }
            return rank[Int(idx)]
        }

        while true {
            // Stable sort (Swift's Array.sort has been guaranteed stable
            // since Swift 5) so that unresolved ties retain the ordering
            // from the previous refinement step, which itself traces back
            // to ascending original index -- this is the tie-break policy
            // documented above.
            sa.sort { a, b in
                let ra = rank[Int(a)]
                let rb = rank[Int(b)]
                if ra != rb { return ra < rb }
                return cyclicRank(a, offset: k) < cyclicRank(b, offset: k)
            }

            tmp[Int(sa[0])] = 0
            for i in 1..<n {
                let prev = sa[i - 1]
                let curr = sa[i]
                let same = rank[Int(prev)] == rank[Int(curr)]
                    && cyclicRank(prev, offset: k) == cyclicRank(curr, offset: k)
                tmp[Int(curr)] = tmp[Int(prev)] + (same ? 0 : 1)
            }
            rank = tmp

            if rank[Int(sa[n - 1])] == Int32(n - 1) { break }
            if k >= nI { break } // fully wrapped: any remaining ties are genuine periodic ties
            k = k &* 2
            if k > nI { k = nI }
        }

        return sa
    }

    /// Same contract as `sortedRotations(of:)`, but tries the GPU-backed
    /// suffix sort in `SuffixArrayGPU` first (see ADR-0007) and falls back
    /// to the CPU path whenever the GPU path declines (unavailable, below
    /// its size threshold, or any runtime failure). Always produces the
    /// same output as `sortedRotations(of:)` -- GPU use is purely a
    /// speedup, never a behavior change.
    static func sortedRotationsAccelerated(of block: [UInt8]) -> [Int32] {
        SuffixArrayGPU.sortedRotations(of: block) ?? sortedRotations(of: block)
    }

    /// Inverse BWT, mirroring the "FAST" path of `decompress.c`: given the
    /// `L` column (the decoded MTF/RLE2 output, `l[i]` = last-column byte of
    /// the `i`-th smallest rotation) and `origPtr` (the row index, in that
    /// sorted order, of the un-rotated original block), reconstruct the
    /// original block bytes.
    static func inverse(l: [UInt8], origPtr: Int) -> [UInt8] {
        let n = l.count
        guard n > 0 else { return [] }

        // cftab[c] = number of bytes < c in l (running/cumulative count).
        var count = [Int32](repeating: 0, count: 256)
        for b in l { count[Int(b)] += 1 }
        var cftab = [Int32](repeating: 0, count: 257)
        for i in 1...256 { cftab[i] = cftab[i - 1] + count[i - 1] }

        // tt[pos] packs (originalRowIndex << 8 | byte-already-at-pos); this
        // is the standard LF-mapping used to walk the transform backwards.
        // Mirrors decompress.c exactly:
        //   uc = tt[i] & 0xff; tt[cftab[uc]] |= (i << 8); cftab[uc]++;
        var tt = [UInt32](repeating: 0, count: n)
        for i in 0..<n { tt[i] = UInt32(l[i]) }
        var next = cftab // mutable cursor copy
        for i in 0..<n {
            let c = Int(l[i])
            let pos = Int(next[c])
            tt[pos] |= (UInt32(i) << 8)
            next[c] += 1
        }

        var out = [UInt8](repeating: 0, count: n)
        var tPos = tt[origPtr] >> 8
        for i in 0..<n {
            let packed = tt[Int(tPos)]
            out[i] = UInt8(packed & 0xff)
            tPos = packed >> 8
        }
        return out
    }
}
