import AVFoundation
import CoreImage
import VideoToolbox

/// A small decoded frame for the frame strip and the change search.
struct Thumbnail {
    /// The frame start in mpv playback time.
    let time: Double
    let image: CGImage
    /// A tiny grayscale copy of the frame. It finds frames that differ from the frame before.
    let signature: [UInt8]

    var byteCount: Int { image.bytesPerRow * image.height + signature.count }

    /// True when the two frames look different. Compression noise does not count.
    func differs(from other: Thumbnail) -> Bool {
        guard signature.count == other.signature.count else { return true }
        return zip(signature, other.signature).contains { abs(Int($0) - Int($1)) > 12 }
    }
}

/// Decodes runs of consecutive frames in the background.
///
/// When a frame index exists (MP4 and MOV), AVFoundation decodes the frames in order.
/// For other files, a hidden mpv instance steps from frame to frame.
/// One read decodes at a time. The next one waits until a canceled read stops.
final class FrameReader {
    private let url: URL
    private let index: FrameIndex?
    private let asset: AVURLAsset
    private let video: Task<VideoTrack?, Never>
    private let queue = DispatchQueue(label: "Reel.FrameReader", qos: .userInitiated)

    init(url: URL, index: FrameIndex?) {
        self.url = url
        self.index = index
        let asset = AVURLAsset(url: url)
        self.asset = asset
        video = Task { await VideoTrack.load(asset) }
    }

