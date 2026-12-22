import AppKit

/// Frame-level navigation: the frame strip, frame steps, skimming, the change search, and in and out marks.
///
/// With a frame index (MP4 and MOV), each step is an exact seek to the frame start time. Steps
/// accumulate before mpv shows the frame, so fast scrolls do not lose steps. Without an index,
/// steps use mpv frame stepping, and the strip comes from a hidden mpv instance.
final class FrameNavigator {
    let strip = FrameStripView()

    var index: FrameIndex? {
        didSet {
            reader = FrameReader(url: url, index: index)
            searchReader = FrameReader(url: url, index: index)
            strip.frameCount = index?.count
            removeThumbnails()
            marksChanged()
            refresh()
        }
    }

    /// True while the strip is on screen.
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            resetIdleTimer()
            if isActive {
                refresh()
            } else {
                cancelRead()
                trim(idle: true)
                skimOrigin = nil
                strip.clearHover()
            }
        }
    }

    private(set) var inPoint: Double?
    private(set) var outPoint: Double?

    /// Shows a short status text, or removes it (nil).
    var onStatus: ((String?) -> Void)?
    var onMarksChange: (() -> Void)?

    private let url: URL
    private let player: MPVPlayer
    private var reader: FrameReader
    /// The change search has its own reader, so a long search does not hold up the strip.
    private var searchReader: FrameReader

    private static let thumbnailBudget = 16 * 1024 * 1024
    private var thumbnailBytes = 0
    private static let idleInterval: TimeInterval = 10
    private var idleTimer: Timer?

    /// Strip thumbnails by frame number, when a frame index exists.
    private var cache: [Int: Thumbnail] = [:]
    /// Consecutive frames around the current frame, when no frame index exists.
    private var decoded: [Thumbnail] = []
    private var decodedReachesEnd = false
    /// The one read that fills the strip.
    private var read: (range: FrameRange, task: Task<Void, Never>)?
    private var refreshScheduled = false
    /// The last center of the strip, and the direction it moved in: 1, -1, or 0 before the first move.
    private var center: Double?
    private var travel = 0

    /// The time to go back to when skimming stops.
    private var skimOrigin: Double?
    private var searchTask: Task<Void, Never>?

    init(url: URL, player: MPVPlayer) {
        self.url = url
        self.player = player
        reader = FrameReader(url: url, index: nil)
        searchReader = FrameReader(url: url, index: nil)
        strip.onSkim = { [weak self] in self?.skim($0) }
        strip.onSelect = { [weak self] in self?.select($0) }
        strip.onStep = { [weak self] in self?.stripStep($0) }
        strip.onLayoutChange = { [weak self] in self?.stripLayoutChanged() }
    }

    func close() {
        isActive = false
        searchTask?.cancel()
        idleTimer?.invalidate()
        removeThumbnails()
    }

    private var thumbnailSize = CGSize.zero

    private func stripLayoutChanged() {
        if isActive { resetIdleTimer() }
        // A new slot count only needs more frames. A new slot size needs new thumbnails.
        if strip.thumbnailSize != thumbnailSize {
            thumbnailSize = strip.thumbnailSize
            removeThumbnails()
        }
        refresh()
    }

    private func removeThumbnails() {
        cancelRead()
        strip.slots = []
        cache = [:]
        decoded = []
        decodedReachesEnd = false
        thumbnailBytes = 0
    }

    private func resetIdleTimer() {
        if let idleTimer {
            idleTimer.fireDate = Date(timeIntervalSinceNow: Self.idleInterval)
            return
        }
        idleTimer = .scheduledTimer(withTimeInterval: Self.idleInterval, repeats: false) { [weak self] _ in
            guard let self else { return }
            idleTimer = nil
            if isActive { trim(idle: true) } else { removeThumbnails() }
        }
    }

    // Keep a strip on each side and the frame for the first change tick. Otherwise a read
    // could discard the frames it just loaded and start again.
    private func trim(idle: Bool = false) {
        guard idle || thumbnailBytes > Self.thumbnailBudget else { return }
        let time = center ?? stripCenter
        let anchor = index?.frame(at: time) ?? decoded.lastIndex { $0.time <= time + 0.0005 } ?? 0
        let radius = strip.slotCount + strip.slotCount / 2
        let keep = (anchor - radius - 1)...(anchor + radius)
        func distance(_ frame: Int) -> Int {
            if keep.contains(frame) { return 0 }
            let delta = frame - anchor
            return abs(delta) * (delta * travel < 0 ? 2 : 1)
        }

        if index != nil {
            if idle {
                cache = cache.filter { keep.contains($0.key) }
                thumbnailBytes = cache.values.reduce(0) { $0 + $1.byteCount }
                return
            }
            while thumbnailBytes > Self.thumbnailBudget,
                  let frame = cache.keys.max(by: { distance($0) < distance($1) }), !keep.contains(frame),
                  let removed = cache.removeValue(forKey: frame) {
                thumbnailBytes -= removed.byteCount
            }
            return
        }

        // A gap in the decoded run would shift all the slots after it.
        var first = 0, last = decoded.count - 1
        while first <= last && (idle || thumbnailBytes > Self.thumbnailBudget) {
            let left = distance(first), right = distance(last)
            if left == 0 && right == 0 { break }
            if left > right {
                thumbnailBytes -= decoded[first].byteCount
                first += 1
            } else {
                thumbnailBytes -= decoded[last].byteCount
                last -= 1
                decodedReachesEnd = false
            }
        }
        decoded.removeLast(decoded.count - last - 1)
        decoded.removeFirst(first)
    }

    // MARK: - Current frame

    /// The frame on screen, or the frame of the newest seek if mpv does not show it yet.
    var currentFrame: Int? {
        index?.frame(at: player.seekTarget ?? player.position)
    }

    /// The start time of the current frame.
    var currentTime: Double {
        if let index, let frame = currentFrame { return index.times[frame] }
        return player.position
    }

    /// The duration of one frame near the current frame.
    var frameDuration: Double {
        if let index, let frame = currentFrame, index.count > 1 {
            let next = min(frame + 1, index.count - 1)
            let duration = index.times[next] - index.times[next - 1]
            if duration > 0 { return duration }
        }
        return player.containerFPS > 0 ? 1 / player.containerFPS : 1.0 / 30
    }

    /// Call when mpv reports a new position or state.
    func playerStateChanged() { refresh() }

    // MARK: - Steps

    /// A frame step from the keyboard or the control bar. It starts at the frame on screen,
    /// also while skimming.
    func step(by count: Int) {
        let base = currentTime
        skimOrigin = nil
        step(by: count, from: base)
    }

    /// Scroll and drag steps on the strip start at the frame the strip is centered on.
    private func stripStep(_ count: Int) {
        let base = skimOrigin ?? currentTime
        let wasSkimming = skimOrigin != nil
        skimOrigin = nil
        if wasSkimming && index == nil { player.seek(to: base, exact: true) }
        step(by: count, from: base)
    }

    private func step(by count: Int, from base: Double) {
        player.pause()
        if let index {
            go(to: index.frame(at: base) + count)
        } else {
            for _ in 0..<abs(count) { player.stepFrame(forward: count > 0) }
        }
    }

    /// Go to a frame, and stay there when skimming stops.
    func select(_ time: Double) {
        skimOrigin = nil
        player.pause()
        if let index {
            go(to: index.frame(at: time))
        } else {
            player.seek(to: time, exact: true)
        }
    }

    private func go(to frame: Int) {
        guard let index else { return }
        player.seek(to: index.times[min(max(frame, 0), index.count - 1)], exact: true)
        refresh()
    }

    private func skim(_ time: Double?) {
        if let time {
            if skimOrigin == nil { skimOrigin = currentTime }
            player.scrub(to: time, exact: true)
        } else if let origin = skimOrigin {
            skimOrigin = nil
            player.seek(to: origin, exact: true)
        }
    }

    // MARK: - Strip

    /// Rebuild the strip on the next pass of the run loop. Many calls in one pass rebuild it once.
    func refresh() {
        guard isActive, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.rebuild(load: true)
        }
    }

    /// While skimming, the strip stays on the frame that skimming started from.
    private var stripCenter: Double { skimOrigin ?? currentTime }

    private func rebuild(load: Bool) {
        guard isActive else { return }
        let center = stripCenter
        // Two decoders slow each other down. While the slider moves, the video has priority,
        // and the strip loads when the pointer rests.
        let videoFirst = player.isScrubbing && skimOrigin == nil
        if videoFirst {
            cancelRead()
            // The end of a seek calls this again. After it, nothing else tells that the pointer rests.
            if !player.isSeeking {
                DispatchQueue.main.asyncAfter(deadline: .now() + MPVPlayer.scrubRest) { [weak self] in self?.refresh() }
            }
        }
        let load = load && !videoFirst
        if self.center != center {
            if let last = self.center { travel = center > last ? 1 : -1 }
            self.center = center
            resetIdleTimer()
        }
        trim()
        if let index {
            rebuildIndexed(index, center: index.frame(at: center), load: load)
        } else {
            rebuildDecoded(center: center, load: load)
        }
    }

    private func rebuildIndexed(_ index: FrameIndex, center: Int, load: Bool) {
        let half = strip.slotCount / 2
        strip.slots = (center - half...center + half).map { frame in
            guard index.times.indices.contains(frame) else { return nil }
            let thumbnail = cache[frame]
            let changed = thumbnail.flatMap { thumbnail in cache[frame - 1].map(thumbnail.differs) } ?? false
            return .init(time: index.times[frame], number: frame + 1, image: thumbnail?.image, changed: changed)
        }
        guard load else { return }

        func missing(_ frames: ClosedRange<Int>) -> [Int] {
            frames.filter { index.times.indices.contains($0) && cache[$0] == nil }
        }
        // One extra frame on the left gives the first slot a frame to compare with.
        let visible = missing(center - half - 1...center + half)
        // Reading ahead waits until the picture is there.
        let ahead = travel == 0 || player.isSeeking ? [] : travel > 0
            ? missing(center + half + 1...center + half + strip.slotCount)
            : missing(center - half - 1 - strip.slotCount...center - half - 2)
        let needed = visible.isEmpty ? ahead : visible
        // The decoder goes forward, so reading ahead to the right costs little in the same pass.
        let wanted = travel > 0 ? visible + ahead : needed
        guard let first = wanted.first, let last = wanted.last else { return cancelRead() }
        let range = index.times[first]...index.times[last]
        if keepsRead(for: needed.map { index.times[$0] }) {
            read?.range.move(to: range)
            return
        }
        // Each read decodes from a keyframe, so do not start one for each step. Wait until a gap is near.
        guard !visible.isEmpty || ahead.contains(where: { abs($0 - center) <= strip.slotCount }) else { return }
        var isNew = false
        startRead(range) { [weak self] thumbnail in
            guard let self else { return false }
            let frame = index.frame(at: thumbnail.time)
            let old = cache.updateValue(thumbnail, forKey: frame)
            isNew = isNew || old == nil
            thumbnailBytes += thumbnail.byteCount - (old?.byteCount ?? 0)
            rebuild(load: false)
            return true
        } finish: { [weak self] _ in
            // Load what the strip needs next. A read without a new frame would only fail again.
            self?.rebuild(load: isNew)
        }
    }

    /// Without a frame index, `decoded` grows from the current frame: first to the right, then to the left.
    private func rebuildDecoded(center: Double, load: Bool) {
        let half = strip.slotCount / 2
        let anchor = decodedFrame(at: center)
        if let anchor {
            strip.slots = (anchor - half...anchor + half).map { k in
                guard decoded.indices.contains(k) else { return nil }
                let changed = k > 0 && decoded[k].differs(from: decoded[k - 1])
                return .init(time: decoded[k].time, number: nil, image: decoded[k].image, changed: changed)
            }
        }
        guard load else { return }
        guard let anchor, let first = decoded.first?.time, let last = decoded.last?.time else {
            if !keepsRead(for: [center]) { readRight(from: center, to: center + Double(half) * frameDuration) }
            return
        }

        // The number of frames to add on each side. One extra frame on the left gives the first slot
        // a frame to compare with.
        let left = first < frameDuration / 2 ? 0 : half + 1 - anchor
        let right = decodedReachesEnd ? 0 : anchor + half + 1 - decoded.count
        // Read ahead only when much of it is missing, so a step does not start a read each time.
        let isShort = { (count: Int) in count > half - self.strip.slotCount }
        if right > 0 || left <= 0 && travel > 0 && !decodedReachesEnd && isShort(right) {
            let end = last + Double(right + (travel > 0 ? strip.slotCount : 0)) * frameDuration
            if keepsRead(for: [last + frameDuration]) {
                read?.range.move(to: last...end)
            } else {
                readRight(from: last, to: end)
            }
        } else if left > 0 || travel < 0 && first >= frameDuration / 2 && isShort(left) {
            if !keepsRead(for: [first - frameDuration]) { readLeft(left > 0 ? left : left + strip.slotCount) }
        }
    }

    private func decodedFrame(at time: Double) -> Int? {
        decoded.lastIndex { $0.time <= time + 0.0005 }.flatMap { decoded[$0].time > time - frameDuration ? $0 : nil }
    }

    /// Add frames after the last decoded frame, or start again at `from` when it is not that frame.
    private func readRight(from: Double, to end: Double) {
        var isFirst = decoded.last?.time != from
        var lastRead = from
        let wanted = center
        startRead(from...max(end, from)) { [weak self] thumbnail in
            guard let self else { return false }
            if isFirst {
                decoded = []
                thumbnailBytes = 0
                decodedReachesEnd = false
                isFirst = false
            } else if decoded.last?.time != lastRead {
                // `trim` removed the end of the run, so the next frame would leave a gap.
                return false
            }
            if decoded.last.map({ thumbnail.time > $0.time + 0.0005 }) ?? true {
                decoded.append(thumbnail)
                thumbnailBytes += thumbnail.byteCount
                lastRead = thumbnail.time
            }
            rebuild(load: false)
            return true
        } finish: { [weak self] isComplete in
            guard let self else { return }
            // mpv stops before the end of the range only at the end of the file.
            decodedReachesEnd = !isComplete && decoded.last?.time == lastRead
            finishDecoded(from: wanted)
        }
    }

    /// Add frames before the first decoded frame. The start is an estimate, so read until the frames join.
    private func readLeft(_ count: Int) {
        guard let end = decoded.first?.time else { return }
        let start = max(end - Double(count + 1) * frameDuration, 0)
        let wanted = center
        var frames: [Thumbnail] = []
        startRead(start...end) { [weak self] thumbnail in
            if thumbnail.time < end - 0.0005 {
                frames.append(thumbnail)
                return true
            }
            // `trim` can remove the start of the run during the read. Then the frames do not join.
            guard let self, decoded.first?.time == end else { return false }
            decoded.insert(contentsOf: frames, at: 0)
            thumbnailBytes += frames.reduce(0) { $0 + $1.byteCount }
            return false
        } finish: { [weak self] _ in
            // Without a new frame, the same read would run again.
            if frames.isEmpty { self?.rebuild(load: false) } else { self?.finishDecoded(from: wanted) }
        }
    }

    private func finishDecoded(from wanted: Double?) {
        let current = stripCenter
        let anchor = decodedFrame(at: current)
        // When the frame of this position is still not there, only a new position helps.
        rebuild(load: anchor != nil || current != wanted)
    }

    // MARK: - Strip reads

    /// True when the running read still produces one of the needed frames. Otherwise it stops.
    private func keepsRead(for times: [Double]) -> Bool {
        if let read, times.contains(where: read.range.isAhead) { return true }
        cancelRead()
        return false
    }

    private func cancelRead() {
        read?.task.cancel()
        read = nil
    }

    /// `receive` returns false to stop the read early. A canceled read calls nothing more.
    private func startRead(_ times: ClosedRange<Double>, receive: @escaping (Thumbnail) -> Bool,
                           finish: @escaping (_ isComplete: Bool) -> Void) {
        let range = FrameRange(times)
        let stream = reader.frames(in: range, fitting: strip.thumbnailSize)
        read = (range, Task { @MainActor [weak self] in
            do {
                for try await thumbnail in stream {
                    guard self?.read?.range === range else { return }
                    self?.resetIdleTimer()
                    range.deliver(thumbnail.time)
                    guard receive(thumbnail) else { break }
                }
            } catch {}
            guard let self, read?.range === range else { return }
            read = nil
            finish(range.isDone)
        })
    }

    // MARK: - Change search

    /// Go to the next frame that differs from the frame before it, or to the previous such frame.
    /// Screen recordings have long runs of identical frames, and this skips them.
    func findChange(forward: Bool) {
        searchTask?.cancel()
        let start = currentTime
        skimOrigin = nil
        player.pause()
        onStatus?(forward ? "Looking for the next change…" : "Looking for the previous change…")
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let target = forward ? await nextChange(after: start) : await previousChange(before: start)
            guard !Task.isCancelled else { return }
            if let target {
                onStatus?(nil)
                select(target)
            } else {
                onStatus?(forward ? "No change after this frame" : "No change before this frame")
            }
        }
    }

    private static let searchChunk = 240
    private static let searchSize = CGSize(width: 192, height: 192)

    private func nextChange(after time: Double) async -> Double? {
        var from = time
        while !Task.isCancelled {
            let frames = await read(from: from, count: Self.searchChunk + 1)
            guard frames.count > 1 else { return nil }
            for k in 1..<frames.count where frames[k].differs(from: frames[k - 1]) {
                return frames[k].time
            }
            if frames.count <= Self.searchChunk { return nil }
            from = frames[frames.count - 1].time
        }
        return nil
    }

    private func previousChange(before time: Double) async -> Double? {
        // Look at frames that start before `end`. The first pass leaves out the current frame.
        var end = time - 0.0005
        while !Task.isCancelled {
            let from: Double
            if let index {
                from = index.times[max(index.frame(at: end) - Self.searchChunk, 0)]
            } else {
                from = max(end - Double(Self.searchChunk) * frameDuration, 0)
            }
            let frames = await read(from: from, count: Self.searchChunk + 10).filter { $0.time < end }
            guard let first = frames.first else { return nil }
            for k in stride(from: frames.count - 1, through: 1, by: -1) where frames[k].differs(from: frames[k - 1]) {
                return frames[k].time
            }
            // The first frame of the file counts as a change.
            if from <= (index?.times.first ?? 0) + 0.0005 { return first.time }
            // The next pass ends with `first`, so it compares `first` with the frame before it.
            end = first.time + 0.0005
        }
        return nil
    }

    private func read(from time: Double, count: Int) async -> [Thumbnail] {
        var frames: [Thumbnail] = []
        do {
            for try await frame in searchReader.frames(in: FrameRange(time...Double.infinity), count: count, fitting: Self.searchSize) {
                frames.append(frame)
            }
        } catch {}
        return frames
    }

    // MARK: - In and out marks

    /// Set the in mark at a frame. Without a time, it uses the current frame.
    func markIn(at time: Double? = nil) {
        let time = time ?? currentTime
        inPoint = time
        if let outPoint, outPoint < time { self.outPoint = nil }
        marksChanged()
    }

    /// Set the out mark at a frame. Without a time, it uses the current frame.
    func markOut(at time: Double? = nil) {
        let time = time ?? currentTime
        outPoint = time
        if let inPoint, inPoint > time { self.inPoint = nil }
        marksChanged()
    }

    func clearMarks() {
        inPoint = nil
        outPoint = nil
        marksChanged()
    }

    /// The number of frames from the in frame to the out frame, both included.
    var markedFrameCount: Int? {
        guard let inPoint, let outPoint else { return nil }
        if let index { return index.frame(at: outPoint) - index.frame(at: inPoint) + 1 }
        return Int(((outPoint - inPoint) / frameDuration).rounded()) + 1
    }

    /// The time from the start of the in frame to the end of the out frame.
    var markedRange: ClosedRange<Double>? {
        guard let inPoint, let outPoint else { return nil }
        return inPoint...max(endOfFrame(at: outPoint), inPoint)
    }

    private func marksChanged() {
        strip.marks = (inPoint, outPoint)
        // Playback loops from the in frame to the end of the out frame.
        if let inPoint, let outPoint {
            player.setLoop(inPoint...max(endOfFrame(at: outPoint) - 0.0005, inPoint))
        } else {
            player.setLoop(nil)
        }
        onMarksChange?()
    }

    private func endOfFrame(at time: Double) -> Double {
        if let index {
            let next = index.frame(at: time) + 1
            return next < index.count ? index.times[next] : max(player.duration, time)
        }
        return time + frameDuration
    }
}
