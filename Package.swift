// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "bzip2",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        // The library surface for other Swift projects (see the
        // Lastenheft at `LASTENHEFT-BZip2Core.md` and <doc:ADR-0011>).
        // Split out of the former single `bzip2` executable target so a
        // consumer can `import BZip2Core` without linking against a
        // command-line `main` at all. Its public API deliberately does
        // not mirror the original C `bzlib.h` surface -- see the
        // Lastenheft for what was kept, what was deviated from, and why.
        .library(
            name: "BZip2Core",
            targets: ["BZip2Core"]
        ),
    ],
    targets: [
        .target(
            name: "BZip2Core",
            swiftSettings: [
                // -Ounchecked drops Swift's array-bounds and integer-overflow
                // traps in release builds -- the single biggest source of
                // per-element overhead vs. a hand-tuned C/Rust hot loop,
                // since it's paid on *every* array subscript and `+`/`*` in
                // the BWT/MTF/Huffman inner loops. Every place in this
                // library that relies on wraparound already uses the
                // explicit `&+`/`&*` operators (see e.g. `CRC32.swift`,
                // `SuffixArrayGPU.swift`), so removing the trap changes
                // nothing about correct behavior -- it only removes the
                // safety net for *bugs*, which is exactly why this is
                // scoped to `.release` only: `swift test`'s default debug
                // build keeps full checking as a regression net, and only
                // an intentional `swift build -c release` opts into the
                // unchecked, maximum-performance path. See ADR-0008.
                .unsafeFlags(["-Ounchecked"], .when(configuration: .release)),
            ]
        ),
        .executableTarget(
            name: "bzip2",
            dependencies: ["BZip2Core"],
            swiftSettings: [
                .unsafeFlags(["-Ounchecked"], .when(configuration: .release)),
            ]
        ),
        .testTarget(
            name: "bzip2Tests",
            dependencies: ["bzip2", "BZip2Core"]
        ),
    ]
)
