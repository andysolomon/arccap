import Foundation

/// Streaming animated-GIF encoder in the LICEcap mold:
/// frames are appended incrementally to disk, identical frames are dropped
/// (their display time is folded into the previous frame's delay), and each
/// written frame is cropped to the rectangle that actually changed.
/// Every frame gets its own median-cut 256-color palette.
final class GIFEncoder {
    enum EncoderError: Error {
        case cannotCreateFile
        case dimensionMismatch
    }

    private let url: URL
    private var handle: FileHandle?
    private(set) var width = 0
    private(set) var height = 0

    /// Default delay applied to the final frame (seconds).
    private let defaultFrameDelay: Double

    // Pixels are stored as 0x00RRGGBB in host order (alpha masked off by the caller).
    private var pending: [UInt32]?
    private var pendingTS: Double = 0
    private var lastWritten: [UInt32]?
    private var delayCarry: Double = 0
    private var finished = false

    private var framesLock = NSLock()
    private var _framesWritten = 0
    var framesWritten: Int {
        framesLock.lock(); defer { framesLock.unlock() }
        return _framesWritten
    }

    // LZW string table, keyed by (prefixCode << 8 | nextByte). Reused across frames.
    private var lzwTable = [Int32](repeating: -1, count: 4096 * 256)

    init(url: URL, defaultFrameDelay: Double = 0.1) {
        self.url = url
        self.defaultFrameDelay = defaultFrameDelay
    }

    // MARK: - Public API (call from a single serial queue)

    func addFrame(_ pixels: [UInt32], width w: Int, height h: Int, at ts: Double) throws {
        guard !finished else { return }
        if handle == nil {
            try begin(width: w, height: h)
        }
        guard w == width, h == height else { throw EncoderError.dimensionMismatch }

        if let p = pending {
            if p == pixels { return } // unchanged; delay keeps accumulating
            try writePending(until: ts)
        }
        pending = pixels
        pendingTS = ts
    }

    /// Flush the pending frame, write the trailer, and close the file.
    /// Returns the number of frames written. If nothing was ever captured the
    /// (empty or unwritten) file is removed.
    @discardableResult
    func finish() throws -> Int {
        guard !finished else { return framesWritten }
        finished = true
        if pending != nil {
            try writePending(until: pendingTS + max(0.02, defaultFrameDelay))
        }
        if let handle {
            if framesWritten > 0 {
                try write(Data([0x3B])) // GIF trailer
            }
            try handle.close()
            self.handle = nil
        }
        if framesWritten == 0 {
            try? FileManager.default.removeItem(at: url)
        }
        return framesWritten
    }

    // MARK: - File setup

    private func begin(width w: Int, height h: Int) throws {
        width = w
        height = h
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let fh = try? FileHandle(forWritingTo: url) else {
            throw EncoderError.cannotCreateFile
        }
        handle = fh

        var head = Data("GIF89a".utf8)
        appendU16(&head, w)
        appendU16(&head, h)
        head.append(contentsOf: [0x70, 0x00, 0x00]) // no global color table
        // NETSCAPE2.0 application extension: loop forever
        head.append(contentsOf: [0x21, 0xFF, 0x0B])
        head.append(contentsOf: Array("NETSCAPE2.0".utf8))
        head.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
        try write(head)
    }

    // MARK: - Frame writing

    private func writePending(until ts: Double) throws {
        guard let frame = pending else { return }
        let elapsed = max(0, min(ts - pendingTS, 600)) + delayCarry
        var cs = Int((elapsed * 100).rounded())
        if cs < 2 { cs = 2 }
        if cs > 65535 { cs = 65535 }
        delayCarry = elapsed - Double(cs) / 100

        let rect = changedRect(frame, versus: lastWritten)
        try encodeFrame(frame, rect: rect, delayCS: cs)
        lastWritten = frame
        framesLock.lock()
        _framesWritten += 1
        framesLock.unlock()
    }

