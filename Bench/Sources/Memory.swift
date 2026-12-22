import AppKit

private final class WindowReferences {
    weak var controller: PlayerWindowController?
    weak var window: NSWindow?
    weak var navigator: FrameNavigator?
    weak var player: MPVPlayer?
    weak var video: VideoView?
    weak var layer: VideoLayer?
    weak var preview: TimelinePreview?
    weak var panel: NSPanel?
    weak var loader: PreviewLoader?
    weak var reader: FrameReader?
    weak var session: MPVSession?

    @MainActor init(_ driver: Driver) {
        controller = driver.controller
        window = driver.window
        navigator = driver.navigator
        player = driver.player
        video = field(driver.controller, "videoView")
        layer = video?.videoLayer
        preview = driver.preview
        panel = driver.panel
        loader = driver.loader
        reader = Mirror(reflecting: driver.loader).descendant("reader") as? FrameReader
        session = reader.flatMap { Mirror(reflecting: $0).descendant("session") as? MPVSession }
    }

    /// The parts of the preview that come back with the next hover.
    var hasPreviewReader: Bool { reader != nil || session != nil }

    var remaining: [String] {
        let objects: [AnyObject?] = [controller, window, navigator, player, video, layer, preview, panel, loader, reader, session]
        return objects.compactMap { $0.map { String(describing: type(of: $0)) } }
    }
}

@MainActor
func windowChecks(_ clip: Clip) async throws {
    func close() async throws -> WindowReferences {
        let driver = Driver(clip)
        defer { driver.window.close() }
        guard await until(4, { driver.player.videoSize != nil }) else { throw Problem("No video size") }
        driver.player.pause()
        guard await until(3, { driver.middle?.image != nil }) else { throw Problem("No thumbnail before close") }
        driver.hover(0.5)
        guard await until(3, { driver.previewImage != nil }) else { throw Problem("No preview before close") }
        return WindowReferences(driver)
    }

    var samples = [Double]()
    for _ in 1...8 {
        let refs = try await close()
        await wait(0.3)
        _ = await until(1) { refs.remaining.isEmpty }
        guard let usage = Usage(pid: getpid()) else { throw Problem("Cannot read the footprint") }
        samples.append(usage.mib)
        check(refs.remaining.isEmpty, "closed window \(samples.count) released, remaining \(refs.remaining)")
    }
    // Frameworks allocate in batches during warmup. A leaked context adds about 35 MiB per window.
    let growth = percentile(Array(samples.suffix(3)), 0.5) - percentile(Array(samples[2...4]), 0.5)
    check(growth < 64, "closed windows release memory, MiB \(samples.map { Int($0) })")

    for _ in 0..<3 { Driver(clip).window.close() }
    let driver = Driver(clip)
    defer { if driver.window.isVisible { driver.window.close() } }
    try await driver.startStrip()
    driver.navigator.select(clip.times[300])
    guard await until(1, { driver.readTask != nil }), let read = driver.readTask else {
        return check(false, "start a strip read before close")
    }
    driver.navigator.findChange(forward: true)
    let search: Task<Void, Never> = field(driver.navigator, "searchTask")
    driver.window.close()
    check(read.isCancelled && search.isCancelled, "close cancels the strip read and change search")
}

extension Driver {
    var readTask: Task<Void, Never>? {
        typealias Read = (range: FrameRange, task: Task<Void, Never>)
        return (Mirror(reflecting: navigator).descendant("read") as? Read)?.task
    }

    var thumbnails: [Thumbnail] {
        if clip.estimated { return field(navigator, "decoded") }
        let cache: [Int: Thumbnail] = field(navigator, "cache")
        return Array(cache.values)
    }

    var thumbnailBytes: Int {
        thumbnails.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height + $1.signature.count }
    }

    func fill(_ frame: Int) async throws {
        guard clip.times.indices.contains(frame) else { throw Problem("Clip too short for frame \(frame)") }
        navigator.select(clip.times[frame])
        guard await until(5, {
            fullStrip && abs((middle?.time ?? -1) - clip.times[frame]) < 0.001 && !player.isSeeking
        }) else {
            throw Problem("Cannot fill \(clip.name) at \(frame), middle \(middle?.time ?? -1) \(evidence)")
        }
    }

    func startStrip() async throws {
        guard await until(4, { player.videoSize != nil && (clip.estimated || navigator.index != nil) }) else {
            throw Problem("Cannot load \(clip.name)")
        }
        try await fill(24)
        await wait(0.5)
    }

    func travelFar(to destination: Int = 420) async throws -> Int {
        var frame = 24
        while frame < destination {
            frame += clip.estimated ? strip.slotCount / 2 : strip.slotCount
            try await fill(frame)
        }
        return frame
    }
}

