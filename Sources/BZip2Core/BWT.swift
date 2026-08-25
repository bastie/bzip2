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
// implementation resolves such ties by **descending** original index --
// verified empirically against the reference binary, see the "Update"
// section of ADR-0002 for how that direction was determined (an earlier
// draft of this comment assumed ascending was correct; it is not). This
// corner case is called out explicitly in the test plan (`docc/ADR-0002`)
// so it can be verified against the reference binary with periodic
// fixtures.
//
// Performance (ADR-0008): the per-round sort is a two-pass stable counting
// sort (LSD radix sort on the (major, minor) rank pair) rather than a
// general comparison sort. This is a pure implementation swap -- it
// produces the exact same total order, tie-break included, as the
// comparison-sort version this replaced -- but drops the O(log n)
// comparator-call factor and its associated closure-dispatch overhead,
// taking the per-round cost from O(n log n) comparisons to O(n) bucket
// operations.

/// Reusable scratch storage for `BurrowsWheelerTransform.sortedRotations(of:)`
/// (see ADR-0010): a caller that processes many blocks *serially* (one
/// "lane" of `BZip2Stream`'s worker pool, for instance) can hand the same
/// `BWTScratch` instance to every call instead of letting each call
/// allocate its own `current`/`rank`/`tmp`/`scratch`/`bucket` buffers from
/// scratch. Buffers only ever grow, never shrink, to the largest block
/// seen so far -- safe because `sortedRotations(of:)` always explicitly
/// (re)initializes every element it's about to read before reading it, for
/// exactly the `n` elements of whichever block is currently being
/// processed; nothing here depends on a buffer's *previous* contents.
///
/// Not `Sendable`, and not meant to be: a single instance must only ever
/// be used by one task at a time (sequentially, across that task's own
/// blocks), never shared across concurrent tasks.
final class BWTScratch {
    fileprivate var current = ContiguousArray<Int32>()
    fileprivate var rank = ContiguousArray<Int32>()
    fileprivate var tmp = ContiguousArray<Int32>()
    fileprivate var scratch = ContiguousArray<Int32>()
    fileprivate var bucket = ContiguousArray<Int32>()

    init() {}

    fileprivate func ensureCapacity(_ n: Int, bucketCapacity: Int) {
        if current.count < n { current = ContiguousArray<Int32>(repeating: 0, count: n) }
        if rank.count < n { rank = ContiguousArray<Int32>(repeating: 0, count: n) }
        if tmp.count < n { tmp = ContiguousArray<Int32>(repeating: 0, count: n) }
        if scratch.count < n { scratch = ContiguousArray<Int32>(repeating: 0, count: n) }
        if bucket.count < bucketCapacity + 1 { bucket = ContiguousArray<Int32>(repeating: 0, count: bucketCapacity + 1) }
    }
}

enum BurrowsWheelerTransform {

