// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- GPU-accelerated cyclic suffix sort for the BWT         ---*/
/*---                                     SuffixArrayGPU.swift ---*/
/*-------------------------------------------------------------*/
//
// See ADR-0007. This is an optional, opt-in accelerator for
// `BurrowsWheelerTransform.sortedRotations(of:)` (ADR-0002): the same
// cyclic prefix-doubling algorithm, structured so the one O(n log n)
// operation per round -- sorting `n` keys -- is offloaded to
// `MPSGraph.argSort` on the GPU instead of `Array.sort` on the CPU.
//
// Bit-exactness is by construction, not by testing alone:
//
//  1. Each round's new ranks depend only on whether a key differs from its
//     neighbour in *sorted* order -- never on the relative order *within*
//     a group of equal keys. An unstable GPU sort therefore evolves ranks
//     identically to the CPU's stable sort, round for round.
//  2. The packed key `rank[i] << 32 | rank[(i + gap) mod n]` is an
//     injective encoding of the pair `(rank[i], rank[i+gap])` because both
//     components are < n <= Int32.max: comparing the Int64 keys is exactly
//     comparing the pairs lexicographically, with no floating-point
//     rounding anywhere in the comparison.
//  3. The one place a tie-break direction is externally visible -- a
//     perfectly periodic block, where distinct rotations compare equal
//     across their *entire* cyclic length and never separate into
//     different ranks -- is resolved explicitly in `finalize(rank:)`,
//     independent of whatever internal order the GPU happened to produce.
//     It resolves ties by *descending* original index, matching
//     `BurrowsWheelerTransform.sortedRotations`'s empirically-verified
//     tie-break (see ADR-0002) -- this is the one deliberate change from
//     the ascending-index convention used by the general-purpose GPU
//     suffix-array pattern this file is adapted from; it is BWT-specific,
//     not a correction to that pattern.
//
// Availability: `MPSGraph.argSort` has existed since macOS 13, but whether
// it handles the full Int64 range correctly (as opposed to, say, an
// internal Float32 path that would silently lose precision above 2^24) is
// not documented. `isAvailable` runs a one-time correctness probe with a
// key set specifically chosen to expose that failure mode before any real
// block is ever sorted on the GPU. If the probe fails, or there is no
// Metal device, or the block is smaller than `SuffixArrayGPU.threshold`,
// callers transparently fall back to the CPU path: GPU use is purely a
// speedup, never a change in output.

#if canImport(MetalPerformanceShadersGraph)
import Dispatch // DispatchSemaphore, for `gpuGate` below
import Foundation // autoreleasepool
import Metal
import MetalPerformanceShadersGraph

enum SuffixArrayGPU {

    /// Below this block size, GPU dispatch overhead (command buffer
    /// setup, PCIe/UMA round trips) is very likely to lose to the CPU
    /// path outright: bzip2 blocks top out at 900,000 bytes (level 9),
    /// far smaller than the "large text index" case this pattern was
    /// originally written for, so the crossover point is conservative on
    /// purpose. Tune empirically per ADR-0007 if profiling suggests
    /// otherwise.
    static let threshold = 1 << 17 // 131,072 bytes ≈ level 2's max block

    private static let device = MTLCreateSystemDefaultDevice()

    /// Bounds, rather than fully serializes, concurrent access to the GPU
    /// path across `BZip2Stream`'s lane pool (ADR-0010). The original
    /// (pre-ADR-0007-revision) shape let every lane call into
    /// `SuffixArrayGPU` at once with **no** throttling at all -- fast
    /// when it worked, but on a real multi-hundred-block file (e.g.
    /// `enwik9` at level 9) that meant one command buffer per lane per
    /// round, all in flight simultaneously, which exhausted the GPU's
    /// command-buffer/memory budget (`Insufficient Memory
    /// (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)`) and
    /// crashed the whole process with an unrecoverable Objective-C
    /// assertion (`MPSNDArray initWithDevice:... device may not be nil`)
    /// that Swift cannot catch or fall back from.
    ///
    /// A hard single-slot lock (this file's first fix for that crash)
    /// does stop the crash, but it was measurably *slower* than not
    /// using `--gpu` at all: it collapses all GPU work to one block at a
    /// time, so the lane holding it can't overlap its own dispatch
    /// latency against any other lane's GPU work, and every other lane
    /// is fully CPU-bound in the meantime anyway. A small *bounded*
    /// concurrency limit is the middle ground: enough simultaneous
    /// command-buffer streams to overlap dispatch/compute the way the
    /// original unbounded version did, capped low enough that the GPU's
    /// command-buffer/memory budget is never actually threatened.
    ///
    /// `gpuConcurrencyLimit` is a starting point, not a measured optimum
    /// -- there is still no local Metal hardware available to profile
    /// this against. If crashes return at this limit, lower it; if
    /// there's GPU headroom to spare, raise it. `DispatchSemaphore.wait
    /// (timeout: .now())` (a non-blocking "try-acquire") preserves the
    /// same fallback contract the single-lock version had: a lane that
    /// can't immediately get a slot falls straight back to the CPU path
    /// for that one block (already fast -- see ADR-0008) rather than
    /// blocking and serializing the lane pool behind GPU throughput.
    /// Output is unaffected either way (GPU vs. CPU is decided per
    /// block, and both are bit-identical by construction).
    private static let gpuConcurrencyLimit = 6
    private static let gpuGate = DispatchSemaphore(value: gpuConcurrencyLimit)

