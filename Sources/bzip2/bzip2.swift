// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Command-line entry point                               ---*/
/*---                                              bzip2.swift ---*/
/*-------------------------------------------------------------*/
//
// A CLI compatible with the subset of `bzip2.c`'s flags described in the
// project brief: compress/decompress/test, keep, force, stdout, and block
// size selection. `Foundation` is used only for file-system access
// (`FileManager`, `Data`) -- it ships with the Swift toolchain itself and
// is not a third-party/SPM dependency, so this keeps to the "pure Swift,
// no external dependencies" constraint in spirit as well as in
// `Package.swift`.
//
// `BZip2`/`BZip2Error` (compress/decompress core) now live in the
// `BZip2Core` library target -- see <doc:ADR-0011> -- so this CLI target
// depends on it and imports it like any other consumer would.

import Foundation
import BZip2Core

enum OperationMode: Equatable {
    case compress
    case decompress
    case test
}

struct CLIOptions {
    var mode: OperationMode = .compress
    var keep = false
    var force = false
    var stdout = false
    var verbose = false
    var quiet = false
    var level = 9
    /// See `BZip2Core.BZip2ComputeStrategy` / ADR-0012. `--gpu` maps to
    /// `.manyCoreGPU`; `--single-core`/`--multi-core` map to the other two
    /// cases; the reference CLI's own default (before either flag existed)
    /// was always the multi-core lane pool, so `.multiCore` stays this
    /// struct's default too.
    var strategy: BZip2ComputeStrategy = .multiCore
    var files: [String] = []
}

enum CLIError: Error, CustomStringConvertible {
    case usage(String)
    var description: String {
        switch self {
        case .usage(let m): return m
        }
    }
}

@main
struct BZip2CLI {
    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch let e as CLIError {
            FileHandle.standardError.write("bzip2: \(e.description)\n".data(using: .utf8)!)
            exit(1)
        } catch let e as BZip2Error {
            FileHandle.standardError.write("bzip2: \(e.description)\n".data(using: .utf8)!)
            exit(2)
        } catch {
            FileHandle.standardError.write("bzip2: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }

    /// Parses CLI arguments into `CLIOptions`. Returns `nil` if a help flag
    /// (`-h`/`--help`) was seen, meaning the caller should just print usage
    /// and do nothing else -- everything else about argument parsing
    /// (flags, combined short-flag bundles like `-dkf`, block-size digits,
    /// file list) lives here so it can be exercised directly from
    /// `CLIOptionsTests` via `@testable import`, without needing a live
    /// stdin or filesystem the way running the whole CLI would.
    static func parseOptions(_ args: [String]) throws -> CLIOptions? {
        var opts = CLIOptions()
        let invokedAsUnzip = (CommandLine.arguments.first.map { ($0 as NSString).lastPathComponent } == "bunzip2")
        if invokedAsUnzip { opts.mode = .decompress }

        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "-z", "--compress": opts.mode = .compress
            case "-d", "--decompress": opts.mode = .decompress
            case "-t", "--test": opts.mode = .test
            case "-k", "--keep": opts.keep = true
            case "-f", "--force": opts.force = true
            case "-c", "--stdout": opts.stdout = true
            case "-v", "--verbose": opts.verbose = true
            case "-q", "--quiet": opts.quiet = true
            case "-1","-2","-3","-4","-5","-6","-7","-8","-9":
                opts.level = Int(a.dropFirst())!
            case "--best": opts.level = 9
            case "--fast": opts.level = 1
            case "--gpu": opts.strategy = .manyCoreGPU
            case "--single-core": opts.strategy = .singleCore
            case "--multi-core": opts.strategy = .multiCore
            case "-h", "--help":
                return nil
            default:
                if a.hasPrefix("-") && a != "-" {
                    // Combined short flags, e.g. "-dkf"
                    if a.count > 1, a.dropFirst().allSatisfy({ "zdtkfcvq123456789".contains($0) }) {
                        for ch in a.dropFirst() {
                            switch ch {
                            case "z": opts.mode = .compress
                            case "d": opts.mode = .decompress
                            case "t": opts.mode = .test
                            case "k": opts.keep = true
                            case "f": opts.force = true
                            case "c": opts.stdout = true
                            case "v": opts.verbose = true
                            case "q": opts.quiet = true
                            default:
                                if let d = ch.wholeNumberValue { opts.level = d }
                            }
                        }
                    } else {
                        throw CLIError.usage("unrecognized option '\(a)'")
                    }
                } else {
                    opts.files.append(a)
                }
            }
            i += 1
        }
        return opts
    }