@MainActor
func memoryReport(_ clip: Clip) async throws {
    func sample(_ stage: String, _ drivers: [Driver], peak: Double? = nil) throws {
        guard let mib = peak ?? Usage(pid: getpid())?.mib else { throw Problem("Cannot read the footprint") }
        let bytes = drivers.reduce(0) { $0 + $1.thumbnailBytes }
        let count = drivers.reduce(0) { $0 + $1.thumbnails.count }
        print(String(format: "| %@ | %.1f | %d | %.2f |", stage, mib, count, Double(bytes) / 1048576))
        fflush(stdout)
    }

    func measure() async throws {
        let driver = Driver(clip)
        var drivers = [driver]
        defer { drivers.forEach { $0.window.close() } }
        try await driver.startStrip()
        print("# \(clip.name) at \(driver.window.backingScaleFactor)x, locked \(Screen.isLocked)")
        print("| Stage | Footprint MiB | Images | Cache MiB |\n|---|---:|---:|---:|")
        try sample("Rest", drivers)
        guard let meter = Meter(getpid(), idle: 0) else { throw Problem("Cannot measure the footprint") }
        let begin = now()
        _ = try await driver.travelFar()
        let stats = meter.stop(prefix: "", idle: 0)
        guard let peak = stats["PeakMiB"], let cpu = stats["CPU%"] else { throw Problem("No travel sample") }
        try sample(String(format: "Travel peak (%.2f s, %.1f%% CPU)", now() - begin, cpu), drivers, peak: peak)
        guard await until(5, { driver.readTask == nil }) else { throw Problem("Strip read did not finish") }
        await wait(10.5)
        try sample("Idle", drivers)
        if let screen = driver.window.screen ?? NSScreen.main {
            driver.window.setFrame(screen.visibleFrame, display: true)
            driver.window.contentView?.layoutSubtreeIfNeeded()
        }
        guard await until(4, { driver.fullStrip }) else { throw Problem("Cannot fill the wide strip") }
        await wait(0.5)
        try sample("Wide (\(driver.strip.slotCount) slots)", drivers)
        for _ in 1...2 {
            let other = Driver(clip)
            drivers.append(other)
            try await other.startStrip()
        }
        try sample("Three windows", drivers)
    }
    try await measure()
    await wait(1)
    try sample("Closed", [])
}

extension Driver {
    func cacheChecks() async throws {
        window.setContentSize(CGSize(width: 2560, height: 900))
        window.contentView?.layoutSubtreeIfNeeded()
        try await fill(24)
        let end = try await travelFar(to: 220)
        guard await until(5, { readTask == nil }) else { throw Problem("Strip read did not finish") }
        let bytes = thumbnailBytes
        check(bytes <= 16 * 1048576, "\(clip.name) \(thumbnails.count) thumbnails use \(bytes) bytes")
        check(slotsAgree(at: end), "\(clip.name) pictures and ticks after long travel to \(end)")
        if clip.estimated { try await reversalCheck(end) }
        await previewBudgetCheck()
        let preview = WindowReferences(self)
        check(preview.hasPreviewReader && (preview.session != nil) == clip.estimated, "\(clip.name) preview keeps its reader open")
        leave()
        let count = thumbnails.count
        let decodes = Thumbnails.shared.total
        let radius = strip.slotCount + strip.slotCount / 2
        let range = (end - radius - 1)...(end + radius)
        let nearby = thumbnails.map(\.time).filter { range.contains(clip.frame($0 + 0.0005)) }.sorted()
        await wait(10.5)
        check(thumbnails.count < count && thumbnails.map(\.time).sorted() == nearby
              && slotsAgree(at: end) && readTask == nil && Thumbnails.shared.total == decodes,
              "\(clip.name) open idle strip keeps nearby frames and ticks without a read, \(thumbnails.count) left")
        check(previewPictures.isEmpty && previewImage == nil && !preview.hasPreviewReader,
              "\(clip.name) idle preview releases its pictures and its reader")
        try await fill(24)
        check(await until(2) { slotsAgree(at: 24) }, "\(clip.name) pictures and ticks after travel back")
        player.play(forward: true, speed: 1)
        guard await until(2, { !navigator.isActive }) else { return check(false, "\(clip.name) strip closes") }
        check(!thumbnails.isEmpty && thumbnails.count <= 3 * strip.slotCount + 1,
              "\(clip.name) playback trims the strip to nearby frames, \(thumbnails.count) left")
        let target = clicked(hover(0.7))
        await wait(10.5)
        check(previews(target), "\(clip.name) preview returns after a release and stays under a resting pointer")
        check(!navigator.isActive && thumbnails.isEmpty && strip.slots.isEmpty && readTask == nil,
              "\(clip.name) closed idle strip releases the cache and slot images")
        player.pause()
        check(await until(4) { player.isPaused && slotsAgree(at: clip.frame(player.position + 0.0005)) },
              "\(clip.name) pause reloads pictures and ticks")
        hover(0.3)
        guard await until(3, { previewImage != nil }) else { throw Problem("No preview before close") }
        let open = WindowReferences(self)
        window.close()
        check(previewPictures.isEmpty && previewImage == nil && !panel.isVisible && panel.parent == nil,
              "\(clip.name) close releases the preview pictures")
        check(await until(1) { !open.hasPreviewReader }, "\(clip.name) close releases the preview reader")
    }

    /// A turn during a read can remove the end of the run while the read still adds frames there.
    private func reversalCheck(_ end: Int) async throws {
        var gaps = 0
        for offset in Array(repeating: [20, -80, -15, 0], count: 4).joined() {
            navigator.select(clip.times[end + offset])
            let deadline = now() + 0.35
            while now() < deadline {
                let frames = thumbnails.map { clip.frame($0.time + 0.0005) }
                gaps += zip(frames, frames.dropFirst()).filter { $1 != $0 + 1 }.count
                await wait(0.02)
            }
        }
        check(gaps == 0, "\(clip.name) decoded frames stay consecutive after quick turns, \(gaps) gaps")
        try await fill(end)
        check(await until(2) { slotsAgree(at: end) && readTask == nil }, "\(clip.name) pictures and ticks after quick turns")
    }
}
