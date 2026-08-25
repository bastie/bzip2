// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import bzip2

/// Covers `BZip2CLI.parseOptions(_:)`, extracted from `run(_:)` so the flag
/// grammar (including the new `--gpu` flag, see ADR-0007) can be checked
/// without touching stdin or the filesystem. `run(_:)` itself is
/// unchanged in behavior -- this is a pure extraction -- so these tests
/// are the regression guard for that refactor as much as for `--gpu`.
@Suite("CLI argument parsing", .serialized)
struct CLIOptionsTests {

    @Test("--gpu sets useGPU, everything else keeps its default")
    func gpuFlagAlone() throws {
        let opts = try BZip2CLI.parseOptions(["--gpu"])
        #expect(opts?.useGPU == true)
        #expect(opts?.mode == .compress)
        #expect(opts?.level == 9)
    }

    @Test("useGPU defaults to false when --gpu is absent")
    func gpuFlagAbsentByDefault() throws {
        let opts = try BZip2CLI.parseOptions(["-9", "somefile"])
        #expect(opts?.useGPU == false)
    }

    @Test("--gpu combines with other long/short flags and a block-size level")
    func gpuFlagCombinedWithOthers() throws {
        let opts = try BZip2CLI.parseOptions(["-z", "-6", "--gpu", "-v", "in.txt"])
        #expect(opts?.useGPU == true)
        #expect(opts?.mode == .compress)
        #expect(opts?.level == 6)
        #expect(opts?.verbose == true)
        #expect(opts?.files == ["in.txt"])
    }

    @Test("--gpu is order-independent relative to the file list")
    func gpuFlagOrderIndependent() throws {
        let before = try BZip2CLI.parseOptions(["--gpu", "a.bz2", "b.bz2"])
        let after = try BZip2CLI.parseOptions(["a.bz2", "b.bz2", "--gpu"])
        #expect(before?.useGPU == true)
        #expect(after?.useGPU == true)
        #expect(before?.files == after?.files)
    }

    @Test("-h/--help returns nil (caller prints usage, does no work) and doesn't require --gpu handling")
    func helpFlagShortCircuits() throws {
        #expect(try BZip2CLI.parseOptions(["--help"]) == nil)
        #expect(try BZip2CLI.parseOptions(["-h", "--gpu"]) == nil)
    }

    @Test("--gpu is not a recognized combined short flag (e.g. inside \"-dkf\") -- long form only")
    func gpuIsNotACombinableShortFlag() throws {
        // "-g" alone isn't in the combined-short-flag allowlist, so this
        // must throw a usage error rather than silently setting useGPU or
        // being ignored.
        #expect(throws: CLIError.self) {
            _ = try BZip2CLI.parseOptions(["-g"])
        }
    }

    @Test("unrelated combined short flags still work unaffected by the --gpu addition")
    func combinedShortFlagsUnaffected() throws {
        let opts = try BZip2CLI.parseOptions(["-dkf"])
        #expect(opts?.mode == .decompress)
        #expect(opts?.keep == true)
        #expect(opts?.force == true)
        #expect(opts?.useGPU == false)
    }
}
