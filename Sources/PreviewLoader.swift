import Foundation

/// Finds the picture for the pointer on the timeline.
///
/// While the pointer moves, it gives the nearest picture that it has, and it reads the keyframe before
/// the pointer when that is nearer. When the pointer rests, it reads the exact frame.
/// One read runs at a time.
final class PreviewLoader {
    /// The pointer rests when it does not move for this time.
    private static let rest: TimeInterval = 0.1
    /// Enough for about 35 pictures at 2x.
    private static let budget = 8 * 1024 * 1024
    private static let idleInterval: TimeInterval = 10

    /// Gets the best picture for the pointer, each time that there is a better one.
    var onPicture: ((Thumbnail) -> Void)?

    private let url: URL
    private var index: FrameIndex?
    private var hasStarted = false
    private var reader: FrameReader?
    /// The pictures by frame start.
    private var pictures: [Double: Thumbnail] = [:]
    /// The size of the pictures in pixels.
    private var size = CGSize.zero

    private var pointer: Double?
    private var isResting = false
    private var restTimer: Timer?
    private var idleTimer: Timer?
    private var read: (time: Double, exact: Bool, task: Task<Void, Never>)?

    init(url: URL) { self.url = url }

    func start(index: FrameIndex?) {
        self.index = index
        hasStarted = true
        load()
    }

    /// The pointer is at `time`. `size` is the size of the picture in pixels.
    func move(to time: Double, size: CGSize) {
        guard time != pointer else { return }
        if size != self.size { release() }
        self.size = size
        pointer = time
        idleTimer?.invalidate()
        isResting = false
        restTimer?.invalidate()
        restTimer = .scheduledTimer(withTimeInterval: Self.rest, repeats: false) { [weak self] _ in
            self?.isResting = true
            self?.load()
        }
        // A keyframe read is short, so it can finish. If each move stopped it, a moving pointer would show nothing.
        if let read, read.exact, exactTime(read.time) != exactTime(time) { cancelRead() }
        if let best { onPicture?(best) }
        load()
    }

    /// The pointer left the timeline. The pictures stay for a while, because it often comes back.
    func stop() {
        guard pointer != nil else { return }
        pointer = nil
        restTimer?.invalidate()
        cancelRead()
        idleTimer = .scheduledTimer(withTimeInterval: Self.idleInterval, repeats: false) { [weak self] _ in self?.release() }
    }

    /// Give back the pictures, the decoder, and the hidden mpv instance. The next move makes them again.
    func release() {
        idleTimer?.invalidate()
        cancelRead()
        pictures = [:]
        reader = nil
    }

    /// The start of the frame at `time`. Without a frame index, only a read can tell.
    private func exactTime(_ time: Double) -> Double {
        index.map { $0.times[$0.frame(at: time)] } ?? time
    }

    /// The exact frame for the pointer, or the nearest picture.
    private var best: Thumbnail? {
        guard let pointer else { return nil }
        return pictures[exactTime(pointer)] ?? pictures.values.min { abs($0.time - pointer) < abs($1.time - pointer) }
    }

    private func load() {
        guard hasStarted, read == nil, let pointer, pictures[exactTime(pointer)] == nil else { return }
        let reader = reader ?? FrameReader(url: url, index: index)
        self.reader = reader
        let exact = isResting, size = size
        let distance = best.map { abs($0.time - pointer) } ?? .infinity
        read = (pointer, exact, Task { @MainActor [weak self] in
            let picture = try? await reader.picture(at: pointer, exact: exact, nearerThan: distance, fitting: size)
            guard !Task.isCancelled, let self else { return }
            read = nil
            if let picture {
                pictures[picture.time] = picture
                trim(around: pointer)
                // The exact frame is right even when another picture is nearer.
                if let shown = exact ? picture : best { onPicture?(shown) }
            }
            // The pointer moved or came to rest during the read.
            if self.pointer != pointer || isResting != exact { load() }
        })
    }

    /// Remove the pictures that are farthest from the pointer.
    private func trim(around pointer: Double) {
        var bytes = pictures.values.reduce(0) { $0 + $1.byteCount }
        while bytes > Self.budget, let far = pictures.values.max(by: { abs($0.time - pointer) < abs($1.time - pointer) }) {
            pictures[far.time] = nil
            bytes -= far.byteCount
        }
    }

    private func cancelRead() {
        read?.task.cancel()
        read = nil
    }
}
