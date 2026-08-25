// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

/*-------------------------------------------------------------*/
/*--- Canonical Huffman coding, bzip2-exact                  ---*/
/*---                                          Huffman.swift ---*/
/*-------------------------------------------------------------*/
//
// Direct, line-for-line ports of `BZ2_hbMakeCodeLengths`,
// `BZ2_hbAssignCodes` and `BZ2_hbCreateDecodeTables` from `huffman.c`.
//
// These are ported *literally*, including the specific heap tie-breaking
// behaviour, because bzip2's Huffman code-length assignment is not "any
// valid canonical Huffman code" -- for bit-exact compatibility with the
// reference encoder the exact same lengths must be produced for the exact
// same frequency table, including how ties in the length-limiting heap are
// broken. Any deviation here changes the bitstream even though the result
// would still decode correctly.

enum BZip2Constants {
    static let maxAlphaSize = 258
    static let maxCodeLen = 23
    static let runA: Int32 = 0
    static let runB: Int32 = 1
    static let nGroups = 6
    static let groupSize = 50 // BZ_G_SIZE
    static let nIters = 4
    static let maxSelectors = 2 + (900_000 / 50)
}

enum BZip2Huffman {

    /// Port of `BZ2_hbMakeCodeLengths`.
    ///
    /// - Parameters:
    ///   - len: output code lengths, `len.count >= alphaSize`.
    ///   - freq: input symbol frequencies, `freq.count >= alphaSize`.
    static func makeCodeLengths(
        len: inout [UInt8],
        freq: [Int32],
        alphaSize: Int,
        maxLen: Int
    ) {
        // This is called up to `BZ_N_ITERS`(4) x `nGroups`(<=6) = 24 times
        // per block. `heap`/`weight`/`parent` used to be three fresh heap
        // allocations *every call*; `withUnsafeTemporaryAllocation` gets
        // the same fixed-size scratch storage from the stack (or a
        // thread-local scratch buffer) for the duration of the closure
        // instead, so none of the 24-per-block calls touch the heap
        // allocator at all. See ADR-0008.
        //
        // Nodes and heap entries run from 1; entry 0 is a sentinel, exactly
        // as in the C source, so we keep the C indexing rather than
        // "swiftify" it away and risk an off-by-one.
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: BZip2Constants.maxAlphaSize + 2) { heap in
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: BZip2Constants.maxAlphaSize * 2) { weight in
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: BZip2Constants.maxAlphaSize * 2) { parent in
        heap.initialize(repeating: 0)
        weight.initialize(repeating: 0)
        parent.initialize(repeating: 0)

        for i in 0..<alphaSize {
            weight[i + 1] = (freq[i] == 0 ? 1 : freq[i]) << 8
        }

        func upHeap(_ z: Int32, nHeap: Int32) {
            var zz = z
            let tmp = heap[Int(zz)]
            while weight[Int(tmp)] < weight[Int(heap[Int(zz >> 1)])] {
                heap[Int(zz)] = heap[Int(zz >> 1)]
                zz >>= 1
            }
            heap[Int(zz)] = tmp
        }

        func downHeap(_ z: Int32, nHeap: Int32) {
            var zz = z
            let tmp = heap[Int(zz)]
            while true {
                var yy = zz << 1
                if yy > nHeap { break }
                if yy < nHeap && weight[Int(heap[Int(yy + 1)])] < weight[Int(heap[Int(yy)])] {
                    yy += 1
                }
                if weight[Int(tmp)] < weight[Int(heap[Int(yy)])] { break }
                heap[Int(zz)] = heap[Int(yy)]
                zz = yy
            }
            heap[Int(zz)] = tmp
        }

        func addWeights(_ zw1: Int32, _ zw2: Int32) -> Int32 {
            let weightOf1 = zw1 & ~0xff
            let weightOf2 = zw2 & ~0xff
            let depth1 = zw1 & 0xff
            let depth2 = zw2 & 0xff
            return (weightOf1 &+ weightOf2) | (1 + max(depth1, depth2))
        }

        while true {
            var nNodes = Int32(alphaSize)
            var nHeap: Int32 = 0

            heap[0] = 0
            weight[0] = 0
            parent[0] = -2

            for i in 1...alphaSize {
                parent[i] = -1
                nHeap += 1
                heap[Int(nHeap)] = Int32(i)
                upHeap(nHeap, nHeap: nHeap)
            }

            while nHeap > 1 {
                let n1 = heap[1]
                heap[1] = heap[Int(nHeap)]
                nHeap -= 1
                downHeap(1, nHeap: nHeap)
                let n2 = heap[1]
                heap[1] = heap[Int(nHeap)]
                nHeap -= 1
                downHeap(1, nHeap: nHeap)
                nNodes += 1
                parent[Int(n1)] = nNodes
                parent[Int(n2)] = nNodes
                weight[Int(nNodes)] = addWeights(weight[Int(n1)], weight[Int(n2)])
                parent[Int(nNodes)] = -1
                nHeap += 1
                heap[Int(nHeap)] = nNodes
                upHeap(nHeap, nHeap: nHeap)
            }

            var tooLong = false
            for i in 1...alphaSize {
                var j: Int32 = 0
                var k = Int32(i)
                while parent[Int(k)] >= 0 {
                    k = parent[Int(k)]
                    j += 1
                }
                len[i - 1] = UInt8(j)
                if Int(j) > maxLen { tooLong = true }
            }

            if !tooLong { break }

            for i in 1...alphaSize {
                var j = weight[i] >> 8
                j = 1 + (j / 2)
                weight[i] = j << 8
            }
        }
        }}}
    }

    /// Port of `BZ2_hbAssignCodes`.
    static func assignCodes(
        code: inout [Int32],
        length: [UInt8],
        minLen: Int,
        maxLen: Int,
        alphaSize: Int
    ) {
        var vec: Int32 = 0
        for n in minLen...maxLen {
            for i in 0..<alphaSize {
                if Int(length[i]) == n {
                    code[i] = vec
                    vec += 1
                }
            }
            vec <<= 1
        }
    }

    /// Port of `BZ2_hbCreateDecodeTables`.
    static func createDecodeTables(
        limit: inout [Int32],
        base: inout [Int32],
        perm: inout [Int32],
        length: [UInt8],
        minLen: Int,
        maxLen: Int,
        alphaSize: Int
    ) {
        var pp = 0
        for i in minLen...maxLen {
            for j in 0..<alphaSize {
                if Int(length[j]) == i {
                    perm[pp] = Int32(j)
                    pp += 1
                }
            }
        }

        for i in 0..<BZip2Constants.maxCodeLen { base[i] = 0 }
        for i in 0..<alphaSize { base[Int(length[i]) + 1] += 1 }
        for i in 1..<BZip2Constants.maxCodeLen { base[i] += base[i - 1] }

        for i in 0..<BZip2Constants.maxCodeLen { limit[i] = 0 }
        var vec: Int32 = 0

        for i in minLen...maxLen {
            vec += (base[i + 1] - base[i])
            limit[i] = vec - 1
            vec <<= 1
        }
        var i = minLen + 1
        while i <= maxLen {
            base[i] = ((limit[i - 1] + 1) << 1) - base[i]
            i += 1
        }
    }
}
