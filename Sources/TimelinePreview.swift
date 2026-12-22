import AppKit

/// The picture, the time, and the frame number of the place under the pointer on the timeline.
///
/// It only looks: it never seeks, and it reads its pictures with its own reader.
final class TimelinePreview {
    /// The size of the upright video. Without it, the file has no video and no preview.
    var videoSize: CGSize?

    private let panel = TimelinePreviewPanel()
    private let loader: PreviewLoader
    private var index: FrameIndex?

    init(url: URL) {
        loader = PreviewLoader(url: url)
        loader.onPicture = { [weak self] picture in
            guard let self else { return }
            // The text always belongs to the picture on screen, not to the pointer.
            let number = index.map { " (frame \($0.frame(at: picture.time) + 1))" } ?? ""
            panel.show(picture.image, text: ControlBar.format(picture.time, milliseconds: true) + number)
        }
    }

    /// Call when it is known if the file has a frame index.
    func start(index: FrameIndex?) {
        self.index = index
        loader.start(index: index)
    }

    /// Show the preview for `time`. `x` is the pointer and `bar` is the control bar, both on the screen.
    func show(_ time: Double, of duration: Double, at x: CGFloat, bar: NSRect, in window: NSWindow) {
        guard let videoSize else { return }
        let longest = ControlBar.format(duration, milliseconds: true) + (index.map { " (frame \($0.count))" } ?? "")
        panel.fit(videoSize, longestText: longest)
        // Without a picture yet, the text is the time of the pointer.
        if !panel.hasPicture { panel.show(nil, text: ControlBar.format(time, milliseconds: true)) }
        let scale = window.backingScaleFactor
        loader.move(to: time, size: CGSize(width: panel.pictureSize.width * scale, height: panel.pictureSize.height * scale))
        panel.show(at: x, bar: bar, in: window)
    }

    func hide() {
        panel.hide()
        loader.stop()
    }

    func close() {
        hide()
        loader.release()
    }
}

/// A small dark panel that floats over the player window. It takes no input, so the frame strip
/// under it still works, and the player window stays the key window.
final class TimelinePreviewPanel: NSPanel {
    private static let pictureSide: CGFloat = 160
    private static let gap: CGFloat = 6
    private static let inset: CGFloat = 5
    private static let textHeight: CGFloat = 15

    private let picture = CALayer()
    private let label = NSTextField(labelWithString: "")
    /// The size of the picture in points.
    private(set) var pictureSize = CGSize.zero

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        appearance = NSAppearance(named: .darkAqua)

        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
        view.layer?.cornerRadius = 8
        view.layer?.borderWidth = 0.5
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
        picture.backgroundColor = NSColor(white: 0.05, alpha: 1).cgColor
        picture.cornerRadius = 4
        picture.masksToBounds = true
        // Without this, each new picture fades in.
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        view.layer?.addSublayer(picture)
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .labelColor
        label.alignment = .center
        view.addSubview(label)
        contentView = view
    }

    /// The size depends only on the video and its longest text, so it stays the same while the pointer moves.
    func fit(_ video: CGSize, longestText: String) {
        let scale = min(1, Self.pictureSide / video.width, Self.pictureSide / video.height)
        let size = CGSize(width: max((video.width * scale).rounded(), 1), height: max((video.height * scale).rounded(), 1))
        // The text field draws its text a few points in from each edge.
        let textWidth = ceil((longestText as NSString).size(withAttributes: [.font: label.font!]).width) + 6
        let content = CGSize(width: max(size.width, textWidth) + 2 * Self.inset,
                             height: size.height + Self.textHeight + 3 * Self.inset - 2)
        guard size != pictureSize || content != frame.size else { return }
        pictureSize = size
        setContentSize(content)
        picture.frame = CGRect(x: ((content.width - size.width) / 2).rounded(), y: content.height - Self.inset - size.height,
                               width: size.width, height: size.height)
        label.frame = CGRect(x: 0, y: Self.inset - 2, width: content.width, height: Self.textHeight)
    }

    var hasPicture: Bool { picture.contents != nil }

    func show(_ image: CGImage?, text: String) {
        picture.contents = image
        label.stringValue = text
    }

    func show(at x: CGFloat, bar: NSRect, in window: NSWindow) {
        // The window can cover two screens. The panel belongs on the one with the pointer.
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: x, y: bar.midY)) } ?? window.screen
        guard let visible = screen?.visibleFrame else { return }
        setFrameOrigin(Self.place(frame.size, pointer: x, bar: bar, window: window.frame, visible: visible).origin)
        if parent == nil { window.addChildWindow(self, ordered: .above) }
    }

    func hide() {
        parent?.removeChildWindow(self)
        orderOut(nil)
        picture.contents = nil
    }

    /// Below the bar, or above it when there is no space below. Inside the screen, and also inside
    /// the visible part of the window when that part is wide enough.
    static func place(_ size: CGSize, pointer x: CGFloat, bar: NSRect, window: NSRect, visible: NSRect) -> NSRect {
        let inWindow = window.intersection(visible)
        let limits = inWindow.width >= size.width ? inWindow : visible
        let below = bar.minY - gap - size.height
        return NSRect(x: min(max((x - size.width / 2).rounded(), limits.minX), limits.maxX - size.width),
                      y: below >= visible.minY ? below : bar.maxY + gap,
                      width: size.width, height: size.height)
    }
}
