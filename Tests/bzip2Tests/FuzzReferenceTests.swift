// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import BZip2Core

/// Randomized fuzz testing against the reference `bzip2` binary, as called
/// for in the project brief and tracked as an open item in ADR-0006. Uses a
/// small deterministic PRNG (seeded, reproducible) rather than true
/// randomness so a failure can be reported with a fixed seed and
/// reproduced exactly. Skips cleanly (not fails) when no reference binary
/// is available.
@Suite("Fuzz vs. reference bzip2 binary", .enabled(if: ReferenceBinary.path != nil), .serialized)
struct FuzzReferenceTests {

    enum Shape: CustomStringConvertible, Sendable {
        case uniformRandom
        case smallAlphabet(Int)
        case repeatingPattern(length: Int)
        case constantByte
        case longRuns

        var description: String {
            switch self {
            case .uniformRandom: return "uniformRandom"
            case .smallAlphabet(let n): return "smallAlphabet(\(n))"
            case .repeatingPattern(let n): return "repeatingPattern(\(n))"
            case .constantByte: return "constantByte"
            case .longRuns: return "longRuns"
            }
        }
    }

    static func makeData(seed: UInt64, length: Int, shape: Shape) -> [UInt8] {
        var rng = SplitMix64(seed: seed)
        switch shape {
        case .uniformRandom:
            return (0..<length).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        case .smallAlphabet(let n):
            return (0..<length).map { _ in UInt8(rng.next() % UInt64(n)) }
        case .repeatingPattern(let patLen):
            let pattern = (0..<patLen).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            return (0..<length).map { pattern[$0 % pattern.count] }
        case .constantByte:
            let b = UInt8(truncatingIfNeeded: rng.next())
            return [UInt8](repeating: b, count: length)
        case .longRuns:
            var out: [UInt8] = []
            out.reserveCapacity(length)
            while out.count < length {
                let b = UInt8(truncatingIfNeeded: rng.next())
                let runLen = Int(rng.next() % 400) + 1
                out.append(contentsOf: repeatElement(b, count: min(runLen, length - out.count)))
            }
            return out
        }
    }

    static func fuzzCases() -> [(seed: UInt64, length: Int, shape: Shape, level: Int)] {
        var cases: [(UInt64, Int, Shape, Int)] = []
        let shapes: [Shape] = [.uniformRandom, .smallAlphabet(2), .smallAlphabet(4), .repeatingPattern(length: 7), .constantByte, .longRuns]
        var seed: UInt64 = 0x5EED_0000_0000_0001
        for (i, shape) in shapes.enumerated() {
            let length = [0, 1, 2, 17, 500, 12_345].randomElementDeterministic(index: i)
            let level = (i % 9) + 1
            cases.append((seed, length, shape, level))
            seed &+= 0x9E37_79B9_7F4A_7C15
        }
        return cases
    }

    @Test("random-shaped inputs compress byte-identically to the reference binary",
          arguments: FuzzReferenceTests.fuzzCases())
    func fuzzCompress(_ testCase: (seed: UInt64, length: Int, shape: Shape, level: Int)) async throws {
        let data = FuzzReferenceTests.makeData(seed: testCase.seed, length: testCase.length, shape: testCase.shape)
        let ours = try await BZip2.compress(data, level: testCase.level)
        let theirs = try ReferenceBinary.run(["-z", "-\(testCase.level)", "-c"], input: data)
        #expect(ours == theirs, "mismatch for seed=\(testCase.seed) length=\(testCase.length) shape=\(testCase.shape) level=\(testCase.level)")
    }

    @Test("multi-block random input compresses byte-identically to the reference binary")
    func fuzzMultiBlock() async throws {
        let data = FuzzReferenceTests.makeData(seed: 0xC0FF_EE00_1234_5678, length: 250_000, shape: .uniformRandom)
        let ours = try await BZip2.compress(data, level: 1)
        let theirs = try ReferenceBinary.run(["-z", "-1", "-c"], input: data)
        #expect(ours == theirs)
    }
}

private extension Array {
    /// Deterministic "pick one of these" helper so fixture generation
    /// doesn't need its own separate RNG draw.
    func randomElementDeterministic(index: Int) -> Element {
        self[index % count]
    }
}