    static func run(_ args: [String]) async throws {
        guard let opts = try parseOptions(args) else {
            printUsage()
            return
        }

        if opts.files.isEmpty {
            try await processStream(opts: opts, input: FileHandle.standardInput.readDataToEndOfFile(), sourceName: "(stdin)")
            return
        }

        for path in opts.files {
            try await processFile(path, opts: opts)
        }
    }

    private static func processFile(_ path: String, opts: CLIOptions) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            throw BZip2Error.ioError("can't open \(path): No such file")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))

        switch opts.mode {
        case .compress:
            let outPath = path.hasSuffix(".bz2") ? path : path + ".bz2"
            if !opts.force && !opts.stdout && fm.fileExists(atPath: outPath) {
                throw CLIError.usage("Output file \(outPath) already exists.")
            }
            let compressed = try await BZip2.compress([UInt8](data), level: opts.level, strategy: opts.strategy)
            try writeOutput(compressed, to: opts.stdout ? nil : outPath)
            if opts.verbose {
                let ratio = data.isEmpty ? 0 : Double(compressed.count) / Double(data.count)
                FileHandle.standardError.write("  \(path): \(String(format: "%.3f", ratio * 100))%\n".data(using: .utf8)!)
            }
            if !opts.stdout && !opts.keep { try fm.removeItem(atPath: path) }

        case .decompress:
            if opts.stdout {
                let decompressed = try BZip2.decompress([UInt8](data))
                try writeOutput(decompressed, to: nil)
                return
            }
            guard path.hasSuffix(".bz2") else {
                throw CLIError.usage("\(path): Can't guess original name for output - skipping")
            }
            let outPath = String(path.dropLast(4))
            if !opts.force && fm.fileExists(atPath: outPath) {
                throw CLIError.usage("Output file \(outPath) already exists.")
            }
            let decompressed = try BZip2.decompress([UInt8](data))
            try writeOutput(decompressed, to: outPath)
            if !opts.keep { try fm.removeItem(atPath: path) }

        case .test:
            _ = try BZip2.decompress([UInt8](data))
            if !opts.quiet {
                print("\(path): ok")
            }
        }
    }

    private static func processStream(opts: CLIOptions, input: Data, sourceName: String) async throws {
        switch opts.mode {
        case .compress:
            let compressed = try await BZip2.compress([UInt8](input), level: opts.level, strategy: opts.strategy)
            try writeOutput(compressed, to: nil)
        case .decompress:
            let decompressed = try BZip2.decompress([UInt8](input))
            try writeOutput(decompressed, to: nil)
        case .test:
            _ = try BZip2.decompress([UInt8](input))
            if !opts.quiet { print("\(sourceName): ok") }
        }
    }

    private static func writeOutput(_ bytes: [UInt8], to path: String?) throws {
        let data = Data(bytes)
        if let path {
            try data.write(to: URL(fileURLWithPath: path))
        } else {
            FileHandle.standardOutput.write(data)
        }
    }

    private static func printUsage() {
        print("""
        bsip2 -- a Swift 6.3 reimplementation of bzip2 1.0.8
        Usage: bzip2 [flags] [filenames]
          -z --compress      compress (default)
          -d --decompress    decompress
          -t --test          test compressed file integrity
          -k --keep          keep (don't delete) input files
          -f --force         overwrite output files, force decompress of non-.bz2 names
          -c --stdout        write to standard output
          -v --verbose       print compression ratio
          -q --quiet         suppress non-essential messages
          -1 .. -9           set block size to 100k .. 900k (default 9)
          --single-core      no concurrency at all; one block at a time
          --multi-core       fan blocks out across available CPU cores
                              (default; see ADR-0005/ADR-0010)
          --gpu              like --multi-core, but also accelerate the BWT
                              suffix sort on the GPU when available (see
                              ADR-0007/ADR-0012); fails with an error if no
                              usable GPU exists on this system. Output is
                              identical to the CPU path either way.
          -h --help          this help
        """)
    }
}
