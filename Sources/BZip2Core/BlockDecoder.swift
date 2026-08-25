// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Block decoder: Huffman decode, MTF/RLE2 undo,          ---*/
/*--- inverse BWT, RLE1 undo                                 ---*/
/*---                                       BlockDecoder.swift ---*/
/*-------------------------------------------------------------*/
//
// Ports the per-block portion of `BZ2_decompress` (decompress.c): symbol
// map, selectors, Huffman coding tables (`BZ2_hbCreateDecodeTables`), the
// `GET_MTF_VAL` bit-level canonical-Huffman decode, RUNA/RUNB run-length
// expansion, and the final move-to-front undo. The MTF undo here uses a
// plain "array + move to front" implementation rather than the reference's
// `mtfa`/`mtfbase` segmented fast-path -- that segmentation exists purely
// as a decode-time cache-locality optimization in the C code and has no
// effect on the bitstream or the decoded bytes; see ADR-0004.

struct DecodedBlockBody {
    /// The `L` column (post-MTF/RLE2, pre-inverse-BWT byte sequence),
    /// indexed by sorted-rotation rank, matching `s->tt`/`s->ll16` content
    /// in the reference decoder.
    var lColumn: [UInt8]
    var origPtr: Int
    var storedBlockCRC: UInt32
    var randomised: Bool
}

enum BZip2BlockDecoder {

