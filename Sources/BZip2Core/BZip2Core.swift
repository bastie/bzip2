// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Public library surface for Swift consumers               ---*/
/*---                                       BZip2Core.swift    ---*/
/*-------------------------------------------------------------*/
//
// This file is the entry point added for the `BZip2Core` library product
// (see the Lastenheft at `LASTENHEFT-BZip2Core.md` and <doc:ADR-0011>).
// ``BZip2``'s `compress(_:level:strategy:)` and `decompress(_:)`
// overloads taking `[UInt8]` (`BZip2Stream.swift`) already were the core,
// dependency-free API; what's added here is purely for ergonomics on top
// of that core:
//
//   - ``BZip2Level``, a closed `1...9` enum instead of a bare `Int`, so an
//     out-of-range block size is a compile-time impossibility rather than
//     a `precondition` crash discovered at run time.
//   - ``BZip2ComputeStrategy`` (see <doc:ADR-0012>), a closed enum for
//     which hardware resources a call may use for the per-block suffix
//     sort -- `.singleCore`/`.multiCore`/`.manyCoreGPU` -- replacing the
//     original `useGPU: Bool` flag.
//   - `Data` overloads of `compress`/`decompress`, since most host apps
//     hold file/network payloads as `Foundation.Data`, not `[UInt8]`.
//
// This is a deliberate, intentional divergence from the original C
// library's public interface (`bzlib.h`'s `bz_stream`/
// `BZ2_bzCompressInit`/`BZ2_bzCompress`/`BZ2_bzCompressEnd` incremental
// state machine, and its `BZ2_bzBuffToBuffCompress`/`...Decompress`
// buffer-to-buffer helpers): `BZip2Core` is a whole-buffer, `async`/
// `throws`-based Swift API, not a manually-driven C state machine ported
// 1:1. See the Lastenheft for the full reasoning and the resulting scope
// (in particular: no incremental/streaming C-style API exists yet).

import Foundation

/// The block size used for compression, as bzip2's `-1` ... `-9` flags
/// express it: `.level1` is a 100 KB block, `.level9` (the reference
/// tool's default, and this type's ``default``) is 900 KB. A larger block
/// compresses better at the cost of more memory and time -- see the
/// original `bzip2(1)` manual for the trade-off. This replaces the
/// `level: Int = 9` parameter on the underlying
/// ``BZip2/compress(_:level:strategy:)`` with a closed, self-documenting
/// type; out-of-range levels simply don't compile rather than tripping a
/// run-time `precondition`.
public enum BZip2Level: Int, Sendable, CaseIterable {
    case level1 = 1
    case level2 = 2
    case level3 = 3
    case level4 = 4
    case level5 = 5
    case level6 = 6
    case level7 = 7
    case level8 = 8
    case level9 = 9

    /// `-9`, the reference `bzip2` CLI's own default.
    public static let `default`: BZip2Level = .level9
}

/// Which hardware resources ``BZip2/compress(_:level:strategy:)`` may use
/// for the per-block suffix sort (the Burrows-Wheeler Transform's
/// dominant cost) -- see <doc:ADR-0012> for the reasoning behind
/// replacing the original `useGPU: Bool` flag with this enum.
public enum BZip2ComputeStrategy: Sendable, CaseIterable, Equatable, Hashable {
    /// Every block, one after another, on the calling task -- no
    /// concurrency at all. Slowest option; useful as a baseline, on a
    /// single-core/constrained environment, or whenever deterministic
    /// single-threaded timing matters more than throughput.
    case singleCore

    /// Blocks are fanned out across a fixed-size pool of concurrent
    /// `Task`s sized to `ProcessInfo.processInfo.activeProcessorCount`
    /// (ADR-0005/ADR-0010). The suffix sort itself stays on the CPU. This
    /// is the default -- it matches this port's behavior before
    /// `BZip2ComputeStrategy` existed, since every block-size level
    /// already used this lane pool.
    case multiCore

    /// Like `.multiCore`, but each block's suffix sort is additionally
    /// attempted on the GPU first (ADR-0007), transparently falling back
    /// to that same lane's CPU path whenever the GPU path declines for
    /// one particular block (below `SuffixArrayGPU.threshold`, or its
    /// internal concurrency gate already saturated) -- that per-block
    /// fallback is a normal, silent, bit-identical part of this strategy,
    /// not an error condition.
    ///
    /// What *is* an error condition: no usable GPU existing on this
    /// system at all. Requesting `.manyCoreGPU` there throws
    /// ``BZip2Error/gpuUnavailable`` up front, before any block is
    /// processed, rather than silently completing at CPU-only speed --
    /// see ``isManyCoreGPUAvailable`` to check first without risking that
    /// throw, and <doc:ADR-0012>.
    case manyCoreGPU

    /// Whether ``manyCoreGPU`` can currently be used on this system
    /// without throwing ``BZip2Error/gpuUnavailable`` -- backed by the
    /// same one-time, memoized correctness probe `SuffixArrayGPU
    /// .isAvailable` already uses internally (no Metal device, or Metal
    /// present but failing a correctness check, both read as `false`
    /// here). Check this before choosing `.manyCoreGPU` when a silent
    /// fallback to `.multiCore` is preferable to handling the throw.
    public static var isManyCoreGPUAvailable: Bool {
        SuffixArrayGPU.isAvailable
    }
}

extension BZip2 {

    /// `Data`-based convenience over ``compress(_:level:strategy:)`` for
    /// callers already working with `Foundation.Data` (the common case in
    /// app/library code) rather than raw `[UInt8]`.
    ///
    /// - Parameters:
    ///   - input: the raw bytes to compress.
    ///   - level: block size; ``BZip2Level/default`` (900 KB / `-9`)
    ///     unless specified.
    ///   - strategy: see ``BZip2ComputeStrategy``. Defaults to
    ///     ``BZip2ComputeStrategy/multiCore``.
    /// - Returns: a complete, self-contained `.bz2` byte stream.
    /// - Throws: ``BZip2Error/gpuUnavailable`` if `strategy` is
    ///   ``BZip2ComputeStrategy/manyCoreGPU`` and no usable GPU exists on
    ///   this system.
    public static func compress(_ input: Data, level: BZip2Level = .default, strategy: BZip2ComputeStrategy = .multiCore) async throws -> Data {
        Data(try await compress([UInt8](input), level: level.rawValue, strategy: strategy))
    }

    /// `Data`-based convenience over ``decompress(_:)``.
    ///
    /// - Parameter input: a `.bz2` byte stream (one stream, or several
    ///   concatenated streams -- see ``decompress(_:)``).
    /// - Returns: the decompressed bytes.
    /// - Throws: ``BZip2Error`` if `input` is not a well-formed `.bz2`
    ///   stream.
    public static func decompress(_ input: Data) throws -> Data {
        Data(try decompress([UInt8](input)))
    }
}