    private struct IntRect { var x: Int; var y: Int; var w: Int; var h: Int }

    /// Bounding box of pixels that differ from the previously written frame.
    private func changedRect(_ frame: [UInt32], versus prev: [UInt32]?) -> IntRect {
        guard let prev else { return IntRect(x: 0, y: 0, w: width, h: height) }
        var minRow = -1, maxRow = -1
        frame.withUnsafeBufferPointer { fp in
            prev.withUnsafeBufferPointer { pp in
                for row in 0..<height {
                    if memcmp(fp.baseAddress! + row * width, pp.baseAddress! + row * width, width * 4) != 0 {
                        if minRow < 0 { minRow = row }
                        maxRow = row
                    }
                }
            }
        }
        guard minRow >= 0 else {
            // Shouldn't happen (dedup guarantees a difference), but emit a 1x1 frame if it does.
            return IntRect(x: 0, y: 0, w: 1, h: 1)
        }
        var minCol = width, maxCol = -1
        frame.withUnsafeBufferPointer { fp in
            prev.withUnsafeBufferPointer { pp in
                for row in minRow...maxRow {
                    let f = fp.baseAddress! + row * width
                    let p = pp.baseAddress! + row * width
                    var lo = 0
                    while lo < minCol && f[lo] == p[lo] { lo += 1 }
                    if lo < minCol { minCol = lo }
                    var hi = width - 1
                    while hi > maxCol && f[hi] == p[hi] { hi -= 1 }
                    if hi > maxCol { maxCol = hi }
                }
            }
        }
        if maxCol < minCol { minCol = 0; maxCol = 0 }
        return IntRect(x: minCol, y: minRow, w: maxCol - minCol + 1, h: maxRow - minRow + 1)
    }

    private func encodeFrame(_ frame: [UInt32], rect: IntRect, delayCS: Int) throws {
        // 1. Histogram of the changed region at RGB555 resolution.
        var hist = [Int32](repeating: 0, count: 32768)
        frame.withUnsafeBufferPointer { fp in
            for row in rect.y..<(rect.y + rect.h) {
                let p = fp.baseAddress! + row * width
                for col in rect.x..<(rect.x + rect.w) {
                    hist[binKey(p[col])] += 1
                }
            }
        }

        // 2. Median-cut quantization over occupied bins.
        let (palette, lut) = medianCut(hist: hist)
        let palBits = max(1, ceilLog2(palette.count))
        let tableSize = 1 << palBits

        // 3. Map pixels of the region to palette indices.
        var indices = [UInt8](repeating: 0, count: rect.w * rect.h)
        frame.withUnsafeBufferPointer { fp in
            indices.withUnsafeMutableBufferPointer { ip in
                var o = 0
                for row in rect.y..<(rect.y + rect.h) {
                    let p = fp.baseAddress! + row * width
                    for col in rect.x..<(rect.x + rect.w) {
                        ip[o] = lut[binKey(p[col])]
                        o += 1
                    }
                }
            }
        }

        // 4. Emit graphic control extension + image descriptor + local palette + LZW data.
        var out = Data()
        out.reserveCapacity(indices.count / 2 + tableSize * 3 + 64)
        out.append(contentsOf: [0x21, 0xF9, 0x04, 0x04]) // GCE, disposal: do not dispose
        out.append(UInt8(delayCS & 0xFF))
        out.append(UInt8((delayCS >> 8) & 0xFF))
        out.append(contentsOf: [0x00, 0x00]) // no transparency, terminator
        out.append(0x2C)
        appendU16(&out, rect.x)
        appendU16(&out, rect.y)
        appendU16(&out, rect.w)
        appendU16(&out, rect.h)
        out.append(0x80 | UInt8(palBits - 1)) // local color table follows
        for i in 0..<tableSize {
            if i < palette.count {
                let (r, g, b) = palette[i]
                out.append(r); out.append(g); out.append(b)
            } else {
                out.append(contentsOf: [0, 0, 0])
            }
        }
        lzwEncode(indices, palBits: palBits, into: &out)
        try write(out)
    }

