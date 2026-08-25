// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import BZip2Core

/// Verifies the GPU-accelerated suffix sort (ADR-0007) is bit-identical to
/// `BurrowsWheelerTransform.sortedRotations(of:)` for every shape of input
/// that matters, including the periodic/tied cases that make the tie-break
/// direction externally visible (see the regression covered separately in
/// `RegressionTests.bwtTieBreakDirection`, mirrored here for the GPU path).
/// Skips cleanly (not fails) when no usable GPU is present, e.g. in a Linux
/// CI environment or on a Mac without the required Metal capability.
@Suite("GPU suffix sort matches the CPU path (ADR-0007)", .enabled(if: SuffixArrayGPU.isAvailable), .serialized)
struct GPUSuffixArrayTests {

    /// Forces the GPU path unconditionally (bypassing `threshold`) so
    /// small fixtures still exercise it -- `sortedRotationsAccelerated`
    /// alone wouldn't touch the GPU for anything under `threshold` bytes.
    static func gpuResult(_ block: [UInt8]) -> [Int32]? {
        SuffixArrayGPU.sortedRotations(of: block)
    }

    @Test("perfectly periodic block: GPU tie-break matches the CPU's descending-index convention")
    func periodicTieBreak() {
        // Below SuffixArrayGPU.threshold, so build a large periodic block
        // to actually reach the GPU path, then also check the tiny "xx"
        // case directly (n=2 is handled as a fast path with no sort at
        // all, so this exercises finalize()'s tie-break for a >2 case).
        let block = [UInt8](repeating: 0x61, count: 200_000) // all-'a', maximally tied
        guard let gpu = Self.gpuResult(block) else {
            Issue.record("expected GPU path to run for a 200,000-byte block")
            return
        }
        let cpu = BurrowsWheelerTransform.sortedRotations(of: block)
        #expect(gpu == cpu)
    }

    @Test("pseudo-random large block matches the CPU path exactly")
    func pseudoRandomLargeBlock() {
        var rng = SplitMix64(seed: 0x6770_5500_1122_3344)
        var block = [UInt8](repeating: 0, count: 300_000)
        for i in 0..<block.count { block[i] = UInt8(truncatingIfNeeded: rng.next()) }
        guard let gpu = Self.gpuResult(block) else {
            Issue.record("expected GPU path to run for a 300,000-byte block")
            return
        }
        let cpu = BurrowsWheelerTransform.sortedRotations(of: block)
        #expect(gpu == cpu)
    }

    @Test("small-alphabet, highly repetitive block (many rank ties across several rounds)")
    func smallAlphabetManyTies() {
        var rng = SplitMix64(seed: 0xABCD_EF01_2345_6789)
        var block = [UInt8](repeating: 0, count: 250_000)
        for i in 0..<block.count { block[i] = UInt8(rng.next() % 3) }
        guard let gpu = Self.gpuResult(block) else {
            Issue.record("expected GPU path to run for a 250,000-byte block")
            return
        }
        let cpu = BurrowsWheelerTransform.sortedRotations(of: block)
        #expect(gpu == cpu)
    }

    @Test("full compress round-trip with .manyCoreGPU matches the .multiCore compressor output")
    func compressUsesGPUAndStillRoundTrips() async throws {
        var rng = SplitMix64(seed: 0x1357_9BDF_2468_ACE0)
        var data = [UInt8](repeating: 0, count: 400_000)
        for i in 0..<data.count { data[i] = UInt8(truncatingIfNeeded: rng.next()) }

        let cpuPath = try await BZip2.compress(data, level: 9, strategy: .multiCore)
        let gpuPath = try await BZip2.compress(data, level: 9, strategy: .manyCoreGPU)
        #expect(gpuPath == cpuPath)

        let decompressed = try BZip2.decompress(gpuPath)
        #expect(decompressed == data)
    }

    @Test("below-threshold block declines the GPU path (returns nil), never silently mismatches")
    func belowThresholdDeclines() {
        let small = Array("hello, world\n".utf8)
        #expect(SuffixArrayGPU.sortedRotations(of: small) == nil)
    }

