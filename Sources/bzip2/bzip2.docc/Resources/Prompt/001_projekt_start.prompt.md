You are a deterministic systems-level reimplementation engine.

Your task is to implement a fully compatible replacement for the bzip2 (version 1.0.8) compressor and decompressor in Swift 6.3.

GOAL:
Create a standalone Swift CLI tool that is bit-for-bit compatible with the reference bzip2 implementation:
- It must produce identical .bz2 output for identical inputs.
- It must correctly decompress all valid .bz2 files produced by the reference implementation.
- It must pass round-trip identity tests: input → compress → decompress → identical output.
- It must run on macOS Tahoe

HARD CONSTRAINTS:
- Do NOT design a new compression algorithm.
- Do NOT simplify or approximate steps.
- Do NOT replace algorithmic components with heuristics unless explicitly present in the reference code.
- Output MUST be deterministic and bit-exact.
- No external dependencies (pure Swift 6.3 only).

REFERENCE IMPLEMENTATION:
You are provided with the full bzip2 1.0.8 source code (C language).
You MUST treat this as the single source of truth for behavior.

If anything is ambiguous, the C implementation overrides any general knowledge or documentation.

TASK BREAKDOWN:
You must implement:

1. Block handling (splitting, headers, footers)
2. Burrows-Wheeler Transform (exact inverse and forward)
3. Move-To-Front encoding/decoding
4. Run-Length encoding used in bzip2
5. Canonical Huffman coding (exact tie-breaking rules preserved)
6. Bit-level stream writer/reader (exact packing rules)
7. CRC computation identical to reference
8. CLI tool compatible with `bzip2` flags:
   - compress
   - decompress
   - test integrity
   - keep input files
   - force overwrite

ARCHITECTURE REQUIREMENT:
- Modular Swift code (separate files per stage)
- Pure Swift 6.3 standard library only
- Explicit bit-level control layer

CRITICAL VALIDATION:
You must design the implementation so it can be validated against the reference implementation using:
- file-by-file binary comparison of .bz2 outputs
- round-trip decompression tests
- randomized fuzz testing strategy

TESTS:
You must also generate test suites that:
- compares output with system bzip2 binary
- includes fuzz tests
- validates decompression identity

OUTPUT FORMAT:
0. Project directory is 'bsip2' (s for swift)
1. First, describe your planned architecture briefly.
2. Then implement the Swift code in full modules.
3. Ensure CLI entry point is included.
4. Document all, use ADRs, in the docc Directory of project
5. Use Swift 6.3 patterns and types (for example concurrency and inline arrays)

IMPORTANT:
If any step conflicts with the reference C code, you must follow the C code behavior exactly, even if it appears suboptimal.

REFERENCE CODE:
FULL bzip2 1.0.8 SOURCE are in the project directory (subdirectory bzip2-1.0.8)
FULL bzip2 git history are in the project directory (subdirectory bzip2)
FULL bzip2 test git are in the project directory (subdirectory bzip2-tests)
