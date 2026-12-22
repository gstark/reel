import AppKit

extension Driver {
    var preview: TimelinePreview { field(controller, "preview") }
    var panel: NSPanel { field(preview, "panel") }
    var previewText: String { (field(panel, "label") as NSTextField).stringValue }

    var previewImage: CGImage? {
        // `as?` always succeeds for a Core Foundation type, so test for nil first.
        (field(panel, "picture") as CALayer).contents.map { $0 as! CGImage }
    }
    var previewID: Int? { previewImage.flatMap(PictureID.read) }

    /// The frame that the text names, or nil when the text does not belong to the picture.
    var previewFrame: Int? {
        clip.times.indices.first { clip.ids[$0] == previewID && previewText(of: $0) == previewText }
    }

    /// The text for a frame, from the clip data and not from Reel.
    func previewText(of frame: Int) -> String {
        let total = Int((clip.times[frame] * 1000 + 0.01).rounded(.down))
        let time = String(format: "%d:%02d.%03d", total / 60000, total / 1000 % 60, total % 1000)
        return clip.estimated ? time : "\(time) (frame \(frame + 1))"
    }

    /// The panel shows this frame: the picture, the time, and the number.
    func previews(_ frame: Int) -> Bool {
        previewID == clip.ids[frame] && previewText == previewText(of: frame)
    }

    /// The frame that a click at `time` shows. Reel finds it in the frame index with a tolerance of 0.5 ms.
    /// Without an index, mpv shows the first frame that starts at or after the time, with a tolerance of 5 ms.
    func clicked(_ time: Double) -> Int {
        guard clip.estimated else { return clip.frame(time + 0.0005) }
        let frame = clip.frame(time)
        return clip.times[frame] < time - 0.005 ? min(frame + 1, clip.count - 1) : frame
    }

    /// The middle of the knob for a position on the timeline, in slider coordinates.
    func sliderX(_ fraction: Double) -> CGFloat {
        window.contentView?.layoutSubtreeIfNeeded()
        guard let cell = slider.cell as? NSSliderCell else { fatalError("Missing slider cell") }
        let bar = cell.barRect(flipped: slider.isFlipped)
        return bar.minX + cell.knobThickness / 2 + (bar.width - cell.knobThickness) * fraction
    }

    /// Moves the pointer over the slider and returns the time that a click there goes to.
    @discardableResult
    func hover(_ fraction: Double) -> Double {
        let x = sliderX(fraction)
        slider.mouseMoved(with: mouse(.mouseMoved, slider, x))
        guard let knob = (slider.cell as? NSSliderCell)?.knobRect(flipped: slider.isFlipped) else { return 0 }
        // A click on the knob keeps the time.
        return abs(x - knob.midX) < knob.width / 2 + 2 ? slider.doubleValue : slider.maxValue * fraction
    }

    func leave() {
        slider.mouseExited(with: NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
            timestamp: now(), windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            trackingNumber: 0, userData: nil)!)
    }

    var barOnScreen: NSRect {
        let bar: ControlBar = field(controller, "controlBar")
        return window.convertToScreen(bar.convert(bar.bounds, to: nil))
    }

    /// The panel is on the screen area that the user can see, so these checks move the transparent window there.
    func previewPlaceChecks() async {
        guard await prepare(42), let left = NSScreen.screens.min(by: { $0.frame.minX < $1.frame.minX })?.visibleFrame,
              let right = NSScreen.screens.max(by: { $0.frame.maxX < $1.frame.maxX })?.visibleFrame else {
            return check(false, "\(clip.name) preview place setup \(evidence)")
        }
        let old = window.frame.size
        window.setContentSize(CGSize(width: 960, height: 676))
        func pointer(_ fraction: Double) -> CGFloat {
            window.convertPoint(toScreen: slider.convert(NSPoint(x: sliderX(fraction), y: 0), to: nil)).x
        }
        window.setFrameOrigin(NSPoint(x: left.midX - window.frame.width / 2, y: left.midY - window.frame.height / 2))
        hover(0.3)
        let size = panel.frame.size
        check(panel.isVisible && abs(panel.frame.midX - pointer(0.3)) <= 1
              && panel.frame.maxY <= barOnScreen.minY && panel.frame.maxY > barOnScreen.minY - 12,
              "\(clip.name) preview below the bar, centered on the pointer")
        check(panel.ignoresMouseEvents && !panel.canBecomeKey && !panel.canBecomeMain && panel.parent === window,
              "\(clip.name) preview takes no input")
        hover(0.7)
        check(abs(panel.frame.midX - pointer(0.7)) <= 1 && panel.frame.size == size, "\(clip.name) preview follows with one size")

        window.setFrameOrigin(NSPoint(x: left.minX - slider.convert(NSPoint(x: sliderX(0.1), y: 0), to: nil).x + 5, y: left.midY))
        hover(0.1)
        check(panel.frame.minX == left.minX && panel.frame.size == size, "\(clip.name) preview stops at the left edge")
        window.setFrameOrigin(NSPoint(x: right.maxX - slider.convert(NSPoint(x: sliderX(0.9), y: 0), to: nil).x - 5, y: right.midY))
        hover(0.9)
        check(panel.frame.maxX == right.maxX && panel.frame.size == size, "\(clip.name) preview stops at the right edge")

        window.setFrameOrigin(NSPoint(x: left.midX - window.frame.width / 2, y: left.minY))
        hover(0.5)
        check(panel.frame.minY >= barOnScreen.maxY && panel.frame.minY < barOnScreen.maxY + 12,
              "\(clip.name) preview above the bar without space below")

        leave()
        window.setFrame(NSRect(origin: NSPoint(x: -30000, y: 0), size: old), display: true)
    }
}

