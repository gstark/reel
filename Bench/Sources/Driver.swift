import AppKit
import Libmpv

func wait(_ seconds: Double) async {
    if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
}

/// macOS draws no windows while the screen is locked, so no picture can be measured.
enum Screen {
    static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static func unlocked() async {
        guard isLocked else { return }
        fputs("The screen is locked. Unlock the Mac to continue.\n", stderr)
        while isLocked { await wait(1) }
        // The windows need a moment before they draw again.
        await wait(2)
    }
}

@MainActor
func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
    let deadline = now() + timeout
    while !condition() {
        if now() >= deadline { return false }
        await wait(0.005)
    }
    return true
}

@MainActor
final class Driver {
    let clip: Clip
    let controller: PlayerWindowController
    let window: NSWindow
    let player: MPVPlayer
    let navigator: FrameNavigator
    let slider: ScrubSlider
    var strip: FrameStripView { navigator.strip }
    var middle: FrameStripView.Slot? { strip.slots.isEmpty ? nil : strip.slots[strip.slots.count / 2] }
    var picture: Int? { FrameProbe.shared.picture }

    init(_ clip: Clip) {
        self.clip = clip
        FrameProbe.shared.reset()
        FrameProbe.shared.portrait = clip.rotation == 90
        controller = PlayerWindowController(url: clip.url) { _ in }
        func field<T>(_ object: Any, _ name: String) -> T {
            guard let value = Mirror(reflecting: object).descendant(name) as? T else {
                fatalError("Missing Reel field \(name)")
            }
            return value
        }
        player = field(controller, "player")
        navigator = field(controller, "navigator")
        let bar: ControlBar = field(controller, "controlBar")
        slider = field(bar, "slider")
        window = controller.window!
        mpv_set_property_string(player.handle, "mute", "yes")
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.animationBehavior = .none
        window.setFrameOrigin(NSPoint(x: -30000, y: 0))
        window.orderBack(nil)
        let fit = player.onVideoSize
        player.onVideoSize = { [weak window] size in
            fit?(size)
            window?.setFrameOrigin(NSPoint(x: -30000, y: 0))
        }
    }

    func ready() async -> Bool {
        guard await until(3, {
            player.duration > 0 && player.videoSize != nil && (clip.estimated || navigator.index != nil)
        }) else { return false }
        player.pause()
        navigator.select(0)
        return await until(3) { picture == clip.ids.first && middle?.image.flatMap(PictureID.read) == picture }
    }
}

enum Gesture: String, CaseIterable {
    case sweep, bursts, reversals, fine

    func fraction(_ progress: Double) -> Double {
        switch self {
        case .sweep: return 0.16 + 0.67 * progress
        case .fine: return 0.4 + 0.36 * progress
        case .reversals: return 0.15 + 0.64 * abs(1 - abs(3 * progress - 2))
        case .bursts:
            var seed: UInt32 = 731
            var from = 0.18
            for part in 0..<4 {
                seed = 1664525 &* seed &+ 1013904223
                let destination = 0.1 + 0.8 * Double(seed) / Double(UInt32.max)
                let phase = 4 * progress - Double(part)
                if phase <= 1 { return from + (destination - from) * min(phase * 2, 1) }
                from = destination
            }
            return from
        }
    }
}

struct Aim: Codable {
    let wall: Double
    let seconds: Double
    let position: Double
}

