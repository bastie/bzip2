# ``BZip2Core``

A pure Swift 6.3 reimplementation of bzip2 1.0.8 (`bsip2`), targeting
bit-for-bit compatible `.bz2` compression and decompression with the
reference C implementation. `BZip2Core` is the library product other Swift
projects depend on; the `bzip2` command-line tool (module `bzip2`, see
`bzip2.swift`) is a thin `main` on top of it. See <doc:ADR-0011> and the
Lastenheft at `LASTENHEFT-BZip2Core.md` for how the two are split and why
the public API intentionally does not mirror the original C `bzlib.h`
surface.

## Overview

`bsip2` ports the bzip2 1.0.8 pipeline stage by stage:

1. **RLE1** (``RLE1``) -- the "obligatory" run-length pass applied before the
   BWT, exactly as in `bzlib.c`'s `ADD_CHAR_TO_BLOCK`/`add_pair_to_block`.
2. **Burrows-Wheeler Transform** (``BurrowsWheelerTransform``) -- computed via
   a general cyclic suffix sort rather than a port of `blocksort.c`; see
   <doc:ADR-0002>.
3. **Move-to-front + RLE2** (``BZip2BlockEncoder/generateMTFValues(ptr:block:inUse:)``)
   -- a literal port of `generateMTFValues` in `compress.c`.
4. **Canonical Huffman coding** (``BZip2Huffman``) -- a literal port of
   `BZ2_hbMakeCodeLengths`/`BZ2_hbAssignCodes`/`BZ2_hbCreateDecodeTables`,
   including the multi-table selection heuristic in
   ``BZip2BlockEncoder/sendMTFValues(result:inUse:writer:)`` (`sendMTFValues`
   in `compress.c`).
5. **Bit-level container** (``BitWriter``, ``BitReader``) -- MSB-first bit
   packing matching `bsW`/`GET_BITS`.
6. **Stream orchestration** (``BZip2``) -- header/footer, block splitting,
   and CRC combination, with per-block entropy coding fanned out across a
   `TaskGroup`; see <doc:ADR-0005>.
7. **Optional GPU-accelerated suffix sort** (``SuffixArrayGPU``) -- an
   opt-in (``BZip2ComputeStrategy/manyCoreGPU``/`--gpu`) accelerator for
   step 2's suffix sort on Apple GPUs, bit-identical to the CPU path; see
   <doc:ADR-0007> and <doc:ADR-0012>.

The architecture decisions behind the less-obvious choices are recorded as
ADRs so future maintainers (and the reference-compatibility test suite) know
*why* something was built the way it was, not just what it does.

## Topics

### Architecture Decision Records

- <doc:ADR-0001>
- <doc:ADR-0002>
- <doc:ADR-0003>
- <doc:ADR-0004>
- <doc:ADR-0005>
- <doc:ADR-0006>
- <doc:ADR-0007>
- <doc:ADR-0008>
- <doc:ADR-0009>
- <doc:ADR-0010>
- <doc:ADR-0011>
- <doc:ADR-0012>

### Core pipeline

- ``BZip2``
- ``RLE1``
- ``BurrowsWheelerTransform``
- ``BZip2BlockEncoder``
- ``BZip2BlockDecoder``
- ``BZip2Huffman``
- ``BitWriter``
- ``BitReader``
- ``BZip2CRC32``
- ``SuffixArrayGPU``

### Library surface (`BZip2Core` product)

- ``BZip2Level``
- ``BZip2ComputeStrategy``