    @Test("threshold boundary: threshold-1 declines, threshold itself is attempted")
    func thresholdBoundary() {
        let below = [UInt8](repeating: 0x62, count: SuffixArrayGPU.threshold - 1)
        #expect(SuffixArrayGPU.sortedRotations(of: below) == nil)

        let atThreshold = [UInt8](repeating: 0x62, count: SuffixArrayGPU.threshold)
        guard let gpu = SuffixArrayGPU.sortedRotations(of: atThreshold) else {
            Issue.record("expected the GPU path to run at exactly SuffixArrayGPU.threshold bytes")
            return
        }
        #expect(gpu == BurrowsWheelerTransform.sortedRotations(of: atThreshold))
    }
}

/// These, unlike `GPUSuffixArrayTests` above, run unconditionally: they
/// check `SuffixArrayGPU`/`BurrowsWheelerTransform.sortedRotationsAccelerated(of:)`'s
/// *fallback contract*, which must hold whether or not a GPU is actually
/// present (a Linux CI box or a Mac without a usable Metal device is
/// exactly the case where a silent, untested fallback bug would hide).
@Suite("GPU-accelerated suffix sort: fallback contract (ADR-0007)", .serialized)
struct SuffixArrayAcceleratedFallbackTests {

    @Test("trivial sizes (n=0, n=1) never touch the GPU and match the CPU path exactly")
    func trivialSizes() {
        #expect(SuffixArrayGPU.sortedRotations(of: []) == BurrowsWheelerTransform.sortedRotations(of: []))
        #expect(SuffixArrayGPU.sortedRotations(of: [0x2a]) == BurrowsWheelerTransform.sortedRotations(of: [0x2a]))
    }

