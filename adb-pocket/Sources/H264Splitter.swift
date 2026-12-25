/// Splits a raw H.264 stream into frames.
struct H264Splitter {
    struct Frame {
        var units: [[UInt8]]
        var isKey: Bool
    }

    private var buffer: [UInt8] = []
    private var scanned = 0
    private var frame: Frame?
    private(set) var sps: [UInt8] = []
    private(set) var pps: [UInt8] = []

    mutating func feed(_ bytes: [UInt8]) -> [Frame] {
        buffer += bytes
        var frames: [Frame] = []
        // Three bytes past the next marker tell whether that unit continues this frame.
        while let next = nextMarker(), next + 5 <= buffer.count {
            let unit = trimmed(0..<next)
            buffer.removeFirst(next + 3)
            scanned = 0
            take(unit)
            if frame != nil, !continuesFrame(at: 0) { finish(into: &frames) }
        }
        return frames
    }

    /// Call after a quiet moment: the last unit is complete even though nothing follows it.
    mutating func flush() -> [Frame] {
        var frames: [Frame] = []
        if buffer.count > 4, nextMarker() == nil {
            take(trimmed(0..<buffer.count))
            buffer = []
            scanned = 0
        }
        finish(into: &frames)
        return frames
    }

    private mutating func finish(into frames: inout [Frame]) {
        if let done = frame { frames.append(done) }
        frame = nil
    }

    private mutating func nextMarker() -> Int? {
        var index = scanned
        let last = buffer.count - 3
        let position: Int? = buffer.withUnsafeBufferPointer { bytes in
            while index <= last {
                if bytes[index + 2] > 1 {
                    index += 3
                } else if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                    return index
                } else {
                    index += 1
                }
            }
            return nil
        }
        scanned = position ?? max(0, last)
        return position
    }

    /// Drops the zero bytes that may pad the end of a unit.
    private func trimmed(_ range: Range<Int>) -> [UInt8] {
        var end = range.upperBound
        while end > range.lowerBound, buffer[end - 1] == 0 { end -= 1 }
        return Array(buffer[range.lowerBound..<end])
    }

    private func continuesFrame(at index: Int) -> Bool {
        let type = buffer[index] & 0x1f
        // The first bit of a slice is set when it starts a new picture.
        return (type == 1 || type == 5) && buffer[index + 1] & 0x80 == 0
    }

    private mutating func take(_ unit: [UInt8]) {
        guard let first = unit.first else { return }
        switch first & 0x1f {
        case 7: sps = unit
        case 8: pps = unit
        case 1, 5:
            if frame == nil { frame = Frame(units: [], isKey: first & 0x1f == 5) }
            frame?.units.append(unit)
        default: break
        }
    }
}