extension Driver {
    func previewChecks() async {
        await previewPlaceChecks()
        await previewPictureChecks()
        await previewMotionCheck()
        await previewHideChecks()
        if clip.name == "screen-vfr" || clip.keyframeSpan > 5 { await previewRateCheck() }
    }

    /// The exact frame after a rest, and the same frame after a click there.
    private func previewPictureChecks() async {
        for fraction in [0, 0.0313, 0.622, 0.97, 1] {
            guard await prepare(42) else { return check(false, "\(clip.name) preview setup \(evidence)") }
            let start = now()
            let time = hover(fraction)
            let target = clicked(time)
            let keyframe = clip.keyframes.last { $0 <= clip.times[target] } ?? 0
            let isNear = { self.previewFrame.map { abs(self.clip.times[$0] - time) <= time - keyframe + 0.001 } ?? false }
            let first = await until(2) { isNear() }
            let firstMS = (now() - start) * 1000
            var isWorse = false
            let exact = await until(3) {
                isWorse = isWorse || !isNear() && !previews(target)
                return previews(target)
            }
            let exactMS = (now() - start) * 1000
            check(first && exact && !isWorse, "\(clip.name) preview at \(time) expected \(target), "
                  + "ID \(previewID ?? -1) with \(previewText), first \(Int(firstMS)) ms, exact \(Int(exactMS)) ms")
            _ = await drag(fine: false, samples: 1) { _ in fraction }
            check(await until(3) { picture == clip.ids[target] && clip.frame(player.position + 0.0005) == target },
                  "\(clip.name) click agrees with the preview \(target) \(evidence)")
        }
        hover(0.5)
        _ = await until(2) { previewImage != nil }
        let area = (field(panel, "picture") as CALayer).frame.size
        let isPortrait = clip.rotation == 90
        check(area == (isPortrait ? CGSize(width: 90, height: 160) : CGSize(width: 160, height: 90))
              && previewImage.map { ($0.height > $0.width) == isPortrait } ?? false,
              "\(clip.name) preview has the shape of the upright video, \(area)")
    }

    /// Moves the pointer over the slider at 60 Hz and calls `each` after each move.
    private func hover(seconds: Double, path: (Double) -> Double, each: () -> Void = {}) async {
        let begin = now(), count = Int(seconds * 60)
        for index in 0..<count {
            await wait(begin + Double(index) / 60 - now())
            hover(path(Double(index) / Double(count - 1)))
            each()
        }
    }

    /// A fast hover while paused. Only the preview changes, and its text always belongs to its picture.
    private func previewMotionCheck() async {
        guard await prepare(42), await until(3, { fullStrip }) else {
            return check(false, "\(clip.name) preview motion setup \(evidence)")
        }
        await wait(0.3)
        let bar: ControlBar = field(controller, "controlBar")
        let label: NSTextField = field(bar, "timeLabel")
        let state = { [self] in
            let seek: UInt64 = field(player, "lastSeekID")
            return ["\(seek) \(player.position) \(player.isPaused) \(picture ?? -1) \(label.stringValue) \(slider.doubleValue)"]
                + strip.slots.map { "\($0?.time ?? -1) \($0?.image.map { "\(Unmanaged.passUnretained($0).toOpaque())" } ?? "")" }
        }
        let before = state()
        var shown = Set<Int>(), mixed = 0
        await hover(seconds: 2, path: Gesture.reversals.fraction) {
            guard previewImage != nil else { return }
            if let frame = previewFrame { shown.insert(frame) } else { mixed += 1 }
        }
        check(mixed == 0 && shown.count >= 4, "\(clip.name) \(shown.count) previews in a fast hover, \(mixed) with the wrong text")
        let target = clicked(slider.maxValue * Gesture.reversals.fraction(1))
        check(await until(3) { previews(target) }, "\(clip.name) preview rests at \(target), text \(previewText)")
        check(state() == before, "\(clip.name) hover leaves the picture, the strip, and the time alone")
        leave()
    }

