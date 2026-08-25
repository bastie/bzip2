// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import BZip2Core

@Suite("Round-trip: compress then decompress reproduces the input", .serialized)
struct RoundTripTests {

    static func roundTrip(_ bytes: [UInt8], level: Int = 9) async throws {
        let compressed = try await BZip2.compress(bytes, level: level)
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == bytes)
    }

    @Test("empty input")
    func empty() async throws {
        try await Self.roundTrip([])
    }

    @Test("single byte")
    func singleByte() async throws {
        try await Self.roundTrip([0x42])
    }

    @Test("short ASCII text")
    func shortText() async throws {
        try await Self.roundTrip(Array("the quick brown fox jumps over the lazy dog".utf8))
    }

    @Test("long run of a single byte (exercises RLE1 length-byte path)")
    func longRun() async throws {
        try await Self.roundTrip([UInt8](repeating: 0x61, count: 10_000))
    }

    @Test("all 256 byte values, several times")
    func allBytes() async throws {
        var bytes: [UInt8] = []
        for _ in 0..<50 {
            bytes.append(contentsOf: (0...255).map { UInt8($0) })
        }
        try await Self.roundTrip(bytes)
    }

    @Test("periodic pattern (BWT tie-break stress case, see ADR-0002)")
    func periodicPattern() async throws {
        var bytes: [UInt8] = []
        for i in 0..<20_000 {
            bytes.append(UInt8(i % 4 == 0 ? 0x61 : (i % 4 == 1 ? 0x62 : (i % 4 == 2 ? 0x61 : 0x63))))
        }
        try await Self.roundTrip(bytes)
    }

    @Test("pseudo-random bytes, multiple blocks at level 1")
    func pseudoRandomMultiBlock() async throws {
        var rng = SplitMix64(seed: 0xC0FF_EE12_3456_789A)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(250_000)
        for _ in 0..<250_000 {
            bytes.append(UInt8(truncatingIfNeeded: rng.next()))
        }
        try await Self.roundTrip(bytes, level: 1)
    }

    @Test("all block-size levels")
    func allLevels() async throws {
        let sample = Array("Lorem ipsum dolor sit amet, consectetur adipiscing elit. ".utf8)
        var bytes: [UInt8] = []
        for _ in 0..<200 { bytes.append(contentsOf: sample) }
        for level in 1...9 {
            try await Self.roundTrip(bytes, level: level)
        }
    }
}

/// Small deterministic PRNG so fuzz-style tests are reproducible without
/// pulling in any external dependency.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
