// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Block encoder: MTF+RLE2, Huffman table selection,      ---*/
/*--- and bitstream emission                                 ---*/
/*---                                       BlockEncoder.swift ---*/
/*-------------------------------------------------------------*/
//
// Direct ports of `generateMTFValues` and `sendMTFValues` from `compress.c`.
// The multi-table Huffman selection heuristic (how many tables, the initial
// partition, the BZ_N_ITERS=4 refinement passes, and the greedy per-group
// table assignment) is transcribed exactly -- this heuristic is what
// determines the exact contents of the coding-table section of the
// bitstream, so any simplification here would break bit-for-bit
// compatibility even though it would still produce a valid, decodable file.

struct MTFResult {
    var mtfv: [UInt16]
    var mtfFreq: [Int32] // sized BZip2Constants.maxAlphaSize
    var nInUse: Int
    var unseqToSeq: [UInt8] // 256 entries
    var nMTF: Int
}

enum BZip2BlockEncoder {

    /// Port of `makeMaps_e` + `generateMTFValues`.
    static func generateMTFValues(ptr: [Int32], block: [UInt8], inUse: [Bool]) -> MTFResult {
        var unseqToSeq = [UInt8](repeating: 0, count: 256)
        var nInUse = 0
        for i in 0..<256 where inUse[i] {
            unseqToSeq[i] = UInt8(nInUse)
            nInUse += 1
        }

        let EOB = Int32(nInUse + 1)
        var mtfFreq = [Int32](repeating: 0, count: BZip2Constants.maxAlphaSize)

        var yy = [UInt8](repeating: 0, count: 256)
        for i in 0..<nInUse { yy[i] = UInt8(i) }

        let nblock = block.count
        var mtfv = [UInt16]()
        mtfv.reserveCapacity(nblock + 1)

        var zPend: Int32 = 0

        @inline(__always)
        func emitRun() {
            guard zPend > 0 else { return }
            var zp = zPend - 1
            while true {
                if zp & 1 != 0 {
                    mtfv.append(UInt16(BZip2Constants.runB))
                    mtfFreq[Int(BZip2Constants.runB)] += 1
                } else {
                    mtfv.append(UInt16(BZip2Constants.runA))
                    mtfFreq[Int(BZip2Constants.runA)] += 1
                }
                if zp < 2 { break }
                zp = (zp - 2) / 2
            }
            zPend = 0
        }

        for i in 0..<nblock {
            var j = Int(ptr[i]) - 1
            if j < 0 { j += nblock }
            let llI = unseqToSeq[Int(block[j])]

            if yy[0] == llI {
                zPend += 1
            } else {
                emitRun()

                // Move-to-front: find llI in yy, shift preceding entries down.
                var tmp = yy[1]
                yy[1] = yy[0]
                var jIdx = 1
                while llI != tmp {
                    jIdx += 1
                    let tmp2 = tmp
                    tmp = yy[jIdx]
                    yy[jIdx] = tmp2
                }
                yy[0] = tmp
                // Reference: `j = ryy_j - &(yy[0]); mtfv[wr] = j+1;` -- the
                // emitted value is the yy-offset *plus one*, not the offset
                // itself (BZ_RUNA=0/BZ_RUNB=1 are reserved, so real MTF
                // ranks start at 2).
                mtfv.append(UInt16(jIdx + 1))
                mtfFreq[jIdx + 1] += 1
            }
        }

        emitRun()

        mtfv.append(UInt16(EOB))
        mtfFreq[Int(EOB)] += 1

        return MTFResult(mtfv: mtfv, mtfFreq: mtfFreq, nInUse: nInUse, unseqToSeq: unseqToSeq, nMTF: mtfv.count)
    }

    private static let lesserICost: UInt8 = 0
    private static let greaterICost: UInt8 = 15