    private func previewHideChecks() async {
        func gone(_ name: String, _ action: () -> Void) {
            hover(0.4)
            let wasVisible = panel.isVisible && panel.parent === window
            action()
            check(wasVisible && !panel.isVisible && panel.parent == nil, "\(clip.name) preview hides on \(name)")
        }
        gone("exit") { leave() }
        gone("resign key") { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }
        gone("a right-click") { _ = slider.menu(for: mouse(.rightMouseDown, slider, sliderX(0.4))) }
        let size = window.frame.size
        gone("resize") { window.setFrame(NSRect(origin: window.frame.origin, size: CGSize(width: 900, height: 700)), display: true) }
        gone("full screen") { NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window) }
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)

        hover(0.4)
        var isCovered = !panel.isVisible
        _ = await drag(fine: false, samples: 12) { [self] progress in
            // The first event is made before the mouse goes down.
            if progress > 0 { isCovered = isCovered || panel.isVisible }
            return 0.4 + 0.2 * progress
        }
        check(!isCovered && !panel.isVisible, "\(clip.name) preview hides on mouse down and during the drag")
        hover(0.5)
        check(panel.isVisible, "\(clip.name) preview comes back after a drag")
        leave()
        await wait(0.5)
    }

    var loader: PreviewLoader { field(preview, "loader") }
    var previewPictures: [Double: Thumbnail] { field(loader, "pictures") }

    /// Rests all over the timeline. The pictures are small, so the check needs many of them to pass the budget.
    func previewBudgetCheck() async {
        var missed = [String]()
        for index in 0..<40 {
            let time = hover((Double(index) + 0.5) / 40)
            let target = clicked(time)
            if await !until(2, { previews(target) }) { missed.append("\(target) at \(time) got \(previewText)") }
        }
        let bytes = previewPictures.values.reduce(0) { $0 + $1.byteCount }
        check(missed.isEmpty && bytes <= 8 * 1048576 && previewPictures.count > 24,
              "\(clip.name) exact previews all over the timeline, missed \(missed), "
              + "\(previewPictures.count) kept in \(bytes) bytes")
    }

    /// Moves and rests during playback, so the preview reads keyframes and exact frames.
    private func previewRateCheck() async {
        let samples = 180
        var results = [String](), isSmooth = true
        for isHovering in [false, true] {
            guard await prepare(32) else { return check(false, "\(clip.name) preview rate setup \(evidence)") }
            controller.togglePlayPause(nil)
            await wait(0.45)
            let begin = now()
            for index in 0..<samples {
                await wait(begin + Double(index) / 60 - now())
                // Each second, the pointer moves for half a second and rests for half a second.
                let moves = Double(index / 60 * 30 + min(index % 60, 30)) / Double(samples / 2)
                if isHovering { hover(0.05 + 0.9 * moves) }
            }
            let shown = Set(FrameProbe.shared.draws.filter { $0.wall >= begin }.compactMap(\.id))
            let frames = (shown.max() ?? 0) - (shown.min() ?? 0) + 1
            let rate = pictureRate(since: begin) ?? 0
            isSmooth = isSmooth && abs(rate - 1) <= 0.15 && shown.count >= 40 && Double(shown.count) >= 0.85 * Double(frames)
            results.append(String(format: "%.3fx with %d of %d pictures", rate, shown.count, frames))
            leave()
            controller.togglePlayPause(nil)
        }
        check(isSmooth, "\(clip.name) playback without a preview \(results[0]), and with one \(results[1])")
    }
}

/// A file without a video track has no picture to show, also when it has a cover.
@MainActor
func audioPreviewCheck(_ clip: Clip) async throws {
    let folder = URL(fileURLWithPath: "build").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for hasCover in [false, true] {
        var audio = clip
        audio.url = folder.appendingPathComponent(hasCover ? "cover.m4a" : "audio.m4a")
        let cover = ["-f", "lavfi", "-i", "color=size=320x320", "-frames:v", "1", "-c:v", "mjpeg", "-disposition:v", "attached_pic"]
        _ = try output("/usr/bin/env", ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "anullsrc"]
            + (hasCover ? cover : []) + ["-t", "5", "-c:a", "aac", audio.url.path])
        let driver = Driver(audio)
        defer { driver.window.close() }
        guard await until(3, { driver.player.duration > 0 }) else { throw Problem("Cannot open an audio file") }
        // The size of a cover arrives after the duration.
        await wait(0.5)
        driver.hover(0.5)
        check(!driver.panel.isVisible, "no preview for an audio file \(hasCover ? "with" : "without") a cover")
    }
}