    /// One-time correctness probe, memoized. Verifies argSort orders keys
    /// with meaningful bits above position 31 correctly, which a naive or
    /// precision-losing implementation could get wrong while still
    /// "working" on small/low-valued test inputs.
    static let isAvailable: Bool = {
        guard let device else { return false }
        // Two keys that only differ above bit 31: if argSort silently
        // truncates to 32 bits or routes through a lossy float path, this
        // pair sorts the wrong way.
        let probe: [Int64] = [
            (Int64(2) << 32) | 0,
            (Int64(1) << 32) | 0xFFFF_FFFF,
        ]
        let expected: [Int32] = [1, 0] // key[1] < key[0]
        guard let result = gpuArgSort(probe, device: device) else { return false }
        return result == expected
    }()

    /// Sorts `n` `Int64` keys ascending on the GPU, returning the
    /// permutation `sa` such that `keys[sa[0]] <= keys[sa[1]] <= ...`.
    /// Returns `nil` on any failure (no device, graph construction/
    /// execution error, unexpected output shape) so callers can fall back
    /// to the CPU path without crashing.
    ///
    /// A fresh `MPSGraph` is built *inside* this call, one per round,
    /// rather than being passed in and reused across an entire block's
    /// ~20 prefix-doubling rounds (the earlier shape): reusing one graph
    /// meant every round permanently added a new placeholder+argSort
    /// node to it that was never released until the whole block
    /// finished, so a single block's graph grew for its entire
    /// lifetime. Building fresh per call bounds each graph's lifetime,
    /// and its retained resources, to a single round.
    ///
    /// The whole body runs inside an explicit `autoreleasepool`: this is
    /// a command-line executable with no run loop to drain the
    /// top-level autorelease pool between iterations, and this call runs
    /// inside a tight loop (per round, per block, across every block in
    /// the stream) that creates several Objective-C-bridged objects
    /// (`MPSGraph`, `MPSGraphTensorData`, the `MTLBuffer`, the implicit
    /// command queue/buffer `graph.run` creates). Without draining those
    /// promptly, they accumulate for the entire process lifetime instead
    /// of per round -- consistent with what was observed in practice on
    /// a large multi-thousand-round real file: a growing wave of
    /// "command buffer exited with error status" / "Insufficient
    /// Memory" failures (preceded by repeated "Context leak detected,
    /// CoreAnalytics returned false", macOS's own diagnostic for
    /// exactly this kind of undrained-autorelease-pool growth) that
    /// eventually crashed with an unrecoverable Objective-C assertion.
    /// Draining after every single round keeps steady-state memory
    /// bounded regardless of how many blocks or rounds the whole run
    /// contains.
    private static func gpuArgSort(_ keys: [Int64], device: MTLDevice) -> [Int32]? {
        let n = keys.count
        guard n > 0 else { return [] }

        return autoreleasepool { () -> [Int32]? in
            let graph = MPSGraph()
            let shape: [NSNumber] = [NSNumber(value: n)]
            let placeholder = graph.placeholder(shape: shape, dataType: .int64, name: nil)
            let sorted = graph.argSort(placeholder, axis: 0, name: nil)

            guard let buffer = device.makeBuffer(
                bytes: keys,
                length: n * MemoryLayout<Int64>.stride,
                options: .storageModeShared
            ) else { return nil }

            let descriptor = MPSGraphTensorData(buffer, shape: shape, dataType: .int64)
            let feeds: [MPSGraphTensor: MPSGraphTensorData] = [placeholder: descriptor]

            let results = graph.run(feeds: feeds, targetTensors: [sorted], targetOperations: nil)
            guard let outData = results[sorted] else { return nil }

            var out = [Int32](repeating: 0, count: n)
            // argSort's output dtype tracks the input rank range; for n
            // well under Int32.max it is int32.
            out.withUnsafeMutableBytes { raw in
                outData.mpsndarray().readBytes(raw.baseAddress!, strideBytes: nil)
            }
            return out
        }
    }

