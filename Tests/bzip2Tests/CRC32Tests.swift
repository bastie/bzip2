// Copyright (c) 2026 Sebastian Ritter. Ported from bzip2.
// Original bzip2 Copyright (c) 1996-2019 Julian R Seward. All rights reserved.
// Licensed under the terms of the bzip2 license (see LICENSE file).

import Testing
@testable import BZip2Core

@Suite("CRC32", .serialized)
struct CRC32Tests {

    @Test("empty input")
    func emptyInput() {
        let crc = BZip2CRC32()
        #expect(crc.finalized() == 0x0000_0000)
    }

    @Test("known vector: ASCII '123456789' -> CRC-32/BZIP2 = 0xFC891918")
    func asciiVector() {
        // This is the standard CRC-32/BZIP2 check value (catalogued by the
        // reveng CRC catalogue) and is independent of any bzip2 source file,
        // so it's a good sanity check for the table generation + update loop.
        var crc = BZip2CRC32()
        for b in "123456789".utf8 { crc.update(b) }
        #expect(crc.finalized() == 0xFC89_1918)
    }
}
