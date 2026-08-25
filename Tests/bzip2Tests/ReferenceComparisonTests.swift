// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Foundation
import Testing
@testable import BZip2Core

/// Cross-checks against the system `bzip2`/`bunzip2` binaries when present
/// (e.g. `/usr/bin/bzip2` on macOS and most Linux distributions). These
/// tests are the closest thing to the "file-by-file binary comparison"
/// validation strategy called for in the project brief; they're written to
/// skip cleanly (not fail) when no reference binary is available, since CI
/// environments vary.
@Suite("Reference bzip2 binary comparison", .enabled(if: ReferenceBinary.path != nil), .serialized)
struct ReferenceComparisonTests {

    @Test("our compressed output is byte-identical to the reference bzip2 binary", arguments: [
        Array("hello, world\n".utf8),
        Array(repeating: UInt8(0x78), count: 5000),
        Array(repeating: [UInt8]("the quick brown fox jumps over the lazy dog. ".utf8), count: 100).flatMap { $0 },
        [UInt8](),
    ])
    func compressMatchesReference(_ bytes: [UInt8]) async throws {
        let ours = try await BZip2.compress(bytes, level: 9)
        let theirs = try ReferenceBinary.run(["-z", "-9", "-c"], input: bytes)
        #expect(ours == theirs)
    }

    @Test("our decompressor reads files produced by the reference bzip2 binary")
    func decompressReferenceOutput() async throws {
        let original = Array("round trip through the real bzip2 binary\n".utf8)
        let compressed = try ReferenceBinary.run(["-z", "-9", "-c"], input: original)
        let decompressed = try BZip2.decompress(compressed)
        #expect(decompressed == original)
    }

    @Test("the reference decompressor reads files produced by us")
    func referenceDecompressesOurOutput() async throws {
        let original = Array("round trip the other way\n".utf8)
        let compressed = try await BZip2.compress(original, level: 9)
        let decompressed = try ReferenceBinary.run(["-d", "-c"], input: compressed)
        #expect(decompressed == original)
    }
}

enum ReferenceBinary {
    static let path: String? = {
        for candidate in ["/usr/bin/bzip2", "/opt/homebrew/bin/bzip2", "/usr/local/bin/bzip2"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }()

    /// Runs the reference binary with `input` piped to stdin, returning
    /// stdout.
    ///
    /// This must write stdin and read stdout *concurrently*, not
    /// sequentially: OS pipes have a small fixed buffer (commonly 64 KB).
    /// For any input larger than that -- which several of the
    /// `CorpusTests`/`FuzzReferenceTests` fixtures are -- writing the whole
    /// input to `inPipe` before touching `outPipe` deadlocks as soon as the
    /// child process fills its own stdout pipe waiting for someone to drain
    /// it, while we're still blocked trying to finish the stdin write it
    /// hasn't fully consumed yet. Doing the stdin write on a background
    /// queue while reading stdout on the calling thread avoids that.
    static func run(_ arguments: [String], input: [UInt8]) throws -> [UInt8] {
        guard let path else { throw BZip2Error.ioError("reference bzip2 binary not found") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()

        let inHandle = inPipe.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            // Best-effort: if the child exits early (e.g. on a .bad fixture
            // it rejects), writing/closing can legitimately throw/trap on
            // some platforms if not guarded -- ignore failures here, the
            // exit status / stdout content is what the caller cares about.
            try? inHandle.write(contentsOf: Data(input))
            try? inHandle.close()
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        _ = errPipe.fileHandleForReading.readDataToEndOfFile() // drain so the child can't block on a full stderr pipe either
        process.waitUntilExit()
        return [UInt8](outData)
    }
}