extension Driver {
    func mouse(_ type: NSEvent.EventType, _ view: NSView, _ horizontal: CGFloat, vertical: CGFloat = 0) -> NSEvent {
        let point = view.convert(NSPoint(x: horizontal, y: view.bounds.midY + vertical), to: nil)
        return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: now(),
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                  clickCount: 1, pressure: 1)!
    }

    func drag(_ gesture: Gesture, samples: Int) async -> Drag {
        await drag(fine: gesture == .fine, samples: samples, path: gesture.fraction)
    }

    func drag(fine: Bool, samples: Int, path: @escaping (Double) -> Double) async -> Drag {
        // mpv callbacks need the main queue inside the tracking loop.
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) { [self] in
                MainActor.assumeIsolated {
                    window.contentView?.layoutSubtreeIfNeeded()
                    guard let cell = slider.cell as? NSSliderCell else { fatalError("Missing slider cell") }
                    let bar = cell.barRect(flipped: slider.isFlipped)
                    @MainActor func event(_ index: Int) -> NSEvent {
                        let fraction = path(Double(min(index, samples)) / Double(samples))
                        let horizontal = bar.minX + cell.knobThickness / 2 + (bar.width - cell.knobThickness) * fraction
                        let type: NSEvent.EventType = index == 0 ? .leftMouseDown
                            : index > samples ? .leftMouseUp : .leftMouseDragged
                        return self.mouse(type, self.slider, horizontal,
                                          vertical: fine && index > 0 ? 240 : 0)
                    }
                    let tracking = Tracking(driver: self, count: samples + 2, event: event)
                    continuation.resume(returning: tracking.run())
                }
            }
        }
    }

    /// The middle frame for a skim: at the end of the first keyframe span, where exact seeks are slowest.
    var skimStart: Int { clip.frame(clip.keyframes[1]) - strip.slotCount }

    /// Move the pointer over the strip to the last slot and back to the first, one move for each 60 Hz tick.
    func skim(samples: Int) async -> Drag {
        let begin = now()
        var aims = [Aim]()
        for index in 0..<samples {
            await wait(begin + Double(index) / 60 - now())
            let phase = 2 * Double(index) / Double(samples - 1)
            let slot = Int((Double(strip.slotCount - 1) * (1 - abs(1 - phase))).rounded())
            let time = strip.slots[slot]?.time ?? 0
            aims.append(Aim(wall: now(), seconds: time, position: player.position))
            let offset = CGFloat(slot - strip.slotCount / 2) * (strip.slotWidth + 4)
            strip.mouseMoved(with: mouse(.mouseMoved, strip, strip.bounds.midX + offset))
        }
        return Drag(aims: aims, release: now(), fine: false)
    }

    func scroll(_ count: Int) {
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                            wheel1: -Int32(count), wheel2: 0, wheel3: 0)!
        strip.scrollWheel(with: NSEvent(cgEvent: wheel)!)
    }

    func step(_ forward: Bool) {
        let key = forward ? "." : ","
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: now(),
                                    windowNumber: window.windowNumber, context: nil, characters: key,
                                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: forward ? 47 : 43)
        let action = forward ? #selector(controller.nextFrame(_:)) : #selector(controller.previousFrame(_:))
        NSApp.sendAction(action, to: controller, from: event)
    }

    func prepare(_ frame: Int, playing: Bool = false) async -> Bool {
        navigator.select(clip.times[frame])
        guard await until(2, {
            self.player.isPaused && abs(self.player.position - self.clip.times[frame]) < 0.001
                && self.picture == self.clip.ids[frame] && self.navigator.isActive
        }) else { return false }
        if playing {
            controller.togglePlayPause(nil)
            return await until(1) { !player.isPaused && !navigator.isActive }
        }
        return true
    }
}

struct Drag: Codable {
    let aims: [Aim]
    let release: Double
    let fine: Bool
}

@MainActor
private final class Tracking: NSObject {
    let driver: Driver
    let event: (Int) -> NSEvent
    let count: Int
    let target: AnyObject?
    let action: Selector?
    var aims = [Aim]()
    var fine = false

    init(driver: Driver, count: Int, event: @escaping (Int) -> NSEvent) {
        self.driver = driver
        self.event = event
        self.count = count
        target = driver.slider.target
        action = driver.slider.action
    }

    @objc func move(_ slider: ScrubSlider) {
        aims.append(Aim(wall: now(), seconds: slider.doubleValue, position: driver.player.position))
        fine = fine || slider.level == .fine
        slider.sendAction(action, to: target)
    }

    func run() -> Drag {
        let slider = driver.slider
        let release = slider.onRelease
        var end = 0.0
        slider.target = self
        slider.action = #selector(move)
        slider.onRelease = {
            end = now()
            release?()
        }
        // Keep a fixed input schedule even if a slow draw delays delivery on the main thread.
        let start = DispatchTime.now()
        let queue = DispatchQueue(label: "ReelBench.input", qos: .userInteractive)
        for index in 1..<count {
            queue.asyncAfter(deadline: start + Double(index) / 60) { [self] in
                RunLoop.main.perform(inModes: [.eventTracking]) {
                    MainActor.assumeIsolated {
                        // Coalesce stale moves. Always deliver the final pointer position and release.
                        let next = start + Double(index + 1) / 60
                        guard index >= self.count - 2 || DispatchTime.now() < next else { return }
                        self.driver.window.postEvent(self.event(index), atStart: false)
                    }
                }
            }
        }
        slider.mouseDown(with: event(0))
        slider.target = target
        slider.action = action
        slider.onRelease = release
        return Drag(aims: aims, release: end, fine: fine)
    }
}

extension Driver {
    var fullStrip: Bool {
        strip.slots.count == strip.slotCount && strip.slots.allSatisfy { $0?.image != nil }
    }
}