    // MARK: - Quantization

    @inline(__always)
    private func binKey(_ v: UInt32) -> Int {
        // Pixel layout: 0x00RRGGBB
        let r = Int((v >> 19) & 0x1F)
        let g = Int((v >> 11) & 0x1F)
        let b = Int((v >> 3) & 0x1F)
        return (r << 10) | (g << 5) | b
    }

    private struct Bin {
        var r: Int32; var g: Int32; var b: Int32
        var count: Int32; var key: Int32
    }

    /// Returns (palette of up to 256 RGB colors, lookup table from RGB555 bin -> palette index).
    private func medianCut(hist: [Int32]) -> ([(UInt8, UInt8, UInt8)], [UInt8]) {
        var bins: [Bin] = []
        bins.reserveCapacity(4096)
        for key in 0..<32768 where hist[key] > 0 {
            bins.append(Bin(r: Int32((key >> 10) & 0x1F),
                            g: Int32((key >> 5) & 0x1F),
                            b: Int32(key & 0x1F),
                            count: hist[key],
                            key: Int32(key)))
        }
        var lut = [UInt8](repeating: 0, count: 32768)
        if bins.isEmpty { return ([(0, 0, 0)], lut) }

        struct Box { var lo: Int; var hi: Int; var pixels: Int64 } // [lo, hi) into bins
        var boxes = [Box(lo: 0, hi: bins.count, pixels: bins.reduce(Int64(0)) { $0 + Int64($1.count) })]

        while boxes.count < 256 {
            // Split the box holding the most pixels that still spans more than one bin.
            var bestIdx = -1
            var bestPixels: Int64 = 0
            for (i, box) in boxes.enumerated() where box.hi - box.lo > 1 && box.pixels > bestPixels {
                bestPixels = box.pixels
                bestIdx = i
            }
            guard bestIdx >= 0 else { break }
            let box = boxes[bestIdx]

            // Find channel with the largest range in this box.
            var rMin: Int32 = 31, rMax: Int32 = 0, gMin: Int32 = 31, gMax: Int32 = 0, bMin: Int32 = 31, bMax: Int32 = 0
            for i in box.lo..<box.hi {
                let bin = bins[i]
                rMin = min(rMin, bin.r); rMax = max(rMax, bin.r)
                gMin = min(gMin, bin.g); gMax = max(gMax, bin.g)
                bMin = min(bMin, bin.b); bMax = max(bMax, bin.b)
            }
            let rRange = rMax - rMin, gRange = gMax - gMin, bRange = bMax - bMin
            if rRange >= gRange && rRange >= bRange {
                bins[box.lo..<box.hi].sort { $0.r < $1.r }
            } else if gRange >= bRange {
                bins[box.lo..<box.hi].sort { $0.g < $1.g }
            } else {
                bins[box.lo..<box.hi].sort { $0.b < $1.b }
            }

            // Split at the weighted median.
            let half = box.pixels / 2
            var cum: Int64 = 0
            var split = box.lo
            for i in box.lo..<box.hi {
                cum += Int64(bins[i].count)
                if cum >= half { split = i + 1; break }
            }
            split = max(box.lo + 1, min(split, box.hi - 1))
            var loPixels: Int64 = 0
            for i in box.lo..<split { loPixels += Int64(bins[i].count) }
            boxes[bestIdx] = Box(lo: box.lo, hi: split, pixels: loPixels)
            boxes.append(Box(lo: split, hi: box.hi, pixels: box.pixels - loPixels))
        }

        var palette: [(UInt8, UInt8, UInt8)] = []
        palette.reserveCapacity(boxes.count)
        for box in boxes {
            var rSum: Int64 = 0, gSum: Int64 = 0, bSum: Int64 = 0, n: Int64 = 0
            for i in box.lo..<box.hi {
                let bin = bins[i]
                let c = Int64(bin.count)
                rSum += Int64(bin.r) * c; gSum += Int64(bin.g) * c; bSum += Int64(bin.b) * c
                n += c
            }
            let r5 = UInt8(rSum / max(1, n)), g5 = UInt8(gSum / max(1, n)), b5 = UInt8(bSum / max(1, n))
            let idx = UInt8(palette.count)
            palette.append(((r5 << 3) | (r5 >> 2), (g5 << 3) | (g5 >> 2), (b5 << 3) | (b5 >> 2)))
            for i in box.lo..<box.hi {
                lut[Int(bins[i].key)] = idx
            }
        }
        return (palette, lut)
    }

