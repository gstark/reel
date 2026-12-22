import AppKit

var failures = 0
var checks = 0
func check(_ passed: Bool, _ name: String) {
    checks += 1
    defer { fflush(stdout) }
    if !passed { failures += 1 }
    print(passed ? "ok" : "FAIL", name)
}

func instrumentChecks() {
    let grid = (0..<16).flatMap { (0xd125 >> $0) & 1 == 1 ? [0, 255] : [255, 0] }
    check(PictureID.decode(grid) == 293, "read a known picture")
    check(PictureID.decode(grid) != 294, "reject the adjacent picture")
    var broken = grid
    broken[0] = broken[1]
    check(PictureID.decode(broken) == nil, "reject a damaged pair")
    check(PictureID.decode(Array(repeating: 127, count: 32)) == nil, "reject an unreadable picture")
    let aims = [Aim(wall: 1, seconds: 0, position: 0), Aim(wall: 1.1, seconds: 1, position: 1)]
    let drag = Drag(aims: aims, release: 1.2, fine: false)
    let draws = [Draw(wall: 0.9, id: 0, costMS: 1), Draw(wall: 1.25, id: 1, costMS: 2)]
    let result = drag.metrics(times: [0, 1], ids: [0, 1], draws: draws)
    check(result["errorFramesMax"] == 1 && abs((result["exactMS"] ?? 0) - 50) < 0.01,
          "detect a wrong frame and a 50 ms correction")
    let wrong = drag.metrics(times: [0, 1], ids: [0, 1], draws: [draws[0]])
    check(wrong["exactMS"] == nil && wrong["held"] == 0, "reject a missed release despite matching time-pos")
}

extension Driver {
    func regression() async {
        let label = clip.name + (clip.estimated ? " (times and estimates only)" : "")
        let initialCount = Thumbnails.shared.total
        guard await ready() else { return check(false, "\(label) opening picture or thumbnail missing") }
        let sample = Usage(pid: getpid())
        check((sample?.mib ?? 0) > 0 && (sample?.cpu ?? 0) > 0, "\(label) process counters")
        check(picture == 0 && middle?.image.flatMap(PictureID.read) == 0, "\(label) opening picture and thumbnail")
        check(picture != clip.ids[clip.changes[0]], "\(label) reject a different picture on screen")
        if clip.estimated {
            check(navigator.index == nil && middle?.number == nil, "\(label) strip uses times")
            step(true)
            check(await until(2) { player.position > 0 && abs((middle?.time ?? -1) - player.position) < 0.001
                && player.int("estimated-frame-number") != nil }, "\(label) forward step updates time and estimate")
            let previous = player.position
            step(false)
            check(await until(2) { player.position < previous && abs((middle?.time ?? -1) - player.position) < 0.001 },
                  "\(label) backward step updates time")
            return
        }
        check(Thumbnails.shared.total > initialCount, "\(label) count strip decodes")
        check(navigator.index?.count == clip.count && zip(navigator.index!.times, clip.times).allSatisfy {
            abs($0 - $1) < 0.0005
        }, "\(label) frame starts match ffprobe")
        let start = clip.repeated ? clip.changes[0] - 2 : 42
        guard await prepare(start) else { return check(false, "\(label) seek to \(start) \(evidence)") }
        var frame = start
        for forward in [true, true, true, false, false, false] {
            step(forward)
            frame += forward ? 1 : -1
            let landed = await until(1) { self.matches(frame) }
            await wait(1)
            check(landed && matches(frame), "\(label) step and hold \(frame) \(evidence)")
        }
        await dragChecks(start, label: label)
        await skimCheck(start)
        if clip.repeated {
            await changeChecks()
        } else {
            await playbackChecks()
            await fileChecks()
        }
    }

    func dragChecks(_ start: Int, label: String) async {
        for playing in [false, true] {
            for gesture in [Gesture.sweep, .fine] {
                let name = "\(label) \(gesture.rawValue) from \(playing ? "playing" : "paused")"
                guard await prepare(start, playing: playing) else {
                    check(false, "\(name) setup \(evidence)")
                    continue
                }
                let drag = await drag(gesture, samples: 24)
                guard let last = drag.aims.last, drag.fine == (gesture == .fine), drag.release > 0 else {
                    check(false, "\(name) slider tracking"); continue
                }
                let target = clip.frame(last.seconds)
                await wait(drag.release + 1 - now())
                let draws = FrameProbe.shared.draws
                let hit = draws.last(where: { $0.wall <= drag.release })?.id == clip.ids[target]
                    || draws.contains { $0.wall > drag.release && $0.id == clip.ids[target] }
                // Playback continues after a drag that started in motion, so the picture must move on from the target.
                let settled = playing ? continues(from: target, after: drag.release) : matches(target)
                check(hit && settled,
                      "\(name) release \(last.seconds) s expected \(target) hit=\(hit) +1s \(evidence)")
                if !playing {
                    _ = await until(3) { middle?.image != nil && middle?.number == target + 1 }
                    let slot = middle
                    let thumb = slot?.image.flatMap(PictureID.read)
                    check(slot?.number == target + 1 && thumb == clip.ids[target]
                          && matches(target), "\(name) middle number \(slot?.number ?? -1) "
                          + "thumbnail \(thumb ?? -1) expected ID \(clip.ids[target])")
                }
            }
        }
    }

