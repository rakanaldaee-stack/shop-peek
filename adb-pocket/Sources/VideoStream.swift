import AVFoundation
import Foundation
import UIKit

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

final class VideoLayerView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        display.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Shows a device's screen: live video when it can, repeated screenshots when it can't.
@MainActor
final class ScreenStream: ObservableObject {
    enum Mode { case starting, video, screenshots }

    @Published private(set) var mode = Mode.starting
    @Published private(set) var picture: UIImage?
    /// The device's screen size right now, in its own pixels.
    @Published private(set) var size = CGSize(width: 1080, height: 1920)
    @Published private(set) var errorText: String?

    let view = VideoLayerView()
    private var task: Task<Void, Never>?
    private var stream: AdbStream?

    func start(_ connection: AdbConnection) {
        stop()
        mode = .starting
        errorText = nil
        task = Task { [weak self] in await self?.run(connection) }
    }

    func stop() {
        task?.cancel()
        task = nil
        stream?.cancel()
        stream = nil
    }

    private func run(_ connection: AdbConnection) async {
        await updateSize(connection)
        let sizeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled, let self else { return }
                let old = self.size
                await self.updateSize(connection)
                // The device rotated: restart the video in the new shape.
                if old != self.size, !Task.isCancelled { self.stream?.cancel() }
            }
        }
        defer { sizeWatch.cancel() }

        var failures = 0
        while !Task.isCancelled, connection.isAlive, failures < 2 {
            let began = Date()
            let frames = await playVideo(connection)
            if Task.isCancelled { return }
            if frames == 0 {
                failures += 1
            } else {
                failures = 0
                // Never spin if the device keeps ending the video early.
                if Date().timeIntervalSince(began) < 1 { try? await Task.sleep(nanoseconds: 500_000_000) }
            }
        }
        await playScreenshots(connection)
    }

    private func updateSize(_ connection: AdbConnection) async {
        // cur= follows rotation. wm size is the fallback and doesn't.
        let text = (try? await connection.shell("dumpsys window displays | grep -m1 cur=; wm size", timeout: 8000)) ?? ""
        let patterns = ["cur=([0-9]+)x([0-9]+)", "Override size: ([0-9]+)x([0-9]+)", "Physical size: ([0-9]+)x([0-9]+)"]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let width = Range(match.range(at: 1), in: text).flatMap({ Double(text[$0]) }),
                  let height = Range(match.range(at: 2), in: text).flatMap({ Double(text[$0]) }),
                  width > 0, height > 0 else { continue }
            let new = CGSize(width: width, height: height)
            if new != size { size = new }
            return
        }
    }

    private func playVideo(_ connection: AdbConnection) async -> Int {
        let scale = min(1, 1280 / max(size.width, size.height))
        let width = max(16, Int(size.width * scale) / 16 * 16)
        let height = max(16, Int(size.height * scale) / 16 * 16)
        let service = "exec:screenrecord --output-format=h264 --size \(width)x\(height) --bit-rate 6000000 --time-limit 180 -"
        guard let opened = try? await connection.open(service) else { return 0 }
        if Task.isCancelled { return 0 }
        stream = opened
        let layer = view.display
        layer.flush()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                let count = Self.pump(opened, into: layer) {
                    Task { @MainActor in self?.mode = .video }
                }
                continuation.resume(returning: count)
            }
        }
    }

    nonisolated private static func pump(
        _ stream: AdbStream, into layer: AVSampleBufferDisplayLayer, onFirstFrame: @escaping () -> Void
    ) -> Int {
        var splitter = H264Splitter()
        var format: CMVideoFormatDescription?
        var formatSource: [UInt8] = []
        var shown = 0
        var quiet = 0
        while true {
            let frames: [H264Splitter.Frame]
            switch stream.readNow(timeout: 90) {
            case .data(let bytes):
                quiet = 0
                frames = splitter.feed(bytes)
            case .idle:
                quiet += 1
                // Nothing at all for eight seconds means this device can't record.
                if shown == 0, quiet > 90 {
                    stream.cancel()
                    return 0
                }
                frames = quiet == 1 ? splitter.flush() : []
            case .end:
                return shown
            }
            for frame in frames {
                if frame.isKey, !splitter.sps.isEmpty, !splitter.pps.isEmpty, formatSource != splitter.sps + splitter.pps {
                    format = makeFormat(sps: splitter.sps, pps: splitter.pps)
                    formatSource = splitter.sps + splitter.pps
                }
                guard let format, let sample = makeSample(frame, format: format) else { continue }
                if layer.status == .failed {
                    // A new recording starts with a full picture, which the player needs to recover.
                    layer.flush()
                    stream.cancel()
                    return shown
                }
                layer.enqueue(sample)
                shown += 1
                if shown == 1 { onFirstFrame() }
            }
        }
    }

    nonisolated private static func makeFormat(sps: [UInt8], pps: [UInt8]) -> CMVideoFormatDescription? {
        var format: CMVideoFormatDescription?
        sps.withUnsafeBufferPointer { spsBytes in
            pps.withUnsafeBufferPointer { ppsBytes in
                guard let first = spsBytes.baseAddress, let second = ppsBytes.baseAddress else { return }
                let pointers = [first, second]
                let sizes = [sps.count, pps.count]
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format
                )
            }
        }
        return format
    }

    nonisolated private static func makeSample(_ frame: H264Splitter.Frame, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(frame.units.reduce(0) { $0 + $1.count + 4 })
        for unit in frame.units {
            let size = UInt32(unit.count)
            bytes += [UInt8(size >> 24), UInt8(size >> 16 & 255), UInt8(size >> 8 & 255), UInt8(size & 255)]
            bytes += unit
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        guard CMBlockBufferReplaceDataBytes(
            with: bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count
        ) == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = list.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as NSString] = true
            first[kCMSampleAttachmentKey_NotSync as NSString] = !frame.isKey
        }
        return sample
    }

    private func playScreenshots(_ connection: AdbConnection) async {
        var failures = 0
        while !Task.isCancelled, connection.isAlive {
            if let data = try? await connection.data("exec:screencap -p", timeout: 15000), let image = UIImage(data: data) {
                if Task.isCancelled { return }
                picture = await image.byPreparingThumbnail(ofSize: Self.fit(image.size)) ?? image
                mode = .screenshots
                failures = 0
            } else {
                failures += 1
                if failures > 3 {
                    errorText = "This device won't share its screen."
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private static func fit(_ size: CGSize) -> CGSize {
        let scale = min(1, 1280 / max(size.width, size.height))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}
