import Foundation

// Feeds sample streams in random pieces and checks that every frame comes out whole.
func reference(_ bytes: [UInt8]) -> [[UInt8]] {
    var marks: [Int] = []
    var i = 0
    while i + 2 < bytes.count {
        if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 { marks.append(i + 3); i += 3 } else { i += 1 }
    }
    return marks.enumerated().map { index, start in
        var end = index + 1 < marks.count ? marks[index + 1] - 3 : bytes.count
        while end > start, bytes[end - 1] == 0 { end -= 1 }
        return Array(bytes[start..<end])
    }
}

var generator = SystemRandomNumberGenerator()
for path in CommandLine.arguments.dropFirst() {
    let bytes = [UInt8](FileManager.default.contents(atPath: path)!)
    let slices = reference(bytes).filter { [1, 5].contains($0[0] & 31) }
    let pictures = slices.filter { $0[1] & 0x80 != 0 }.count
    for largest in [1, 7, 500, 60000] {
        var splitter = H264Splitter()
        var frames: [H264Splitter.Frame] = []
        var at = 0
        while at < bytes.count {
            let size = min(Int.random(in: 1...largest, using: &generator), bytes.count - at)
            frames += splitter.feed(Array(bytes[at..<at + size]))
            at += size
        }
        frames += splitter.flush()
        precondition(frames.flatMap { $0.units } == slices, "\(path): slices differ")
        precondition(frames.count == pictures, "\(path): \(frames.count) frames, expected \(pictures)")
        precondition(frames[0].isKey && !splitter.sps.isEmpty && !splitter.pps.isEmpty)
    }
    print("PASS \(path): \(pictures) pictures, \(slices.count) slices")
}