    /// Decodes everything from just after the block-magic
    /// (`0x314159265359`) through the end of that block's entropy-coded
    /// body. Returns the `L` column and origPtr; inverse BWT + RLE1 undo are
    /// performed by the caller (`BZip2Stream`) so CRC checking can happen at
    /// the natural point in the pipeline.
    static func decodeBody(reader: inout BitReader, blockSize100k: Int) throws -> DecodedBlockBody {
        let storedBlockCRC = try reader.readUInt32()
        let randomised = try reader.readBit() == 1

        var origPtr = 0
        origPtr = (origPtr << 8) | Int(try reader.readByte())
        origPtr = (origPtr << 8) | Int(try reader.readByte())
        origPtr = (origPtr << 8) | Int(try reader.readByte())
        guard origPtr >= 0, origPtr <= 10 + 100_000 * blockSize100k else {
            throw BZip2Error.dataError("origPtr out of range")
        }

        // --- Symbol-used mapping table ---
        var inUse16 = [Bool](repeating: false, count: 16)
        for i in 0..<16 { inUse16[i] = try reader.readBit() == 1 }
        var inUse = [Bool](repeating: false, count: 256)
        for i in 0..<16 where inUse16[i] {
            for j in 0..<16 {
                inUse[i * 16 + j] = try reader.readBit() == 1
            }
        }
        var seqToUnseq: [UInt8] = []
        seqToUnseq.reserveCapacity(256)
        for i in 0..<256 where inUse[i] { seqToUnseq.append(UInt8(i)) }
        let nInUse = seqToUnseq.count
        guard nInUse > 0 else { throw BZip2Error.dataError("empty symbol map") }
        let alphaSize = nInUse + 2
        let EOB = nInUse + 1

        // --- Selectors ---
        let nGroups = Int(try reader.readBits(3))
        guard nGroups >= 2, nGroups <= BZip2Constants.nGroups else {
            throw BZip2Error.dataError("bad nGroups")
        }
        let nSelectorsRaw = Int(try reader.readBits(15))
        guard nSelectorsRaw >= 1 else { throw BZip2Error.dataError("bad nSelectors") }
        var selectorMtf = [UInt8](repeating: 0, count: nSelectorsRaw)
        for i in 0..<nSelectorsRaw {
            var j = 0
            while true {
                let bit = try reader.readBit()
                if bit == 0 { break }
                j += 1
                if j >= nGroups { throw BZip2Error.dataError("bad selector MTF value") }
            }
            if i < BZip2Constants.maxSelectors { selectorMtf[i] = UInt8(j) }
        }
        let nSelectors = min(nSelectorsRaw, BZip2Constants.maxSelectors)

        var selector = [UInt8](repeating: 0, count: nSelectors)
        do {
            var pos = [UInt8](0..<UInt8(nGroups))
            for i in 0..<nSelectors {
                var v = Int(selectorMtf[i])
                let tmp = pos[v]
                while v > 0 { pos[v] = pos[v - 1]; v -= 1 }
                pos[0] = tmp
                selector[i] = tmp
            }
        }

        // --- Coding tables (per-group code lengths) ---
        // `len`/`limit`/`base`/`perm` below are flattened, row-major
        // `ContiguousArray`s (`t * stride + i`) rather than `[[UInt8]]`/
        // `[[Int32]]`: `limit`/`base`/`perm` in particular are indexed
        // once per *symbol* decoded (`getMTFVal()` below, the single
        // hottest function in the decoder), so removing the extra
        // array-of-arrays indirection there matters far more than the
        // one-time cost of building the tables. See ADR-0008.
        let codeLenStride = BZip2Constants.maxCodeLen
        let alphaStride = BZip2Constants.maxAlphaSize
        var len = ContiguousArray<UInt8>(repeating: 0, count: nGroups * alphaStride)
        for t in 0..<nGroups {
            let rowBase = t * alphaStride
            var curr = Int(try reader.readBits(5))
            for i in 0..<alphaSize {
                while true {
                    guard curr >= 1, curr <= 20 else { throw BZip2Error.dataError("bad code length") }
                    let more = try reader.readBit()
                    if more == 0 { break }
                    let dec = try reader.readBit()
                    curr += (dec == 0) ? 1 : -1
                }
                len[rowBase + i] = UInt8(curr)
            }
        }

        // --- Build Huffman decode tables ---
        var limit = ContiguousArray<Int32>(repeating: 0, count: nGroups * codeLenStride)
        var base = ContiguousArray<Int32>(repeating: 0, count: nGroups * codeLenStride)
        var perm = ContiguousArray<Int32>(repeating: 0, count: nGroups * alphaStride)
        var minLens = [Int](repeating: 0, count: nGroups)
        // Scratch row buffers: `BZip2Huffman.createDecodeTables` operates
        // on one group's row at a time (its `inout [Int32]`/`[UInt8]` API
        // wasn't changed -- see the equivalent note in
        // `BlockEncoder.sendMTFValues`). This runs once per group per
        // block, not per symbol, so the copy cost here is negligible.
        var limitRow = [Int32](repeating: 0, count: codeLenStride)
        var baseRow = [Int32](repeating: 0, count: codeLenStride)
        var permRow = [Int32](repeating: 0, count: alphaStride)
        for t in 0..<nGroups {
            let alphaRowBase = t * alphaStride
            let codeLenRowBase = t * codeLenStride
            var minLen = 32
            var maxLen = 0
            for i in 0..<alphaSize {
                let l = Int(len[alphaRowBase + i])
                if l > maxLen { maxLen = l }
                if l < minLen { minLen = l }
            }
            let lengthRow = Array(len[alphaRowBase..<(alphaRowBase + alphaStride)])
            BZip2Huffman.createDecodeTables(
                limit: &limitRow, base: &baseRow, perm: &permRow,
                length: lengthRow, minLen: minLen, maxLen: maxLen, alphaSize: alphaSize
            )
            for v in 0..<codeLenStride {
                limit[codeLenRowBase + v] = limitRow[v]
                base[codeLenRowBase + v] = baseRow[v]
            }
            for v in 0..<alphaStride { perm[alphaRowBase + v] = permRow[v] }
            minLens[t] = minLen
        }

        // --- Table-driven fast path for the Huffman decode below (ADR-0010) ---
        //
        // `getMTFVal()` is called once per *decoded symbol* -- the
        // hottest function in the decoder -- and its slow path resolves
        // a code one bit at a time. Decode speed has no bearing on
        // bitstream compatibility (only the *encoder's* choices do), so
        // there's no "port literally" constraint here the way there is
        // for `BZip2Huffman` itself: this precomputes, once per group per
        // block, a direct lookup from the next `fastBits` bits straight
        // to (symbol, bits consumed) for every code no longer than
        // `fastBits` -- covering the large majority of symbols in
        // practice, since canonical Huffman assigns the shortest codes to
        // the most frequent (typically low, post-MTF) ranks. Codes longer
        // than `fastBits` are marked unresolved (`fastLen == 0`) and fall
        // through to the exact same bit-by-bit loop that existed before
        // this change, which remains the single source of truth for
        // correctness -- the fast table is purely a cache of what that
        // loop would have computed.
        let fastBits: Int32 = 12
        let fastTableSize = 1 << Int(fastBits)
        var fastSymbol = ContiguousArray<Int16>(repeating: -1, count: nGroups * fastTableSize)
        var fastLen = ContiguousArray<Int8>(repeating: 0, count: nGroups * fastTableSize)
        for t in 0..<nGroups {
            let codeLenRowBase = t * codeLenStride
            let alphaRowBase = t * alphaStride
            let tableRowBase = t * fastTableSize
            let groupMinLen = Int32(minLens[t])
            guard groupMinLen <= fastBits else { continue } // every code in this group exceeds fastBits; leave unresolved
            for bits in 0..<fastTableSize {
                var zn = groupMinLen
                var zvec = Int32(bits) >> (fastBits - zn)
                while zvec > limit[codeLenRowBase + Int(zn)] {
                    zn += 1
                    if zn > fastBits { break }
                    zvec = Int32(bits) >> (fastBits - zn)
                }
                guard zn <= fastBits else { continue }
                let idx = Int(zvec - base[codeLenRowBase + Int(zn)])
                guard idx >= 0, idx < alphaStride else { continue }
                fastSymbol[tableRowBase + bits] = Int16(perm[alphaRowBase + idx])
                fastLen[tableRowBase + bits] = Int8(zn)
            }
        }

        // --- Decode the MTF/RLE2 symbol stream ---
        let nblockMAX = 100_000 * blockSize100k
        var groupNo = -1
        var groupPos = 0
        var gSel = 0
        var gMinlen = 0

        @inline(__always)
        func getMTFVal() throws -> Int {
            if groupPos == 0 {
                groupNo += 1
                guard groupNo < nSelectors else { throw BZip2Error.dataError("ran out of selectors") }
                groupPos = BZip2Constants.groupSize
                gSel = Int(selector[groupNo])
                gMinlen = minLens[gSel]
            }
            groupPos -= 1

            // Fast path: resolves any code no longer than `fastBits` in a
            // single peek + table lookup. Declines (falls through to the
            // unchanged slow path) whenever the table says "unresolved"
            // or there simply aren't `fastBits` bits left to peek (only
            // possible right at the very end of the block).
            let (peeked, available) = reader.peekBits(fastBits)
            if available == fastBits {
                let tableIndex = gSel * fastTableSize + Int(peeked)
                let len = fastLen[tableIndex]
                if len > 0 {
                    reader.dropBits(Int32(len))
                    return Int(fastSymbol[tableIndex])
                }
            }

            let codeLenRowBase = gSel * codeLenStride
            var zn = Int32(gMinlen)
            var zvec = Int32(try reader.readBits(zn))
            while true {
                if zn > 20 { throw BZip2Error.dataError("code length too long") }
                if zvec <= limit[codeLenRowBase + Int(zn)] { break }
                zn += 1
                let bit = try reader.readBit()
                zvec = (zvec << 1) | Int32(bit)
            }
            let idx = Int(zvec - base[codeLenRowBase + Int(zn)])
            guard idx >= 0, idx < BZip2Constants.maxAlphaSize else {
                throw BZip2Error.dataError("huffman symbol out of range")
            }
            return Int(perm[gSel * alphaStride + idx])
        }

        var unzftab = ContiguousArray<Int32>(repeating: 0, count: 256)
        // Move-to-front state as a flat `ContiguousArray` shifted manually
        // (mirroring `BZip2BlockEncoder.generateMTFValues`'s `yy` array),
        // rather than `Array.remove(at:)`/`insert(at:)`: this runs once
        // per *non-run* symbol in the block (potentially hundreds of
        // thousands of times), and the general-purpose `remove`/`insert`
        // pair each independently bounds-check and `memmove` a suffix of
        // the array -- functionally the same O(k) shift as the loop
        // below, but through two separate generic entry points instead of
        // one tight, inlinable one. See ADR-0008.
        var mtf = ContiguousArray<UInt8>((0..<nInUse).map { UInt8($0) })
        var lColumn = ContiguousArray<UInt8>()
        lColumn.reserveCapacity(nblockMAX)

        var nextSym = try getMTFVal()
        while nextSym != EOB {
            if nextSym == Int(BZip2Constants.runA) || nextSym == Int(BZip2Constants.runB) {
                var es: Int32 = -1
                var N: Int32 = 1
                repeat {
                    guard N < 2 * 1024 * 1024 else { throw BZip2Error.dataError("run length overflow") }
                    if nextSym == Int(BZip2Constants.runA) { es += (0 + 1) * N }
                    else { es += (1 + 1) * N }
                    N *= 2
                    nextSym = try getMTFVal()
                } while nextSym == Int(BZip2Constants.runA) || nextSym == Int(BZip2Constants.runB)
                es += 1

                let uc = seqToUnseq[Int(mtf[0])]
                unzftab[Int(uc)] += es
                guard lColumn.count + Int(es) <= nblockMAX else { throw BZip2Error.dataError("block overflow") }
                lColumn.append(contentsOf: repeatElement(uc, count: Int(es)))
                continue
            } else {
                guard lColumn.count < nblockMAX else { throw BZip2Error.dataError("block overflow") }
                let nn = nextSym - 1
                let uc = mtf[nn]
                // Manual move-to-front shift (equivalent to
                // `mtf.remove(at: nn); mtf.insert(uc, at: 0)`, see the
                // doc comment above): shift the `nn` preceding entries up
                // by one, then place `uc` at the front.
                var idx = nn
                while idx > 0 {
                    mtf[idx] = mtf[idx - 1]
                    idx -= 1
                }
                mtf[0] = uc
                let unseq = seqToUnseq[Int(uc)]
                unzftab[Int(unseq)] += 1
                lColumn.append(unseq)
                nextSym = try getMTFVal()
                continue
            }
        }

        let nblock = lColumn.count
        guard origPtr >= 0, origPtr < nblock else {
            throw BZip2Error.dataError("origPtr out of range for block size")
        }
        for i in 0..<256 {
            guard unzftab[i] >= 0, unzftab[i] <= nblock else {
                throw BZip2Error.dataError("unzftab entry out of range")
            }
        }

        return DecodedBlockBody(lColumn: Array(lColumn), origPtr: origPtr, storedBlockCRC: storedBlockCRC, randomised: randomised)
    }
}
