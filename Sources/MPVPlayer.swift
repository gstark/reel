import Foundation
import Libmpv

/// Thin wrapper around a libmpv handle. All callbacks run on the main thread.
final class MPVPlayer {
    private(set) var handle: OpaquePointer?

    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPaused = false
    private(set) var speed: Double = 1
    /// The speed for normal playback. Play, stop, and the first J or L press use it.
    private(set) var playbackSpeed: Double = 1
    /// False while mpv plays backward (`play-direction=backward`).
    private(set) var isForward = true
    private(set) var videoSize: CGSize?
    /// The frame rate that the file states, or 0.
    private(set) var containerFPS: Double = 0

    var onStateChange: (() -> Void)?
    var onVideoSize: ((CGSize) -> Void)?
    var onFileLoaded: (() -> Void)?
    var onError: ((String) -> Void)?

    /// The time of the newest exact seek, until mpv shows its frame. `position` can still be older.
    /// A later seek from any source replaces it.
    var seekTarget: Double? { seek?.target }

    /// True until mpv shows the result of the newest seek.
    var isSeeking: Bool { seek != nil }

    /// True while a seek that follows the pointer runs, and for a moment after it, because the
    /// pointer often still moves.
    var isScrubbing: Bool {
        guard let scrubbed else { return false }
        return isSeeking || Date().timeIntervalSince(scrubbed.date) < Self.scrubRest
    }

    static let scrubRest = 0.15

    /// The newest seek, until mpv reports that it is done.
    private var seek: (id: UInt64, target: Double?, stage: SeekStage)?
    private var lastSeekID: UInt64 = 0

    private struct ScrubTarget: Equatable {
        let time: Double
        let exact: Bool
    }

    /// The last target that a scrub sent. Any other seek removes it.
    private var scrubbed: (target: ScrubTarget, date: Date)?
    /// The newest scrub target, while the seek to an older one runs.
    private var nextScrub: ScrubTarget?

    /// mpv tells that a seek is done, but not which one. A restart belongs to the newest seek only
    /// after mpv accepted the command and then started a seek.
    private enum SeekStage { case sent, accepted, running }

    private var displayWidth: Int64 = 0
    private var displayHeight: Int64 = 0

    init() {
        guard let handle = mpv_create() else { fatalError("mpv_create failed") }
        self.handle = handle

        setOption("vo", "libmpv")
        setOption("hwdec", "auto-safe")
        setOption("keep-open", "yes")
        setOption("idle", "yes")
        setOption("input-default-bindings", "no")
        setOption("input-vo-keyboard", "no")
        setOption("osc", "no")
        // Use the display ICC profile that VideoLayer passes to the render context.
        setOption("icc-profile-auto", "yes")

        guard mpv_initialize(handle) >= 0 else { fatalError("mpv_initialize failed") }

        mpv_observe_property(handle, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "play-direction", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 0, "container-fps", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "dwidth", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 0, "dheight", MPV_FORMAT_INT64)

        // The callback holds a retained reference. `destroy()` releases it.
        mpv_set_wakeup_callback(handle, { context in
            let player = Unmanaged<MPVPlayer>.fromOpaque(context!).takeUnretainedValue()
            DispatchQueue.main.async { player.drainEvents() }
        }, Unmanaged.passRetained(self).toOpaque())
    }

    /// The render context must be freed before this is called.
    func destroy() {
        guard let handle else { return }
        mpv_set_wakeup_callback(handle, nil, nil)
        self.handle = nil
        cancelScrub()
        seek = nil
        mpv_terminate_destroy(handle)
        Unmanaged.passUnretained(self).release()
    }

    // MARK: - Commands

    func load(_ url: URL) {
        command("loadfile", url.isFileURL ? url.path : url.absoluteString)
    }

    /// Play resumes forward at the playback speed.
    func togglePause() {
        if isPaused { play(forward: true, speed: playbackSpeed) } else { pause() }
    }

    /// Playback at the old playback speed changes to the new one. Faster J and L playback stays as it is.
    func setPlaybackSpeed(_ value: Double) {
        if speed == playbackSpeed { command("set", "speed", String(value)) }
        playbackSpeed = value
    }

    func play(forward: Bool, speed: Double) {
        if forward != isForward { command("set", "play-direction", forward ? "forward" : "backward") }
        if speed != self.speed { command("set", "speed", String(speed)) }
        command("set", "pause", "no")
    }

    /// Pause and go back to the playback speed.
    func stop() {
        pause()
        if speed != playbackSpeed { command("set", "speed", String(playbackSpeed)) }
    }

    /// Frame steps pause first, so this must not wait for the mpv core.
    func pause() { command("set", "pause", "yes") }

    func seek(by seconds: Double) {
        sendSeek(seconds, "relative+exact", target: nil)
    }

    func seek(to seconds: Double, exact: Bool) {
        sendSeek(seconds, exact ? "absolute+exact" : "absolute+keyframes", target: exact ? seconds : nil)
    }

    /// A seek that follows the pointer. A new seek interrupts the one before it, and then no frame
    /// reaches the screen. So one seek runs at a time, and the newest target waits for it.
    func scrub(to seconds: Double, exact: Bool) {
        let target = ScrubTarget(time: seconds, exact: exact)
        nextScrub = nil
        guard target != scrubbed?.target else { return }
        // Do not wait forever, because mpv does not always report the end of a seek.
        if seek != nil, let scrubbed, Date().timeIntervalSince(scrubbed.date) < 3 {
            nextScrub = target
        } else {
            sendScrub(target)
        }
    }