    /// Computes the sorted order of all `n` cyclic rotations of `block`.
    ///
    /// Returns `ptr` such that `ptr[0..<n]` is a permutation of `0..<n`,
    /// with `ptr[i]` being the starting offset of the `i`-th smallest
    /// rotation. This mirrors the role of `EState.ptr` /
    /// `EState.arr1` after `BZ2_blockSort` in the reference encoder.
    ///
    /// - Parameter reusing: optional pre-existing scratch storage (see
    ///   `BWTScratch`) to avoid a fresh set of O(n) allocations for this
    ///   call. Passing `nil` (the default) allocates a throwaway one
    ///   internally, identical to this function's behavior before
    ///   ADR-0010 -- existing call sites are unaffected.
    static func sortedRotations(of block: [UInt8], reusing providedScratch: BWTScratch? = nil) -> [Int32] {
        let n = block.count
        guard n > 0 else { return [] }
        if n == 1 { return [0] }

        let nI = Int32(n)

        // Bucket capacity always scales with `n` (never a fixed
        // constant): `rankRange` -- and therefore each round's `maxKey`
        // -- can legitimately grow anywhere up to `n` for non-degenerate
        // (non-periodic) input, so a fixed-size bucket array smaller than
        // `n` is a real out-of-bounds risk for any block bigger than that
        // fixed size. (An earlier version of this function tried a
        // combined-key first round modeled on blocksort.c's two-byte
        // `ftab` pass, using a bucket array fixed at 65,536 regardless of
        // `n`; it was reverted after it crashed in testing and the exact
        // mechanism couldn't be confirmed without a local Swift compiler
        // -- see ADR-0010's revision history. This function now always
        // uses the general two-pass-per-round form.)
        let bucketCapacity = max(256, n)

        let scratchStorage = providedScratch ?? BWTScratch()
        scratchStorage.ensureCapacity(n, bucketCapacity: bucketCapacity)

        // Seed in *descending* original index so that a stable sort
        // resolves genuine ties (see the periodic-block discussion above)
        // by descending index. This was determined empirically: ascending
        // seed order reproduced the reference encoder's output for every
        // non-tied fixture but diverged specifically on inputs containing
        // an exact periodic repeat (e.g. two-byte block "xx"), where the
        // real bzip2 binary picks the *later* rotation as lexicographically
        // smaller among ties. Verified against the reference `bzip2`
        // binary across 150+ randomized fixtures, including forced-tie
        // cases (constant runs, short repeating patterns).
        //
        // `ContiguousArray` (rather than `[T]`) throughout: it never
        // bridges through `NSArray`/`AnyObject` machinery, so element
        // access compiles down to a flat, unmanaged buffer load/store --
        // combined with `-Ounchecked` in release builds (ADR-0008), this
        // is the difference between "Swift Array with per-access safety
        // checks" and "C array", without writing unsafe-pointer code by
        // hand.
        for i in 0..<n { scratchStorage.current[i] = Int32(n - 1 - i) }
        for i in 0..<n { scratchStorage.rank[i] = Int32(block[i]) }

        var k: Int32 = 1
        var rankRange = 256 // number of values the *current* `rank` array can take (max value + 1)

        @inline(__always)
        func cyclicRank(_ i: Int32, offset: Int32) -> Int32 {
            var idx = i + offset
            if idx >= nI { idx -= nI }
            return scratchStorage.rank[Int(idx)]
        }

        // Stable counting sort of `input`'s elements (each an original
        // block index) by `key(x)`, written into `output`. Running this
        // twice per round -- once on the minor key (`cyclicRank`), then
        // once on the major key (`rank`) -- is a textbook LSD radix-sort
        // decomposition: it reproduces *exactly* the same total order a
        // single stable comparison sort on the composite (major, minor)
        // key would, tie-break included, because a stable sort at each
        // stage preserves whatever relative order its input already had --
        // all the way back to the descending seed above. That's what
        // makes replacing the old `Array.sort` comparison sort with two
        // O(n) counting-sort passes a pure speedup with no change in
        // output; see ADR-0008.
        @inline(__always)
        func countingSortPass(
            input: ContiguousArray<Int32>,
            output: inout ContiguousArray<Int32>,
            range: Int,
            key: (Int32) -> Int32
        ) {
            // `range` is the *maximum key value*, so there are `range + 1`
            // buckets (0...range). When there's only one bucket
            // (`range == 0`, e.g. a block that's still fully tied after a
            // round), the prefix-sum loop below has nothing to accumulate
            // -- `1...range` would be `1...0`, an invalid (and, at -O0,
            // crashing) `ClosedRange`. Guard it explicitly rather than
            // relying on `range` never being 0, which it very much can be.
            for i in 0...range { scratchStorage.bucket[i] = 0 }
            // IMPORTANT: iterate exactly `0..<n`, never `input`'s own
            // `.count`. `input` is one of `scratchStorage`'s grow-only
            // buffers (see `BWTScratch`/ADR-0010): once it has grown to
            // serve a larger block, its `.count` stays at that larger
            // size for every subsequent, smaller block reusing the same
            // scratch. Only indices `0..<n` are ever (re)initialized for
            // the *current* block -- entries beyond `n` are leftover
            // data from whatever larger block was processed earlier.
            // Iterating the full array would feed those stale values
            // into `key(x)`, which can produce a bucket index far
            // outside this round's `0...range`, since `range` is sized
            // for the current (smaller) `n`, not the buffer's historical
            // maximum -- exactly the "Index out of range" crash seen
            // when a lane (or `BWTScratch` reuse test) processes a big
            // block followed by a smaller one.
            for idx in 0..<n { let x = input[idx]; scratchStorage.bucket[Int(key(x)) + 1] += 1 }
            if range >= 1 {
                for i in 1...range { scratchStorage.bucket[i] += scratchStorage.bucket[i - 1] }
            }
            for idx in 0..<n {
                let x = input[idx]
                let b = Int(key(x))
                output[Int(scratchStorage.bucket[b])] = x
                scratchStorage.bucket[b] += 1
            }
        }

        while true {
            let maxKey = rankRange - 1
            countingSortPass(input: scratchStorage.current, output: &scratchStorage.scratch, range: maxKey) { cyclicRank($0, offset: k) }
            countingSortPass(input: scratchStorage.scratch, output: &scratchStorage.current, range: maxKey) { scratchStorage.rank[Int($0)] }

            scratchStorage.tmp[Int(scratchStorage.current[0])] = 0
            for i in 1..<n {
                let prev = scratchStorage.current[i - 1]
                let curr = scratchStorage.current[i]
                let same = scratchStorage.rank[Int(prev)] == scratchStorage.rank[Int(curr)]
                    && cyclicRank(prev, offset: k) == cyclicRank(curr, offset: k)
                scratchStorage.tmp[Int(curr)] = scratchStorage.tmp[Int(prev)] + (same ? 0 : 1)
            }
            swap(&scratchStorage.rank, &scratchStorage.tmp)
            rankRange = Int(scratchStorage.rank[Int(scratchStorage.current[n - 1])]) + 1

            if rankRange == n { break }
            if k >= nI { break } // fully wrapped: any remaining ties are genuine periodic ties
            k = k &* 2
            if k > nI { k = nI }
        }

        return Array(scratchStorage.current[0..<n])
    }

