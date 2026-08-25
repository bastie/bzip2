// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Foundation
import Testing

// Deliberately a plain `import BZip2Core`, *not* `@testable import`, unlike
// every other file in this test target. Every other suite needs
// `@testable` because it reaches into internal types (`RLE1Encoder`,
// `BurrowsWheelerTransform`, `BWTScratch`, ...). This suite exists
// specifically to exercise the public library surface added for the
// `BZip2Core` product (see `LASTENHEFT-BZip2Core.md` and <doc:ADR-0011>/
// <doc:ADR-0012>) exactly as an external Swift consumer would see it: if
// any symbol this file uses were accidentally left non-`public`, this
// file fails to *compile* (not just to pass), which `@testable` would
// silently paper over.
import BZip2Core

@Suite("BZip2Core public API surface", .serialized)
struct BZip2CoreAPITests {

    // MARK: - BZip2Level

    @Test("BZip2Level.default is level 9, matching the reference CLI's own default")
    func defaultLevelIsNine() {
        #expect(BZip2Level.default == .level9)
        #expect(BZip2Level.default.rawValue == 9)
    }

    @Test("BZip2Level's raw values are exactly 1...9, one case per reference block-size flag")
    func levelRawValuesCoverOneToNine() {
        let raw = Set(BZip2Level.allCases.map(\.rawValue))
        #expect(raw == Set(1...9))
        #expect(BZip2Level.allCases.count == 9)
    }

    @Test("every BZip2Level round-trips through its rawValue init")
    func levelRawValueRoundTrips() {
        for level in BZip2Level.allCases {
            #expect(BZip2Level(rawValue: level.rawValue) == level)
        }
    }

    // MARK: - BZip2ComputeStrategy

    @Test("BZip2ComputeStrategy has exactly the three documented cases")
    func computeStrategyHasThreeCases() {
        #expect(BZip2ComputeStrategy.allCases.count == 3)
        #expect(BZip2ComputeStrategy.allCases.contains(.singleCore))
        #expect(BZip2ComputeStrategy.allCases.contains(.multiCore))
        #expect(BZip2ComputeStrategy.allCases.contains(.manyCoreGPU))
    }

    @Test("isManyCoreGPUAvailable is a stable, pure query -- doesn't itself throw or mutate anything observable")
    func isManyCoreGPUAvailableIsStable() {
        let first = BZip2ComputeStrategy.isManyCoreGPUAvailable
        let second = BZip2ComputeStrategy.isManyCoreGPUAvailable
        #expect(first == second)
    }

    // MARK: - Data overloads: round-trip