    private func ceilLog2(_ n: Int) -> Int {
        var bits = 0
        while (1 << bits) < n { bits += 1 }
        return max(1, bits)
    }

    // MARK: - LZW (ported from the classic Poskanzer GIF encoder logic)

    private func lzwEncode(_ indices: [UInt8], palBits: Int, into out: inout Data) {
        let minCodeSize = max(2, palBits)
        out.append(UInt8(minCodeSize))

        let clearCode = 1 << minCodeSize
        let endCode = clearCode + 1
        let initBits = minCodeSize + 1

        var curBits = initBits
        var maxCode = (1 << curBits) - 1
        var freeEnt = clearCode + 2
        var clearFlag = false

        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var block = [UInt8]()
        block.reserveCapacity(256)
        var body = [UInt8]()
        body.reserveCapacity(indices.count / 2 + 16)

        func flushBlock() {
            guard !block.isEmpty else { return }
            body.append(UInt8(block.count))
            body.append(contentsOf: block)
            block.removeAll(keepingCapacity: true)
        }
        func putByte(_ b: UInt8) {
            block.append(b)
            if block.count == 255 { flushBlock() }
        }
        func output(_ code: Int) {
            bitBuffer |= UInt32(code) << bitCount
            bitCount += curBits
            while bitCount >= 8 {
                putByte(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
            }
            if clearFlag {
                curBits = initBits
                maxCode = (1 << curBits) - 1
                clearFlag = false
            } else if freeEnt > maxCode {
                curBits += 1
                maxCode = curBits == 12 ? 4096 : (1 << curBits) - 1
            }
        }
        func resetTable() {
            lzwTable.withUnsafeMutableBufferPointer { p in
                _ = memset(p.baseAddress!, 0xFF, p.count * MemoryLayout<Int32>.size)
            }
        }

        resetTable()
        output(clearCode)

        var ent = -1
        indices.withUnsafeBufferPointer { ip in
            for i in 0..<ip.count {
                let k = Int(ip[i])
                if ent < 0 { ent = k; continue }
                let key = (ent << 8) | k
                let found = lzwTable[key]
                if found >= 0 {
                    ent = Int(found)
                    continue
                }
                output(ent)
                if freeEnt < 4096 {
                    lzwTable[key] = Int32(freeEnt)
                    freeEnt += 1
                } else {
                    // Order matters: clearFlag must be set before emitting the
                    // clear code so the code width resets for the very next code
                    // (the clear code itself still goes out at the old width).
                    resetTable()
                    freeEnt = clearCode + 2
                    clearFlag = true
                    output(clearCode)
                }
                ent = k
            }
        }
        if ent >= 0 { output(ent) }
        output(endCode)
        if bitCount > 0 {
            putByte(UInt8(bitBuffer & 0xFF))
        }
        flushBlock()
        body.append(0x00) // block terminator

        out.append(contentsOf: body)
    }

    // MARK: - Helpers

    private func appendU16(_ data: inout Data, _ v: Int) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    private func write(_ data: Data) throws {
        try handle?.write(contentsOf: data)
    }
}
