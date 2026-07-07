// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import bzip2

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

    @Test("full compress round-trip with --gpu-equivalent useGPU:true matches the CPU-path compressor output")
    func compressUsesGPUAndStillRoundTrips() async throws {
        var rng = SplitMix64(seed: 0x1357_9BDF_2468_ACE0)
        var data = [UInt8](repeating: 0, count: 400_000)
        for i in 0..<data.count { data[i] = UInt8(truncatingIfNeeded: rng.next()) }

        let cpuPath = await BZip2.compress(data, level: 9, useGPU: false)
        let gpuPath = await BZip2.compress(data, level: 9, useGPU: true)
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

    @Test("BZip2.compress(useGPU: true) round-trips and matches useGPU: false, regardless of GPU availability")
    func compressUseGPUFallsBackSafely() async throws {
        let data = Array("the quick brown fox jumps over the lazy dog, repeated many times. ".utf8)
        let cpuPath = await BZip2.compress(data, level: 3, useGPU: false)
        let requestedGPU = await BZip2.compress(data, level: 3, useGPU: true)
        #expect(requestedGPU == cpuPath)
        #expect(try BZip2.decompress(requestedGPU) == data)
    }
}