    static func roundTrip(_ data: Data, level: BZip2Level = .default, strategy: BZip2ComputeStrategy = .multiCore) async throws {
        let compressed = try await BZip2.compress(data, level: level, strategy: strategy)
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == data)
    }

    @Test("Data overload round-trip: empty input")
    func dataRoundTripEmpty() async throws {
        try await Self.roundTrip(Data())
    }

    @Test("Data overload round-trip: short text")
    func dataRoundTripShortText() async throws {
        try await Self.roundTrip(Data("the quick brown fox jumps over the lazy dog".utf8))
    }

    @Test("Data overload round-trip: every BZip2Level")
    func dataRoundTripAllLevels() async throws {
        let sample = Data("Lorem ipsum dolor sit amet, consectetur adipiscing elit. ".utf8)
        var payload = Data()
        for _ in 0..<200 { payload.append(sample) }
        for level in BZip2Level.allCases {
            try await Self.roundTrip(payload, level: level)
        }
    }

    @Test("Data overload round-trip: pseudo-random multi-block payload")
    func dataRoundTripPseudoRandom() async throws {
        var rng = APITestsSplitMix64(seed: 0x1357_9BDF_2468_ACE0)
        var bytes = [UInt8]()
        bytes.reserveCapacity(250_000)
        for _ in 0..<250_000 { bytes.append(UInt8(truncatingIfNeeded: rng.next())) }
        try await Self.roundTrip(Data(bytes), level: .level1)
    }

    @Test("Data overload round-trip: .singleCore produces the exact same bytes as .multiCore")
    func dataRoundTripSingleCoreMatchesMultiCore() async throws {
        var rng = APITestsSplitMix64(seed: 0xFEED_FACE_0000_0001)
        var bytes = [UInt8]()
        bytes.reserveCapacity(300_000)
        for _ in 0..<300_000 { bytes.append(UInt8(truncatingIfNeeded: rng.next())) }
        let data = Data(bytes)

        let single = try await BZip2.compress(data, level: .level1, strategy: .singleCore)
        let multi = try await BZip2.compress(data, level: .level1, strategy: .multiCore)
        #expect(single == multi)
        #expect(try BZip2.decompress(single) == data)
    }

    // MARK: - Data overload vs. [UInt8] core: must agree exactly

    @Test("Data.compress produces byte-identical output to the [UInt8] core, same level/strategy")
    func dataCompressMatchesByteArrayCore() async throws {
        let bytes = Array("byte-array vs. Data overload must not diverge".utf8)
        let viaBytes = try await BZip2.compress(bytes, level: 6, strategy: .singleCore)
        let viaData = try await BZip2.compress(Data(bytes), level: .level6, strategy: .singleCore)
        #expect(Array(viaData) == viaBytes)
    }

    @Test("Data.decompress produces byte-identical output to the [UInt8] core")
    func dataDecompressMatchesByteArrayCore() async throws {
        let bytes = Array("round-trip through both API shapes must agree".utf8)
        let compressed = try await BZip2.compress(bytes, level: 9)

        let viaBytes = try BZip2.decompress(compressed)
        let viaData = try BZip2.decompress(Data(compressed))
        #expect(Array(viaData) == viaBytes)
    }

    // MARK: - Errors: BZip2Error must be public and catchable by a caller
    //   that only ever imports BZip2Core (no @testable) -- this is the
    //   whole point of ADR-0011 making the type public in the first place.

    // Written as plain `do`/`catch` + `#expect(Bool)` rather than the
    // Testing macros' `#expect(throws:...)` closure-matcher form: that
    // form's exact overload set has moved between Swift Testing releases,
    // and there is no local toolchain in the authoring environment to
    // confirm which shape the pinned Swift 6.3 toolchain accepts (see
    // <doc:ADR-0006>). `do`/`catch` plus the boolean `#expect` already
    // used throughout this file is unambiguous, stable API.

    @Test("decompressing non-bzip2 Data throws BZip2Error.notBzip2")
    func decompressGarbageThrowsNotBzip2() {
        let garbage = Data("this is not a bzip2 stream".utf8)
        do {
            _ = try BZip2.decompress(garbage)
            Issue.record("expected BZip2Error.notBzip2, but decompress(_:) did not throw")
        } catch let error as BZip2Error {
            if case .notBzip2 = error {
                // expected
            } else {
                Issue.record("expected BZip2Error.notBzip2, got \(error)")
            }
        } catch {
            Issue.record("expected BZip2Error, got a different error type: \(error)")
        }
    }

    @Test("decompressing empty Data throws BZip2Error.notBzip2")
    func decompressEmptyDataThrows() {
        do {
            _ = try BZip2.decompress(Data())
            Issue.record("expected BZip2Error.notBzip2, but decompress(_:) did not throw")
        } catch let error as BZip2Error {
            if case .notBzip2 = error {
                // expected
            } else {
                Issue.record("expected BZip2Error.notBzip2, got \(error)")
            }
        } catch {
            Issue.record("expected BZip2Error, got a different error type: \(error)")
        }
    }

    @Test("a truncated real stream throws a BZip2Error, not a crash")
    func decompressTruncatedStreamThrows() async throws {
        let full = try await BZip2.compress(Data(String(repeating: "abcdefgh", count: 5_000).utf8), level: .level1)
        let truncated = Data(full.prefix(full.count / 2))
        do {
            _ = try BZip2.decompress(truncated)
            Issue.record("expected a BZip2Error on a truncated stream, but decompress(_:) did not throw")
        } catch is BZip2Error {
            // expected
        } catch {
            Issue.record("expected BZip2Error, got a different error type: \(error)")
        }
    }

    // MARK: - .manyCoreGPU: either it round-trips and matches .multiCore,
    //   or -- when no GPU exists on this system at all -- it throws
    //   BZip2Error.gpuUnavailable up front rather than silently falling
    //   back to CPU-only speed. Exactly one of the next two tests runs on
    //   any given machine (see ADR-0012); together they cover both.

    @Test(
        "when a GPU is available: .manyCoreGPU round-trips and matches .multiCore",
        .enabled(if: BZip2ComputeStrategy.isManyCoreGPUAvailable)
    )
    func manyCoreGPUMatchesMultiCoreWhenAvailable() async throws {
        let data = Data("the quick brown fox jumps over the lazy dog, repeated. ".utf8)
        let multi = try await BZip2.compress(data, level: .level3, strategy: .multiCore)
        let gpu = try await BZip2.compress(data, level: .level3, strategy: .manyCoreGPU)
        #expect(gpu == multi)
        #expect(try BZip2.decompress(gpu) == data)
    }

    @Test(
        "when no GPU is available: .manyCoreGPU throws BZip2Error.gpuUnavailable",
        .enabled(if: !BZip2ComputeStrategy.isManyCoreGPUAvailable)
    )
    func manyCoreGPUThrowsWhenUnavailable() async {
        let data = Data("the quick brown fox jumps over the lazy dog, repeated. ".utf8)
        do {
            _ = try await BZip2.compress(data, level: .level3, strategy: .manyCoreGPU)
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
}

/// Local copy of the small deterministic PRNG also used by
/// `RoundTripTests`/`FuzzReferenceTests` (kept file-private here rather
/// than shared, since this file intentionally avoids `@testable import`
/// and therefore cannot see any internal helper those suites might
/// otherwise share across the target).
private struct APITestsSplitMix64 {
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