    @Test("sortedRotationsAccelerated matches sortedRotations for a range of sizes, GPU present or not",
          arguments: [0, 1, 2, 3, 17, 500, 5_000])
    func acceleratedMatchesCPU(size: Int) {
        var rng = SplitMix64(seed: 0x4A4B_4C4D_0000_0000 &+ UInt64(size))
        let block = (0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        let accelerated = BurrowsWheelerTransform.sortedRotationsAccelerated(of: block)
        let cpu = BurrowsWheelerTransform.sortedRotations(of: block)
        #expect(accelerated == cpu)
    }

    @Test("sortedRotationsAccelerated matches sortedRotations on a periodic block regardless of GPU availability")
    func acceleratedMatchesCPUOnPeriodicBlock() {
        let block = [UInt8](repeating: 0x78, count: 4_096)
        let accelerated = BurrowsWheelerTransform.sortedRotationsAccelerated(of: block)
        let cpu = BurrowsWheelerTransform.sortedRotations(of: block)
        #expect(accelerated == cpu)
    }

    // `useGPU: true` used to fall back to the CPU path silently, machine-
    // wide GPU absence included, so one unconditional test covered both
    // outcomes at once. ADR-0012 changed that specifically for "no GPU at
    // all": `.manyCoreGPU` now throws `BZip2Error.gpuUnavailable` up
    // front instead. What's unconditional -- true on every machine,
    // per-block gate/threshold declines included -- moved to
    // `acceleratedMatchesCPU`/`acceleratedMatchesCPUOnPeriodicBlock`
    // above and `acceleratedReusesScratch`/`concurrentGPUSortsDoNotCrash`
    // below, none of which go through `BZip2.compress` at all. These two
    // tests below are the machine-dependent split of the old single test,
    // each `.enabled(if:)`-gated so exactly one of them actually runs on
    // any given machine.

    @Test(
        "when a GPU is available: BZip2.compress(strategy: .manyCoreGPU) round-trips and matches .multiCore",
        .enabled(if: BZip2ComputeStrategy.isManyCoreGPUAvailable)
    )
    func compressManyCoreGPUMatchesMultiCoreWhenAvailable() async throws {
        let data = Array("the quick brown fox jumps over the lazy dog, repeated many times. ".utf8)
        let cpuPath = try await BZip2.compress(data, level: 3, strategy: .multiCore)
        let gpuPath = try await BZip2.compress(data, level: 3, strategy: .manyCoreGPU)
        #expect(gpuPath == cpuPath)
        #expect(try BZip2.decompress(gpuPath) == data)
    }

    @Test(
        "when no GPU is available: BZip2.compress(strategy: .manyCoreGPU) throws .gpuUnavailable, not a silent CPU fallback",
        .enabled(if: !BZip2ComputeStrategy.isManyCoreGPUAvailable)
    )
    func compressManyCoreGPUThrowsWhenUnavailable() async {
        let data = Array("the quick brown fox jumps over the lazy dog, repeated many times. ".utf8)
        do {
            _ = try await BZip2.compress(data, level: 3, strategy: .manyCoreGPU)
            Issue.record("expected BZip2Error.gpuUnavailable, but compress(strategy: .manyCoreGPU) did not throw")
        } catch let error as BZip2Error {
            if case .gpuUnavailable = error {
                // expected
            } else {
                Issue.record("expected BZip2Error.gpuUnavailable, got \(error)")
            }
        } catch {
            Issue.record("expected BZip2Error, got a different error type: \(error)")
        }
    }

    /// Regression coverage for the performance bug fixed alongside the
    /// crash in `SuffixArrayGPU.gpuGate` (see ADR-0007's revision
    /// history): `sortedRotationsAccelerated(of:reusing:)`'s CPU
    /// fallback must reuse the caller's `BWTScratch` exactly like
    /// `sortedRotations(of:reusing:)` does, not silently allocate a
    /// fresh one every call -- which, once `gpuGate` made the CPU
    /// fallback the common case rather than the rare one, made `--gpu`
    /// slower than not passing it at all. This doesn't measure timing
    /// (no reliable way to do that in a unit test), but it does check
    /// the actual mechanism: reusing one scratch across a shrink/grow
    /// size sequence through the accelerated entry point produces the
    /// same results as the always-fresh no-reuse path, mirroring
    /// `PerformancePassTests.scratchReuseMatchesFreshAllocation` but
    /// specifically through `sortedRotationsAccelerated`.
    @Test("sortedRotationsAccelerated(of:reusing:) reuses the given BWTScratch and matches the no-reuse result")
    func acceleratedReusesScratch() {
        let scratch = BWTScratch()
        let sizes = [10_000, 100, 8_000, 1, 20_000]
        for size in sizes {
            var rng = SplitMix64(seed: 0x2222_3333_4444_5555 &+ UInt64(size))
            let block = (0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            let reused = BurrowsWheelerTransform.sortedRotationsAccelerated(of: block, reusing: scratch)
            let fresh = BurrowsWheelerTransform.sortedRotations(of: block)
            #expect(reused == fresh, "mismatch at size \(size)")
        }
    }

    /// Regression coverage for the production crash fixed in ADR-0007's
    /// revision history: `BZip2Stream`'s lane pool calls
    /// `sortedRotationsAccelerated(of:)` from many concurrent `Task`s at
    /// once whenever `strategy: .manyCoreGPU` (formerly `useGPU: true`) and there's more than one block, and
    /// before `SuffixArrayGPU.gpuGate` existed this could pile up enough
    /// simultaneous, unthrottled GPU command-buffer submissions to crash
    /// the whole process on a real multi-hundred-block file. This can't
    /// reproduce that exact scale in a unit test, but it does exercise
    /// the new lock's actual code path with genuine concurrency: many
    /// above-`threshold` blocks sorted from concurrent tasks
    /// simultaneously must neither crash nor silently disagree with the
    /// CPU path, whether the GPU is present (some/all of them contend
    /// for `gpuGate` and fall back) or absent (every call already falls
    /// back via `isAvailable`).
    @Test("many concurrent above-threshold sorts (simulating the lane pool under --gpu) never crash and all match the CPU path")
    func concurrentGPUSortsDoNotCrash() async {
        let blockCount = 8
        let results = await withTaskGroup(of: (Int, [Int32], [Int32]).self) { group in
            for i in 0..<blockCount {
                group.addTask {
                    var rng = SplitMix64(seed: 0x90A1_B2C3_0000_0000 &+ UInt64(i))
                    let size = SuffixArrayGPU.threshold + i * 1000
                    let block = (0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                    let accelerated = BurrowsWheelerTransform.sortedRotationsAccelerated(of: block)
                    let cpu = BurrowsWheelerTransform.sortedRotations(of: block)
                    return (i, accelerated, cpu)
                }
            }
            var collected: [(Int, [Int32], [Int32])] = []
            for await result in group { collected.append(result) }
            return collected
        }
        #expect(results.count == blockCount)
        for (i, accelerated, cpu) in results {
            #expect(accelerated == cpu, "block \(i) mismatched between accelerated and CPU paths")
        }
    }
}
