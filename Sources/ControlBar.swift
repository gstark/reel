import AppKit

/// The transport bar under the video. It never overlays the video.
final class ControlBar: NSView {
    static let height: CGFloat = 44

    private let player: MPVPlayer
    private let playButton: NSButton
    private let slider = ScrubSlider()
    private let timeLabel = NSButton(title: "", target: nil, action: nil)
    private var timeMode = TimeMode.total
    /// The label width fits the longest time text for the file, so the slider keeps its width.
    private lazy var timeLabelWidth = timeLabel.widthAnchor.constraint(equalToConstant: 0)
    private var timeLabelWidthDuration: Double?

    enum TimeMode: String {
        case total = "Total duration"
        case remaining = "Remaining time"
        case realTime = "Remaining time at the current speed"

        var next: TimeMode {
            switch self {
            case .total: .remaining
            case .remaining: .realTime
            case .realTime: .total
            }
        }
    }

    /// Exact frame times. Without it, the frame number comes from mpv's estimate.
    var frameIndex: FrameIndex? {
        didSet { update() }
    }

    /// Shows the playback speed or the scrub level under the window title, or removes it (nil).
    var onStatus: ((String?) -> Void)?
    private var status: String?

    /// The pointer moves over the slider, or leaves it (nil).
    var onHover: ((ScrubSlider.Hover?) -> Void)? {
        get { slider.onHover }
        set { slider.onHover = newValue }
    }

    /// The duration of one frame. The finest scrub level moves one frame for a few points of drag.
    var frameDuration: () -> Double = { 1.0 / 30 }

    func setMarks(in start: Double?, out end: Double?) {
        slider.marks = (start, end)
    }

    func setBookmark(_ time: Double?) {
        slider.bookmark = time
    }

    /// 0...1 while an export runs. The marked range on the slider fills as the export runs.
    func setExportProgress(_ progress: Double?) {
        slider.exportProgress = progress
    }