    /// Computes the sorted order of all `n` cyclic rotations of `block`,
    /// using the GPU for the per-round sort. Returns `nil` if GPU
    /// acceleration isn't usable (falls back to
    /// `BurrowsWheelerTransform.sortedRotations` in that case) -- never
    /// returns a different answer than the CPU path would for the same
    /// input.
    static func sortedRotations(of block: [UInt8]) -> [Int32]? {
        // Trivial sizes have exactly one valid answer regardless of GPU
        // availability -- resolve them without touching Metal at all, so
        // callers (and tests) get a correct, deterministic result even
        // when there is no usable device.
        let n = block.count
        guard n > 1 else { return n == 1 ? [0] : [] }
        guard n >= threshold else { return nil }
        guard isAvailable, let device else { return nil }

        // See `gpuGate`'s doc comment: at most `gpuConcurrencyLimit`
        // blocks' GPU sorts run at a time, system-wide. If every slot is
        // taken, decline immediately (falling back to the CPU path for
        // this block) rather than blocking and serializing the lane
        // pool behind the GPU.
        guard gpuGate.wait(timeout: .now()) == .success else { return nil }
        defer { gpuGate.signal() }

        // Dense-rank the initial alphabet (monotonic relabeling of the
        // used byte values to 0..<distinctCount): this doesn't change the
        // order induced by comparing ranks, it's a pure optimization that
        // mirrors the reference GPU pattern's initial step.
        var present = [Bool](repeating: false, count: 256)
        for b in block { present[Int(b)] = true }
        var denseOf = [Int32](repeating: 0, count: 256)
        var next: Int32 = 0
        for v in 0..<256 where present[v] {
            denseOf[v] = next
            next += 1
        }

        var rank = block.map { denseOf[Int($0)] }
        let nI = Int32(n)
        var gap: Int32 = 1

        while true {
            var keys = [Int64](repeating: 0, count: n)
            let split = n - Int(gap)
            for i in 0..<split {
                keys[i] = (Int64(rank[i]) << 32) | Int64(rank[i + Int(gap)])
            }
            for i in split..<n {
                keys[i] = (Int64(rank[i]) << 32) | Int64(rank[i + Int(gap) - n])
            }

            guard let sa32 = gpuArgSort(keys, device: device) else { return nil }

            @inline(__always)
            func cyclicRank(_ i: Int32, offset: Int32) -> Int32 {
                var idx = i + offset
                if idx >= nI { idx -= nI }
                return rank[Int(idx)]
            }

            var newRank = [Int32](repeating: 0, count: n)
            newRank[Int(sa32[0])] = 0
            var distinct: Int32 = 0
            for i in 1..<n {
                let prev = sa32[i - 1]
                let curr = sa32[i]
                let same = rank[Int(prev)] == rank[Int(curr)]
                    && cyclicRank(prev, offset: gap) == cyclicRank(curr, offset: gap)
                if !same { distinct += 1 }
                newRank[Int(curr)] = distinct
            }
            rank = newRank

            if rank[Int(sa32[n - 1])] == Int32(n - 1) {
                return finalize(rank: rank, numDistinct: n, n: n)
            }
            if gap >= nI {
                return finalize(rank: rank, numDistinct: Int(rank[Int(sa32[n - 1])]) + 1, n: n)
            }
            gap = gap &* 2
            if gap > nI { gap = nI }
        }
    }

    /// Materializes the final `sa` array from a (possibly not fully
    /// distinct) final rank array. Residual ties -- only possible for
    /// perfectly periodic blocks -- are broken by *descending* original
    /// index, matching `BurrowsWheelerTransform.sortedRotations`. See the
    /// file-level doc comment, point 3.
    private static func finalize(rank: [Int32], numDistinct: Int, n: Int) -> [Int32] {
        if numDistinct == n {
            var sa = [Int32](repeating: 0, count: n)
            for i in 0..<n { sa[Int(rank[i])] = Int32(i) }
            return sa
        }

        var bucketStart = [Int](repeating: 0, count: numDistinct)
        for i in 0..<n { bucketStart[Int(rank[i])] += 1 }
        var sum = 0
        for k in 0..<numDistinct {
            let count = bucketStart[k]
            bucketStart[k] = sum
            sum += count
        }

        var sa = [Int32](repeating: 0, count: n)
        var i = n - 1
        while i >= 0 {
            let k = Int(rank[i])
            sa[bucketStart[k]] = Int32(i)
            bucketStart[k] += 1
            i -= 1
        }
        return sa
    }
}
#else
/// Non-Apple-platform stub: GPU acceleration is unavailable, every caller
/// falls back to `BurrowsWheelerTransform.sortedRotations` (the CPU path
/// is always correct and always available -- see ADR-0007).
enum SuffixArrayGPU {
    static let threshold = 1 << 17
    static let isAvailable = false
    static func sortedRotations(of block: [UInt8]) -> [Int32]? { nil }
}
#endif