    /// Port of `sendMTFValues`. Writes the symbol-map, selector, Huffman
    /// table, and entropy-coded body sections of one block directly to
    /// `writer`. The block magic/CRC/randomised-bit/origPtr header must
    /// already have been written by the caller (mirrors `BZ2_compressBlock`
    /// calling `generateMTFValues`+`sendMTFValues` after writing the header).
    static func sendMTFValues(result: MTFResult, inUse: [Bool], writer: inout BitWriter) {
        let alphaSize = result.nInUse + 2
        let nMTF = result.nMTF
        let mtfv = result.mtfv
        let mtfFreqAll = result.mtfFreq

        var len = [[UInt8]](repeating: [UInt8](repeating: greaterICost, count: BZip2Constants.maxAlphaSize), count: BZip2Constants.nGroups)

        var nGroups: Int
        if nMTF < 200 { nGroups = 2 }
        else if nMTF < 600 { nGroups = 3 }
        else if nMTF < 1200 { nGroups = 4 }
        else if nMTF < 2400 { nGroups = 5 }
        else { nGroups = 6 }

        // --- Generate an initial set of coding tables ---
        do {
            var nPart = nGroups
            var remF = nMTF
            var gs = 0
            while nPart > 0 {
                let tFreq = remF / nPart
                var ge = gs - 1
                var aFreq: Int32 = 0
                while aFreq < Int32(tFreq) && ge < alphaSize - 1 {
                    ge += 1
                    aFreq += mtfFreqAll[ge]
                }

                if ge > gs && nPart != nGroups && nPart != 1 && ((nGroups - nPart) % 2 == 1) {
                    aFreq -= mtfFreqAll[ge]
                    ge -= 1
                }

                for v in 0..<alphaSize {
                    len[nPart - 1][v] = (v >= gs && v <= ge) ? lesserICost : greaterICost
                }

                nPart -= 1
                gs = ge + 1
                remF -= Int(aFreq)
            }
        }

        var selector = [UInt8]()
        var code = [[Int32]](repeating: [Int32](repeating: 0, count: BZip2Constants.maxAlphaSize), count: BZip2Constants.nGroups)

        // --- Iterate BZ_N_ITERS times to improve the tables ---
        for _ in 0..<BZip2Constants.nIters {
            var rfreq = [[Int32]](repeating: [Int32](repeating: 0, count: BZip2Constants.maxAlphaSize), count: BZip2Constants.nGroups)

            selector.removeAll(keepingCapacity: true)
            var gs = 0
            while gs < nMTF {
                var ge = gs + BZip2Constants.groupSize - 1
                if ge >= nMTF { ge = nMTF - 1 }

                var cost = [Int32](repeating: 0, count: nGroups)
                for i in gs...ge {
                    let icv = Int(mtfv[i])
                    for t in 0..<nGroups {
                        cost[t] += Int32(len[t][icv])
                    }
                }

                var bc: Int32 = 999_999_999
                var bt = -1
                for t in 0..<nGroups where cost[t] < bc {
                    bc = cost[t]
                    bt = t
                }
                selector.append(UInt8(bt))

                for i in gs...ge {
                    rfreq[bt][Int(mtfv[i])] += 1
                }

                gs = ge + 1
            }

            for t in 0..<nGroups {
                BZip2Huffman.makeCodeLengths(len: &len[t], freq: rfreq[t], alphaSize: alphaSize, maxLen: 17)
            }
        }

        let nSelectors = selector.count

        // --- MTF-encode the selectors ---
        var selectorMtf = [UInt8](repeating: 0, count: nSelectors)
        do {
            var pos = [UInt8](0..<UInt8(BZip2Constants.nGroups))
            for i in 0..<nSelectors {
                let llI = selector[i]
                var j = 0
                var tmp = pos[0]
                while llI != tmp {
                    j += 1
                    let tmp2 = tmp
                    tmp = pos[j]
                    pos[j] = tmp2
                }
                pos[0] = tmp
                selectorMtf[i] = UInt8(j)
            }
        }

        // --- Assign actual Huffman codes ---
        for t in 0..<nGroups {
            var minLen: Int32 = 32
            var maxLen: Int32 = 0
            for i in 0..<alphaSize {
                let l = Int32(len[t][i])
                if l > maxLen { maxLen = l }
                if l < minLen { minLen = l }
            }
            BZip2Huffman.assignCodes(code: &code[t], length: len[t], minLen: Int(minLen), maxLen: Int(maxLen), alphaSize: alphaSize)
        }

        // --- Transmit the symbol-used mapping table ---
        var inUse16 = [Bool](repeating: false, count: 16)
        for i in 0..<16 {
            for j in 0..<16 where inUse[i * 16 + j] {
                inUse16[i] = true
                break
            }
        }
        for i in 0..<16 {
            writer.writeBits(1, inUse16[i] ? 1 : 0)
        }
        for i in 0..<16 where inUse16[i] {
            for j in 0..<16 {
                writer.writeBits(1, inUse[i * 16 + j] ? 1 : 0)
            }
        }

        // --- Selectors ---
        writer.writeBits(3, UInt32(nGroups))
        writer.writeBits(15, UInt32(nSelectors))
        for i in 0..<nSelectors {
            for _ in 0..<selectorMtf[i] { writer.writeBits(1, 1) }
            writer.writeBits(1, 0)
        }

        // --- Coding tables ---
        for t in 0..<nGroups {
            var curr = Int32(len[t][0])
            writer.writeBits(5, UInt32(curr))
            for i in 0..<alphaSize {
                let target = Int32(len[t][i])
                while curr < target { writer.writeBits(2, 2); curr += 1 }
                while curr > target { writer.writeBits(2, 3); curr -= 1 }
                writer.writeBits(1, 0)
            }
        }

        // --- Block data proper ---
        var selCtr = 0
        var gs = 0
        while gs < nMTF {
            var ge = gs + BZip2Constants.groupSize - 1
            if ge >= nMTF { ge = nMTF - 1 }
            let g = Int(selector[selCtr])
            for i in gs...ge {
                let icv = Int(mtfv[i])
                writer.writeBits(Int32(len[g][icv]), UInt32(code[g][icv]))
            }
            gs = ge + 1
            selCtr += 1
        }
    }
}