    init(player: MPVPlayer) {
        self.player = player
        playButton = ControlBar.button("pause.fill", "Play/Pause (Space)")
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor

        playButton.target = self
        playButton.action = #selector(togglePause)

        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.refusesFirstResponder = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(scrub)
        slider.onRelease = { [weak self] in
            guard let self else { return }
            player.endScrub(at: frameStart(at: slider.doubleValue))
            update()
        }
        slider.contextMenu = { [weak self] in
            guard let self else { return nil }
            return FrameMenu.make(time: player.position, frame: frameNumber(at: player.position))
        }

        timeLabel.target = self
        timeLabel.action = #selector(cycleTimeMode)
        timeLabel.isBordered = false
        timeLabel.refusesFirstResponder = true
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.contentTintColor = .secondaryLabelColor
        timeLabel.alignment = .right
        setTimeMode(.total)

        let transport = NSStackView(views: [
            action(ControlBar.button("gobackward.30", "Back 30 seconds (⇧←)"), #selector(back30)),
            action(ControlBar.button("gobackward.5", "Back 5 seconds (←)"), #selector(back5)),
            ControlBar.button("backward.frame.fill", "Previous frame (,)", #selector(PlayerWindowController.previousFrame(_:))),
            playButton,
            ControlBar.button("forward.frame.fill", "Next frame (.)", #selector(PlayerWindowController.nextFrame(_:))),
            action(ControlBar.button("goforward.5", "Forward 5 seconds (→)"), #selector(forward5)),
            action(ControlBar.button("goforward.30", "Forward 30 seconds (⇧→)"), #selector(forward30)),
        ])
        transport.spacing = 4

        let copyButton = ControlBar.button("photo.stack", "Copy frames around this frame (⇧⌘C)",
                                           #selector(PlayerWindowController.copyFramesAroundPause(_:)))

        let row = NSStackView(views: [transport, slider, timeLabel, copyButton])
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            timeLabelWidth,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update() {
        playButton.image = ControlBar.symbol(player.isPaused ? "play.fill" : "pause.fill")
        if !slider.isScrubbing {
            slider.maxValue = max(player.duration, 1)
            slider.doubleValue = player.position
        }
        slider.fineSecondsPerPoint = frameDuration() / 6
        updateTimeLabel()

        let status = slider.isScrubbing ? slider.level.name : player.isPaused ? nil : speedText()
        if status != self.status {
            self.status = status
            onStatus?(status)
        }
    }

    @objc private func cycleTimeMode() { setTimeMode(timeMode.next) }

    private func setTimeMode(_ mode: TimeMode) {
        timeMode = mode
        // Accessibility reads the cell, not the button.
        timeLabel.cell?.setAccessibilityLabel("Position and \(mode.rawValue.lowercased())")
        timeLabel.toolTip = "\(mode.rawValue). Click to show the \(mode.next.rawValue.lowercased())."
        timeLabelWidthDuration = nil
        updateTimeLabel()
    }

    private func updateTimeLabel() {
        let position = slider.isScrubbing ? slider.doubleValue : player.position
        let milliseconds = player.isPaused || slider.isScrubbing
        // Space resumes forward at the playback speed, even after a shuttle.
        let second = Self.timeText(timeMode, position: position, duration: player.duration,
                                   speed: player.isPaused ? player.playbackSpeed : player.speed,
                                   forward: player.isPaused || player.isForward)
        let text = "\(Self.format(position, milliseconds: milliseconds)) / \(second)"
        if timeLabel.title != text {
            timeLabel.title = text
            timeLabel.cell?.setAccessibilityValue(text)
        }
        fitTimeLabelWidth()
    }

    static func timeText(_ mode: TimeMode, position: Double, duration: Double,
                         speed: Double = 1, forward: Bool = true) -> String {
        guard duration > 0 else { return "--:--" }
        let remaining = max(0, duration - position)
        switch mode {
        case .total: return format(duration)
        case .remaining: return "−\(format(remaining))"
        case .realTime:
            let distance = forward || position > duration ? remaining : position
            return "−\(format(distance / speed)) at \(speedText(speed, forward: forward))"
        }
    }

    // J and L can double any playback speed up to 16×.
    private static let displaySpeeds: Set<Double> = {
        var speeds: Set<Double> = [0.25, 16]
        for step in PlaybackSpeed.steps {
            var speed = step
            while speed < 16 {
                speeds.insert(speed)
                speed *= 2
            }
        }
        return speeds
    }()

    private func fitTimeLabelWidth() {
        let duration = player.duration
        guard duration != timeLabelWidthDuration, let font = timeLabel.font else { return }
        timeLabelWidthDuration = duration
        // For an unknown duration the position can still grow into hours.
        let position = duration > 0 ? Self.format(duration, milliseconds: true) : "99:59:59.999"
        // Backward playback adds the arrow and can take the full duration at each speed.
        let speeds = timeMode == .realTime ? Self.displaySpeeds : [1]
        var width: CGFloat = 0
        for speed in speeds {
            let second = Self.timeText(timeMode, position: timeMode == .realTime ? duration : 0,
                                       duration: duration, speed: speed, forward: false)
            let text = "\(position) / \(second)" as NSString
            width = max(width, text.size(withAttributes: [.font: font]).width)
        }
        timeLabelWidth.constant = ceil(width) + 6
    }

    /// "◀ 2×" while playing backward or at another speed than normal.
    private func speedText() -> String? {
        guard player.speed != 1 || !player.isForward else { return nil }
        return Self.speedText(player.speed, forward: player.isForward)
    }

    private static func speedText(_ speed: Double, forward: Bool) -> String {
        let label = switch speed {
        case 0.25: "¼×"
        case 0.5: "½×"
        default: PlaybackSpeed.label(speed)
        }
        return (forward ? "" : "◀ ") + label
    }

    /// The one-based frame number. Without a frame index, it is mpv's estimate for the current position.
    private func frameNumber(at position: Double) -> Int? {
        if let frameIndex { return frameIndex.frame(at: position) + 1 }
        return player.int("estimated-frame-number").map { $0 + 1 }
    }

    // MARK: - Actions

    @objc private func togglePause() { player.togglePause() }
    @objc private func back30() { player.seek(by: -30) }
    @objc private func back5() { player.seek(by: -5) }
    @objc private func forward5() { player.seek(by: 5) }
    @objc private func forward30() { player.seek(by: 30) }
    @objc private func scrub() {
        // The slower levels are for exact positions, so they seek to the exact frame.
        let exact = slider.level != .normal
        player.scrub(to: exact ? frameStart(at: slider.doubleValue) : slider.doubleValue, exact: exact)
        update()
    }

    /// mpv shows the first frame that starts at or after an exact seek time. The frame under the
    /// pointer can start earlier, so seek to its start.
    private func frameStart(at time: Double) -> Double {
        frameIndex.map { $0.times[$0.frame(at: time)] } ?? time
    }

    // MARK: - Helpers

    private func action(_ button: NSButton, _ selector: Selector) -> NSButton {
        button.target = self
        button.action = selector
        return button
    }

    /// A nil target sends the action through the responder chain to the window controller.
    private static func button(_ symbolName: String, _ tooltip: String, _ action: Selector? = nil) -> NSButton {
        let button = NSButton(image: symbol(symbolName), target: nil, action: action)
        button.isBordered = false
        button.refusesFirstResponder = true
        button.contentTintColor = .labelColor
        button.toolTip = tooltip
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }

    private static func symbol(_ name: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        return NSImage(systemSymbolName: name, accessibilityDescription: name)!.withSymbolConfiguration(config)!
    }

    static func format(_ seconds: Double, milliseconds: Bool = false) -> String {
        // A frame start of 5.6 s can be 5.5999999 in floating point, and that must not show as 5.599.
        let thousandths = Int(max(seconds, 0) * 1000 + 0.001)
        let total = thousandths / 1000
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        let text = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
        guard milliseconds else { return text }
        return text + String(format: ".%03d", thousandths % 1000)
    }
}

/// The position slider. It reports when the user holds and releases it.
///
/// A drag away from the slider scrubs slower, as in the iOS scrubber: half speed, quarter speed,
/// and then a fine level that moves one frame for a few points. The value follows the drag
/// relative to its start, so a change of level does not make the value jump.
final class ScrubSlider: NSSlider {
    enum Level {
        case normal, half, quarter, fine

        var name: String? {
            switch self {
            case .normal: nil
            case .half: "Half-speed scrubbing"
            case .quarter: "Quarter-speed scrubbing"
            case .fine: "Fine scrubbing"
            }
        }
    }

    /// The pointer over the slider: the time that a click there goes to, and the place in the window.
    struct Hover {
        let time: Double
        let x: CGFloat
    }

    private(set) var isScrubbing = false
    private(set) var level = Level.normal
    /// nil when the pointer leaves the slider, and when it does something else than look.
    var onHover: ((Hover?) -> Void)?
    private var hoverArea: NSTrackingArea?
    var onRelease: (() -> Void)?
    /// The right-click menu.
    var contextMenu: (() -> NSMenu?)?
    /// The seconds that one point of drag moves at the fine level.
    var fineSecondsPerPoint = 1.0 / 180

    var marks: (in: Double?, out: Double?) {
        get { (cell as? ScrubSliderCell)?.marks ?? (nil, nil) }
        set {
            (cell as? ScrubSliderCell)?.marks = newValue
            needsDisplay = true
        }
    }

    var bookmark: Double? {
        get { (cell as? ScrubSliderCell)?.bookmark }
        set {
            (cell as? ScrubSliderCell)?.bookmark = newValue
            needsDisplay = true
        }
    }

    var exportProgress: Double? {
        get { (cell as? ScrubSliderCell)?.exportProgress }
        set {
            (cell as? ScrubSliderCell)?.exportProgress = newValue
            needsDisplay = true
        }
    }

    override class var cellClass: AnyClass? {
        get { ScrubSliderCell.self }
        set {}
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onHover?(nil)
        return contextMenu?() ?? super.menu(for: event)
    }

    /// The value for a click at `point`. nil on the knob, because a click there keeps the value.
    private func value(at point: NSPoint, in cell: NSSliderCell) -> Double? {
        guard !cell.knobRect(flipped: isFlipped).insetBy(dx: -2, dy: -4).contains(point) else { return nil }
        let bar = cell.barRect(flipped: isFlipped)
        let fraction = (point.x - bar.minX - cell.knobThickness / 2) / max(bar.width - cell.knobThickness, 1)
        return minValue + Double(min(max(fraction, 0), 1)) * (maxValue - minValue)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard isEnabled, let cell = cell as? NSSliderCell else { return }
        let time = value(at: convert(event.locationInWindow, from: nil), in: cell) ?? doubleValue
        onHover?(Hover(time: time, x: event.locationInWindow.x))
    }

    override func mouseExited(with event: NSEvent) { onHover?(nil) }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window, let cell = cell as? NSSliderCell else { return }
        onHover?(nil)
        isScrubbing = true
        level = .normal
        let travel = max(cell.barRect(flipped: isFlipped).width - cell.knobThickness, 1)
        let range = maxValue - minValue

        // A click on the bar moves the knob there.
        let start = convert(event.locationInWindow, from: nil)
        var lastX = start.x
        if let value = value(at: start, in: cell) {
            doubleValue = value
            sendAction(action, to: target)
        }

        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            let point = convert(next.locationInWindow, from: nil)
            let distance = max(abs(point.y - bounds.midY) - bounds.height / 2, 0)
            level = switch distance {
            case ..<40: .normal
            case ..<90: .half
            case ..<140: .quarter
            default: .fine
            }
            let points = Double(point.x - lastX)
            lastX = point.x
            let secondsPerPoint = range / Double(travel)
            let delta = switch level {
            case .normal: points * secondsPerPoint
            case .half: points * secondsPerPoint / 2
            case .quarter: points * secondsPerPoint / 4
            case .fine: points * min(fineSecondsPerPoint, secondsPerPoint / 8)
            }
            doubleValue = min(max(doubleValue + delta, minValue), maxValue)
            sendAction(action, to: target)
        }

        isScrubbing = false
        level = .normal
        onRelease?()
    }
}

/// Draws the in and out marks on the slider bar, under the knob.
///
/// A band joins the marks. The in mark is a "[" bracket and the out mark is a "]" bracket,
/// taller than the bar. While an export runs, the band dims and fills from in to out.
/// The bookmark is a cyan flag.
final class ScrubSliderCell: NSSliderCell {
    var marks: (in: Double?, out: Double?) = (nil, nil)
    var bookmark: Double?
    var exportProgress: Double?

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        super.drawBar(inside: rect, flipped: flipped)
        guard maxValue > minValue else { return }
        let travel = rect.width - knobThickness
        func x(_ value: Double) -> CGFloat {
            (rect.minX + knobThickness / 2 + CGFloat((value - minValue) / (maxValue - minValue)) * travel).rounded()
        }
        if let bookmark {
            NSColor.systemCyan.setFill()
            flag(at: x(bookmark), in: rect, flipped: flipped).fill()
        }
        guard marks.in != nil || marks.out != nil else { return }
        let start = marks.in.map(x), end = marks.out.map(x)
        let left = start ?? end!, right = end ?? start!
        let band = NSRect(x: left, y: rect.midY - 2, width: max(right - left, 0), height: 4)
        let color = NSColor.systemYellow

        if let exportProgress {
            color.withAlphaComponent(0.3).setFill()
            band.fill()
            color.setFill()
            NSRect(x: band.minX, y: band.minY, width: band.width * CGFloat(min(max(exportProgress, 0), 1)), height: band.height).fill()
        } else {
            color.withAlphaComponent(0.85).setFill()
            band.fill()
        }

        color.setFill()
        if let start { bracket(at: start, opening: true, in: rect).fill() }
        if let end { bracket(at: end, opening: false, in: rect).fill() }
    }

    /// A stem across the bar with a small pennant at the top.
    private func flag(at x: CGFloat, in rect: NSRect, flipped: Bool) -> NSBezierPath {
        let height: CGFloat = 14, stem: CGFloat = 2, pennant: CGFloat = 5
        let down: CGFloat = flipped ? 1 : -1
        let top = rect.midY - down * height / 2
        let stemX = x - stem / 2
        let path = NSBezierPath(rect: NSRect(x: stemX, y: rect.midY - height / 2, width: stem, height: height))
        let pennantPath = NSBezierPath()
        pennantPath.move(to: NSPoint(x: stemX + stem, y: top))
        pennantPath.line(to: NSPoint(x: stemX + stem + pennant, y: top + down * pennant / 2))
        pennantPath.line(to: NSPoint(x: stemX + stem, y: top + down * pennant))
        pennantPath.close()
        path.append(pennantPath)
        return path
    }

    /// A "[" (opening) or "]" bracket. Its stem is on the mark, and its feet point into the range.
    private func bracket(at x: CGFloat, opening: Bool, in rect: NSRect) -> NSBezierPath {
        let height: CGFloat = 14, stem: CGFloat = 2, foot: CGFloat = 5, thickness: CGFloat = 2
        let top = rect.midY + height / 2, bottom = rect.midY - height / 2
        let stemX = x - stem / 2
        let footX = opening ? stemX : stemX + stem - foot
        let path = NSBezierPath(rect: NSRect(x: stemX, y: bottom, width: stem, height: height))
        path.append(NSBezierPath(rect: NSRect(x: footX, y: top - thickness, width: foot, height: thickness)))
        path.append(NSBezierPath(rect: NSRect(x: footX, y: bottom, width: foot, height: thickness)))
        return path
    }
}
