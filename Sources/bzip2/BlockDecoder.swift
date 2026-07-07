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
        var len = [[UInt8]](repeating: [UInt8](repeating: 0, count: BZip2Constants.maxAlphaSize), count: nGroups)
        for t in 0..<nGroups {
            var curr = Int(try reader.readBits(5))
            for i in 0..<alphaSize {
                while true {
                    guard curr >= 1, curr <= 20 else { throw BZip2Error.dataError("bad code length") }
                    let more = try reader.readBit()
                    if more == 0 { break }
                    let dec = try reader.readBit()
                    curr += (dec == 0) ? 1 : -1
                }
                len[t][i] = UInt8(curr)
            }
        }

        // --- Build Huffman decode tables ---
        var limit = [[Int32]](repeating: [Int32](repeating: 0, count: BZip2Constants.maxCodeLen), count: nGroups)
        var base = [[Int32]](repeating: [Int32](repeating: 0, count: BZip2Constants.maxCodeLen), count: nGroups)
        var perm = [[Int32]](repeating: [Int32](repeating: 0, count: BZip2Constants.maxAlphaSize), count: nGroups)
        var minLens = [Int](repeating: 0, count: nGroups)
        for t in 0..<nGroups {
            var minLen = 32
            var maxLen = 0
            for i in 0..<alphaSize {
                let l = Int(len[t][i])
                if l > maxLen { maxLen = l }
                if l < minLen { minLen = l }
            }
            BZip2Huffman.createDecodeTables(
                limit: &limit[t], base: &base[t], perm: &perm[t],
                length: len[t], minLen: minLen, maxLen: maxLen, alphaSize: alphaSize
            )
            minLens[t] = minLen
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
            var zn = Int32(gMinlen)
            var zvec = Int32(try reader.readBits(zn))
            while true {
                if zn > 20 { throw BZip2Error.dataError("code length too long") }
                if zvec <= limit[gSel][Int(zn)] { break }
                zn += 1
                let bit = try reader.readBit()
                zvec = (zvec << 1) | Int32(bit)
            }
            let idx = Int(zvec - base[gSel][Int(zn)])
            guard idx >= 0, idx < BZip2Constants.maxAlphaSize else {
                throw BZip2Error.dataError("huffman symbol out of range")
            }
            return Int(perm[gSel][idx])
        }

        var unzftab = [Int32](repeating: 0, count: 256)
        var mtf = (0..<nInUse).map { UInt8($0) }
        var lColumn = [UInt8]()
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
                mtf.remove(at: nn)
                mtf.insert(uc, at: 0)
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

        return DecodedBlockBody(lColumn: lColumn, origPtr: origPtr, storedBlockCRC: storedBlockCRC, randomised: randomised)
    }
}