    /// The frames in `range`, scaled to fit in `size` pixels, but not more than `count`.
    /// The stream ends early at the end of the file. Cancel the task that reads it to stop decoding.
    func frames(in range: FrameRange, count: Int = .max, fitting size: CGSize) -> AsyncThrowingStream<Thumbnail, Error> {
        let url = url, index = index, asset = asset, video = video, queue = queue
        return AsyncThrowingStream { continuation in
            let stop = StopFlag()
            let task = Task {
                let track = index == nil ? nil : await video.value
                queue.async {
                    guard !stop.isSet else { return }
                    do {
                        if let index, let track {
                            try Self.decode(asset, track, index, range, count: count, fitting: size, stop: stop) {
                                continuation.yield($0)
                            }
                        } else if index == nil {
                            try Self.step(url, range, count: count, fitting: size, stop: stop) { continuation.yield($0) }
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                stop.set()
                task.cancel()
            }
        }
    }

    /// Decodes the frames in order with one pass from the keyframe before them.
    /// A request per frame (AVAssetImageGenerator) decodes from the keyframe again for each frame,
    /// and that is about ten times slower in files with keyframes far apart.
    private static func decode(_ asset: AVAsset, _ video: VideoTrack, _ index: FrameIndex, _ range: FrameRange, count: Int,
                               fitting size: CGSize, stop: StopFlag, yield: (Thumbnail) -> Void) throws {
        // The decoder scales before the rotation, so a quarter turn swaps the width and the height.
        let shown = video.isQuarterTurn ? CGSize(width: video.size.height, height: video.size.width) : video.size
        let scale = min(1, size.width / shown.width, size.height / shown.height)
        let width = max(2, Int(video.size.width * scale)), height = max(2, Int(video.size.height * scale))

        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        guard let session else { throw CocoaError(.fileReadUnknown) }
        defer { VTPixelTransferSessionInvalidate(session) }

        let reader = try AVAssetReader(asset: asset)
        // The native pixel format, so only the frames that the caller wants pay for a conversion.
        let output = AVAssetReaderTrackOutput(track: video.track, outputSettings: [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        // The reader can return an extra sample at the start of the range that shows the frame before.
        // Start one frame early, so that sample and the frame before are both skipped.
        let before = index.times[max(index.frame(at: range.start) - 1, 0)] + index.assetOffset
        // Start at the keyframe. The decoder needs those frames anyway, and the loop can stop at each one.
        // Without them, the first sample of a 4K file can block for half a second.
        let start = min(video.keyframe(before: before), before)
        // The range can move while the read runs, so the loop finds the end and not the reader.
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1_000_000), end: .positiveInfinity)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }

        var made = 0
        while !stop.isSet, made < count, let sample = output.copyNextSampleBuffer() {
            let time = index.times[index.frame(at: CMSampleBufferGetPresentationTimeStamp(sample).seconds - index.assetOffset)]
            let place = range.advance(to: time)
            if place == .after { break }
            guard place == .inside, let source = CMSampleBufferGetImageBuffer(sample),
                  let buffer = resize(source, width: width, height: height, with: session) else { continue }
            let image = CIImage(cvPixelBuffer: buffer).oriented(video.orientation)
            guard let cgImage = context.createCGImage(image, from: image.extent) else { continue }
            yield(Thumbnail(time: time, image: cgImage, signature: signature(of: cgImage)))
            made += 1
            if range.isDone { break }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
    }

    private static func resize(_ source: CVPixelBuffer, width: Int, height: Int,
                               with session: VTPixelTransferSession) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer, VTPixelTransferSessionTransferImage(session, from: source, to: buffer) == noErr else { return nil }
        return buffer
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Steps through the frames from the one that mpv shows at the start of the range.
    private static func step(_ url: URL, _ range: FrameRange, count: Int, fitting size: CGSize, stop: StopFlag,
                             yield: (Thumbnail) -> Void) throws {
        let session = try MPVSession(source: url, start: range.start)
        defer { session.close() }
        var made = 0
        while !stop.isSet, let position = session.position, let frame = session.screenshot(),
              let image = scale(frame, fitting: size) {
            _ = range.advance(to: position)
            yield(Thumbnail(time: position, image: image, signature: signature(of: image)))
            made += 1
            if made == count || range.isDone || !session.stepForward(from: position) { break }
        }
    }

    private static func scale(_ image: CGImage, fitting size: CGSize) -> CGImage? {
        let scale = min(1, size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// A 96-pixel-wide grayscale copy. At this size, one pixel averages a block of about 20 × 20
    /// pixels of a 1080p frame. A moved cursor or a blinking caret changes it, and encoder noise does not.
    private static func signature(of image: CGImage) -> [UInt8] {
        let width = 96
        let height = max(1, min(96, Int((Double(width) * Double(image.height) / Double(image.width)).rounded())))
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }
}

/// The video track and how to turn its frames upright.
private struct VideoTrack: @unchecked Sendable {
    let track: AVAssetTrack
    let size: CGSize
    let orientation: CGImagePropertyOrientation
    /// Add this to an asset time to get the media time that sample cursors use.
    let mediaOffset: Double

    var isQuarterTurn: Bool { [.left, .right, .leftMirrored, .rightMirrored].contains(orientation) }

    static func load(_ asset: AVAsset) async -> VideoTrack? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let edit = ((try? await track.load(.segments)) ?? []).first { !$0.isEmpty }?.timeMapping
        return VideoTrack(track: track, size: size, orientation: orientation(of: transform),
                          mediaOffset: edit.map { ($0.source.start - $0.target.start).seconds } ?? 0)
    }

    /// The asset time of the last keyframe at or before an asset time. It is a hint for where to start:
    /// with more than one edit it can be wrong, and then the reader only decodes more frames.
    func keyframe(before time: Double) -> Double {
        let media = CMTime(seconds: time + mediaOffset, preferredTimescale: 1_000_000)
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: media) else { return time }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue,
              !cursor.currentSampleSyncInfo.sampleIsPartialSync.boolValue,
              cursor.stepInDecodeOrder(byCount: -1) == -1 {}
        return cursor.presentationTimeStamp.seconds - mediaOffset
    }

    /// Phones store portrait video as landscape frames with a rotation in the track transform.
    private static func orientation(of t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a, t.b, t.c, t.d) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        default: return .up
        }
    }
}

/// The times of the frames that a read has to produce. The owner can move the range while the read runs,
/// because the decoder is often still on its way there from the keyframe.
final class FrameRange: @unchecked Sendable {
    enum Place { case before, inside, after }

    /// Where the read starts to decode.
    let start: Double
    private let lock = NSLock()
    private var wanted: ClosedRange<Double>
    private var done = false
    /// The time of the last frame that reached the owner, or that the decoder left out.
    private var passed = -Double.infinity

    init(_ wanted: ClosedRange<Double>) {
        start = wanted.lowerBound
        self.wanted = wanted
    }

    /// True for a frame that the read still has to deliver.
    func isAhead(_ time: Double) -> Bool {
        lock.withLock { time > passed && time <= wanted.upperBound }
    }

    func deliver(_ time: Double) { lock.withLock { passed = max(passed, time) } }

    /// Does nothing after the read passed the end of the range, because it decodes no more frames.
    func move(to range: ClosedRange<Double>) { lock.withLock { if !done { wanted = range } } }

    /// True after the read decoded the last frame of the range. It stays false when the file ends first.
    var isDone: Bool { lock.withLock { done } }

    /// The read decoded the frame at `time`.
    func advance(to time: Double) -> Place {
        lock.withLock {
            done = time >= wanted.upperBound - 0.0005
            if time > wanted.upperBound + 0.0005 { return .after }
            guard time < wanted.lowerBound - 0.0005 else { return .inside }
            passed = time
            return .before
        }
    }
}

/// A stop request that a background thread can read: the reader stopped listening, or the user canceled.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