    var evidence: String {
        "ID \(picture.map(String.init) ?? "unreadable") at \(player.position) s"
    }

    func matches(_ frame: Int) -> Bool {
        picture == clip.ids[frame] && clip.frame(player.position) == frame && navigator.currentFrame == frame
    }

    /// Playback runs on from `frame`, and no picture before it shows after it first appeared.
    func continues(from frame: Int, after release: Double) -> Bool {
        let shown = FrameProbe.shared.draws.filter { $0.wall > release }.compactMap(\.id)
            .drop { $0 != clip.ids[frame] }
        return !player.isPaused && player.position > clip.times[frame]
            && zip(shown, shown.dropFirst()).allSatisfy { $0 <= $1 }
    }

    func skimCheck(_ start: Int) async {
        guard await prepare(start), await until(2, { self.middle?.number == start + 1 && self.fullStrip }) else {
            return check(false, "\(clip.name) skim setup \(evidence)")
        }
        let offset = 2
        let horizontal = strip.bounds.midX + CGFloat(offset) * (strip.slotWidth + 4)
        strip.mouseMoved(with: mouse(.mouseMoved, strip, horizontal))
        check(await until(1) { matches(start + offset) }, "\(clip.name) skim \(start + offset) \(evidence)")
        strip.mouseExited(with: NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
            timestamp: now(), windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            trackingNumber: 0, userData: nil)!)
        check(await until(1) { matches(start) }, "\(clip.name) leave restores \(start) \(evidence)")
    }

    func changeChecks() async {
        for frame in clip.changes {
            let loaded = await prepare(frame)
            let complete = await until(2) { middle?.number == frame + 1 && fullStrip }
            let ticks = strip.slots.compactMap { slot in slot?.changed == true ? slot?.number : nil }
            check(loaded && complete && ticks == [frame + 1], "\(clip.name) change tick \(frame + 1) got \(ticks)")
        }
        guard await prepare(0) else { return check(false, "change search setup") }
        for forward in [true, false] {
            let targets = forward ? clip.changes : Array(clip.changes.dropLast().reversed()) + [0]
            for target in targets {
                navigator.findChange(forward: forward)
                let found = await until(3) { matches(target) }
                check(found, "\(clip.name) \(forward ? "next" : "previous") change \(target) \(evidence)")
            }
            navigator.findChange(forward: forward)
            let status = forward ? "No change after this frame" : "No change before this frame"
            check(await until(3) { window.subtitle == status }, "\(clip.name) \(status)")
        }
    }

    /// Media seconds per second on screen. nil means too few new pictures.
    func pictureRate(since begin: Double) -> Double? {
        let readable = FrameProbe.shared.draws.filter { $0.id.map(clip.times.indices.contains) ?? false }
        // A redraw shows an old picture again, so only the first draw of each picture gives its time.
        let draws = zip(readable, readable.dropFirst()).filter { $0.id != $1.id && $1.wall >= begin }.map(\.1)
        guard let early = draws.first, let late = draws.last, late.wall - early.wall > 0.7 else { return nil }
        return (clip.times[late.id!] - clip.times[early.id!]) / (late.wall - early.wall)
    }

    func playbackChecks() async {
        for rate in [0.5, 1, 2, 4] {
            guard await prepare(32) else { check(false, "\(clip.name) rate setup \(evidence)"); continue }
            player.setPlaybackSpeed(rate)
            controller.togglePlayPause(nil)
            // After a seek and a resume, mpv can drop pictures while the audio output starts.
            // Sample again until the rate settles. A rate that stays wrong still fails.
            var measured: Double?
            for _ in 0..<3 {
                await wait(0.45)
                let begin = now()
                // Slow playback needs a longer sample, so a long frame gap does not fill it.
                await wait(max(1.6, 1.6 / rate))
                measured = pictureRate(since: begin)
                if let measured, abs(measured / rate - 1) <= 0.15 { break }
            }
            controller.togglePlayPause(nil)
            await wait(0.35)
            check(player.isPaused && matches(clip.frame(player.position)), "\(clip.name) resume and pause \(evidence)")
            check(measured.map { abs($0 / rate - 1) <= 0.15 } ?? false,
                  "\(clip.name) settles at \(rate)x ±15% measured \(measured ?? 0)x")
        }
        player.setPlaybackSpeed(1)
    }
}
