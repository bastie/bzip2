// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
import BZip2Core
@testable import bzip2

/// Covers `BZip2CLI.parseOptions(_:)`, extracted from `run(_:)` so the flag
/// grammar (`--gpu`/`--single-core`/`--multi-core`, mapping to
/// `BZip2ComputeStrategy`, see ADR-0007/ADR-0012) can be checked without
/// touching stdin or the filesystem. `run(_:)` itself is unchanged in
/// behavior -- this is a pure extraction -- so these tests are the
/// regression guard for that refactor as much as for the strategy flags.
@Suite("CLI argument parsing", .serialized)
struct CLIOptionsTests {

    @Test("no strategy flag: opts.strategy defaults to .multiCore, everything else keeps its default")
    func strategyDefaultsToMultiCore() throws {
        let opts = try BZip2CLI.parseOptions([])
        #expect(opts?.strategy == .multiCore)
        #expect(opts?.mode == .compress)
        #expect(opts?.level == 9)
    }

    @Test("--gpu sets strategy to .manyCoreGPU")
    func gpuFlagAlone() throws {
        let opts = try BZip2CLI.parseOptions(["--gpu"])
        #expect(opts?.strategy == .manyCoreGPU)
        #expect(opts?.mode == .compress)
        #expect(opts?.level == 9)
    }

    @Test("--single-core sets strategy to .singleCore")
    func singleCoreFlagAlone() throws {
        let opts = try BZip2CLI.parseOptions(["--single-core"])
        #expect(opts?.strategy == .singleCore)
    }

    @Test("--multi-core sets strategy to .multiCore (explicit, same as the default)")
    func multiCoreFlagAlone() throws {
        let opts = try BZip2CLI.parseOptions(["--multi-core"])
        #expect(opts?.strategy == .multiCore)
    }

    @Test("later strategy flag wins when more than one is passed")
    func laterStrategyFlagWins() throws {
        let opts = try BZip2CLI.parseOptions(["--gpu", "--single-core"])
        #expect(opts?.strategy == .singleCore)
    }

    @Test("--gpu combines with other long/short flags and a block-size level")
    func gpuFlagCombinedWithOthers() throws {
        let opts = try BZip2CLI.parseOptions(["-z", "-6", "--gpu", "-v", "in.txt"])
        #expect(opts?.strategy == .manyCoreGPU)
        #expect(opts?.mode == .compress)
        #expect(opts?.level == 6)
        #expect(opts?.verbose == true)
        #expect(opts?.files == ["in.txt"])
    }

    @Test("--gpu is order-independent relative to the file list")
    func gpuFlagOrderIndependent() throws {
        let before = try BZip2CLI.parseOptions(["--gpu", "a.bz2", "b.bz2"])
        let after = try BZip2CLI.parseOptions(["a.bz2", "b.bz2", "--gpu"])
        #expect(before?.strategy == .manyCoreGPU)
        #expect(after?.strategy == .manyCoreGPU)
        #expect(before?.files == after?.files)
    }

    @Test("-h/--help returns nil (caller prints usage, does no work) and doesn't require strategy handling")
    func helpFlagShortCircuits() throws {
        #expect(try BZip2CLI.parseOptions(["--help"]) == nil)
        #expect(try BZip2CLI.parseOptions(["-h", "--gpu"]) == nil)
    }

    @Test("--gpu/--single-core/--multi-core are not recognized combined short flags (e.g. inside \"-dkf\") -- long form only")
    func strategyFlagsAreNotCombinableShortFlags() throws {
        // "-g" alone isn't in the combined-short-flag allowlist, so this
        // must throw a usage error rather than silently setting a
        // strategy or being ignored.
        #expect(throws: CLIError.self) {
            _ = try BZip2CLI.parseOptions(["-g"])
        }
    }

    @Test("unrelated combined short flags still work unaffected by the strategy flags")
    func combinedShortFlagsUnaffected() throws {
        let opts = try BZip2CLI.parseOptions(["-dkf"])
        #expect(opts?.mode == .decompress)
        #expect(opts?.keep == true)
        #expect(opts?.force == true)
        #expect(opts?.strategy == .multiCore)
    }
}