    /// The pointer let go. The exact seek starts at once, unless the last scrub already goes to this time.
    func endScrub(at seconds: Double) {
        let isSame = scrubbed?.target == ScrubTarget(time: seconds, exact: true)
        nextScrub = nil
        // Playback moves on after a seek, so then only a running seek still ends at this time.
        if isSame && (seek != nil || isPaused) {
            scrubbed = nil
        } else {
            seek(to: seconds, exact: true)
        }
    }

    private func sendScrub(_ target: ScrubTarget) {
        seek(to: target.time, exact: target.exact)
        scrubbed = (target, Date())
    }

    private func sendSeek(_ seconds: Double, _ flags: String, target: Double?) {
        cancelScrub()
        lastSeekID += 1
        seek = (lastSeekID, target, .sent)
        command("seek", String(seconds), flags, id: lastSeekID)
    }

    private func cancelScrub() {
        scrubbed = nil
        nextScrub = nil
    }

    func stepFrame(forward: Bool) {
        cancelScrub()
        seek = nil
        // In backward playback mode, mpv swaps the direction of the two commands.
        command(forward == isForward ? "frame-step" : "frame-back-step")
    }

    /// Loop playback between two times. nil turns the loop off.
    func setLoop(_ range: ClosedRange<Double>?) {
        command("set", "ab-loop-a", range.map { String($0.lowerBound) } ?? "no")
        command("set", "ab-loop-b", range.map { String($0.upperBound) } ?? "no")
    }

    func string(_ property: String) -> String? {
        guard let handle, let value = mpv_get_property_string(handle, property) else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    func int(_ property: String) -> Int? {
        guard let handle else { return nil }
        var value: Int64 = 0
        return mpv_get_property(handle, property, MPV_FORMAT_INT64, &value) >= 0 ? Int(value) : nil
    }

    private func command(_ args: String..., id: UInt64 = 0) {
        guard let handle else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) } + [nil]
        defer { cargs.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
        mpv_command_async(handle, id, &cargs)
    }

    private func setOption(_ name: String, _ value: String) {
        mpv_set_option_string(handle, name, value)
    }

    // MARK: - Events

    private func drainEvents() {
        while let handle, let event = mpv_wait_event(handle, 0)?.pointee, event.event_id != MPV_EVENT_NONE {
            switch event.event_id {
            case MPV_EVENT_PROPERTY_CHANGE:
                handleProperty(event.data.assumingMemoryBound(to: mpv_event_property.self).pointee)
            case MPV_EVENT_FILE_LOADED:
                onFileLoaded?()
            case MPV_EVENT_COMMAND_REPLY where event.reply_userdata == seek?.id:
                if event.error < 0 { endSeek() } else { seek?.stage = .accepted }
            case MPV_EVENT_SEEK where seek?.stage == .accepted:
                seek?.stage = .running
            case MPV_EVENT_PLAYBACK_RESTART where seek?.stage == .running:
                if let nextScrub {
                    sendScrub(nextScrub)
                } else {
                    // The observed position can arrive after this event. Ask for it, so the target
                    // stays valid until the position replaces it.
                    mpv_get_property_async(handle, seek!.id, "time-pos", MPV_FORMAT_DOUBLE)
                }
            case MPV_EVENT_GET_PROPERTY_REPLY where event.reply_userdata == seek?.id:
                if event.error >= 0 {
                    position = event.data.assumingMemoryBound(to: mpv_event_property.self).pointee
                        .data.load(as: Double.self)
                }
                endSeek()
            case MPV_EVENT_END_FILE:
                cancelScrub()
                endSeek()
                let endFile = event.data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                if endFile.reason == MPV_END_FILE_REASON_ERROR {
                    onError?(String(cString: mpv_error_string(endFile.error)))
                }
            default:
                break
            }
        }
    }

    private func endSeek() {
        seek = nil
        if let nextScrub { sendScrub(nextScrub) }
        onStateChange?()
    }

    private func handleProperty(_ property: mpv_event_property) {
        let name = String(cString: property.name)
        let data = property.data

        switch name {
        case "time-pos":
            position = data?.load(as: Double.self) ?? 0
        case "duration":
            duration = data?.load(as: Double.self) ?? 0
        case "container-fps":
            containerFPS = data?.load(as: Double.self) ?? 0
        case "pause":
            isPaused = (data?.load(as: Int32.self) ?? 0) != 0
        case "speed":
            speed = data?.load(as: Double.self) ?? 1
        case "play-direction":
            let value = data?.load(as: UnsafePointer<CChar>?.self).map { String(cString: $0) }
            isForward = value != "backward"
        case "dwidth", "dheight":
            let value = data?.load(as: Int64.self) ?? 0
            if name == "dwidth" { displayWidth = value } else { displayHeight = value }
            updateVideoSize()
            return
        default:
            return
        }
        onStateChange?()
    }

    private func updateVideoSize() {
        guard displayWidth > 0, displayHeight > 0 else { return }
        let size = CGSize(width: CGFloat(displayWidth), height: CGFloat(displayHeight))
        guard size != videoSize else { return }
        videoSize = size
        onVideoSize?(size)
    }
}