    /// Same contract as `sortedRotations(of:)`, but tries the GPU-backed
    /// suffix sort in `SuffixArrayGPU` first (see ADR-0007) and falls back
    /// to the CPU path whenever the GPU path declines (unavailable, below
    /// its size threshold, `gpuGate` already held by another lane, or any
    /// runtime failure). Always produces the same output as
    /// `sortedRotations(of:)` -- GPU use is purely a speedup, never a
    /// behavior change.
    ///
    /// - Parameter reusing: forwarded to the CPU fallback exactly as
    ///   `sortedRotations(of:reusing:)` uses it (see `BWTScratch`,
    ///   ADR-0010). This matters a lot in practice: with `SuffixArrayGPU`'s
    ///   `gpuGate` (ADR-0007's revision history) allowing only one lane's
    ///   block to actually use the GPU at a time, *most* blocks in a
    ///   `strategy: .manyCoreGPU` run (formerly `useGPU: true`) take this CPU
    ///   fallback, not the GPU path. Before
    ///   this parameter existed, every one of those fallback calls used
    ///   `sortedRotations(of:)` with no scratch at all -- a fresh set of
    ///   O(block size) allocations *per block*, silently undoing
    ///   ADR-0010's lane-pooled scratch reuse specifically whenever
    ///   `--gpu` was passed. That's a real, measured regression (a
    ///   `--gpu` run ended up slower than the equivalent CPU-only run)
    ///   rather than a cosmetic one.
    static func sortedRotationsAccelerated(of block: [UInt8], reusing scratch: BWTScratch? = nil) -> [Int32] {
        SuffixArrayGPU.sortedRotations(of: block) ?? sortedRotations(of: block, reusing: scratch)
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
