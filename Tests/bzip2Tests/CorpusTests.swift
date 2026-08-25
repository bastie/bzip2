// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Foundation
import Testing
@testable import BZip2Core

/// Validates against the real-world `.bz2` corpus checked into this
/// project's `bzip2-tests/` directory (sibling of the `bsip2` package):
/// files produced by dotnetzip, Apache Commons Compress, Go's compress/bzip2
/// test suite, and lbzip2, covering a much wider variety of encoders than
/// any fixture this project could author from scratch. This is the
/// "expand `ReferenceComparisonTests` with the corpora already present in
/// this project's `bzip2-tests/` directory" step called out in ADR-0006.
///
/// Every successful decode already gets a strict correctness signal for
/// free: `BZip2.decompress` verifies each block's CRC-32 (computed by the
/// *original*, independent encoder) against the decoded bytes, and the
/// stream's combined CRC on top of that. A decoder bug that produced wrong
/// bytes but still matched a 32-bit CRC by chance is not a realistic
/// concern, so these tests don't need a separate content oracle (e.g. MD5)
/// to be meaningful.
@Suite("Real-world corpus (bzip2-tests/)", .enabled(if: Corpus.directory != nil), .serialized)
struct CorpusTests {

    @Test("decompresses every valid .bz2 fixture, matching its checked-in .md5 when present",
          arguments: Corpus.validFixtures())
    func decodesValidFixture(_ path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoded = try BZip2.decompress([UInt8](data))

        let md5Path = path.hasSuffix(".bz2") ? String(path.dropLast(4)) + ".md5" : nil
        if let md5Path, let md5Data = try? Data(contentsOf: URL(fileURLWithPath: md5Path)),
           let expected = String(data: md5Data, encoding: .utf8)?
            .split(separator: " ").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            let got = MD5.hex(of: decoded)
            #expect(got == expected, "MD5 mismatch decoding \(path)")
        }
    }

    @Test("rejects every fixture intentionally corrupted (*.bad)", arguments: Corpus.badFixtures())
    func rejectsCorruptFixture(_ path: String) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        #expect(throws: (any Error).self) {
            _ = try BZip2.decompress([UInt8](data))
        }
    }

    @Test("small fixtures survive decode -> recompress -> decode with identical content",
          arguments: Corpus.smallFixturesForRoundTrip())
    func roundTripsThroughOurEncoder(_ path: String) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let original = try BZip2.decompress([UInt8](data))
        let recompressed = try await BZip2.compress(original, level: 9)
        let decodedAgain = try BZip2.decompress(recompressed)
        #expect(decodedAgain == original)
    }
}

enum Corpus {
    /// Locates `bzip2-tests/` as a sibling of the `bsip2` package directory,
    /// walking up from this source file's own path so the tests work
    /// regardless of the working directory `swift test` is invoked from.
    static let directory: String? = {
        var url = URL(fileURLWithPath: #filePath)
        // #filePath == .../ai_bzip2/bsip2/Tests/bzip2Tests/CorpusTests.swift
        // Each deleteLastPathComponent() strips one component, starting
        // with the filename itself:
        //   1: CorpusTests.swift -> .../Tests/bzip2Tests/
        //   2: bzip2Tests        -> .../Tests/
        //   3: Tests             -> .../bsip2/
        //   4: bsip2             -> .../ai_bzip2/
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        let candidate = url.appendingPathComponent("bzip2-tests")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
            return candidate.path
        }
        return nil
    }()

    private static func allFiles() -> [String] {
        guard let directory else { return [] }
        guard let enumerator = FileManager.default.enumerator(atPath: directory) else { return [] }
        var results: [String] = []
        for case let relative as String in enumerator {
            results.append(directory + "/" + relative)
        }
        return results.sorted()
    }

    static func validFixtures() -> [String] {
        allFiles().filter { $0.hasSuffix(".bz2") && !$0.hasSuffix(".bz2.bad") }
    }

    static func badFixtures() -> [String] {
        allFiles().filter { $0.hasSuffix(".bad") }
    }

    /// Recompression exercises the O(n log^2 n) suffix sort, so this is
    /// capped to fixtures under ~150 KB to keep the suite fast; the larger
    /// files are still exercised by `decodesValidFixture`.
    static func smallFixturesForRoundTrip() -> [String] {
        validFixtures().filter { path in
            guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int else {
                return false
            }
            return size < 150_000
        }
    }
}
