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
    timeLabelChecks()
}

private func timeLabelChecks() {
    check(ControlBar.timeText(.total, position: 40, duration: 1800) == "30:00", "total duration")
    check(ControlBar.timeText(.remaining, position: 1046, duration: 1800, speed: 2) == "−12:34",
          "remaining media time ignores speed")
    check(ControlBar.timeText(.realTime, position: 60, duration: 1860, speed: 2) == "−15:00 at 2×",
          "30 minutes left at double speed")
    check(ControlBar.timeText(.realTime, position: 0, duration: 1800, speed: 0.25) == "−2:00:00 at ¼×",
          "quarter speed adds hours")
    check(ControlBar.timeText(.realTime, position: 40, duration: 1800, speed: 2, forward: false) == "−0:20 at ◀ 2×",
          "backward playback ends at the start")
    for mode in [ControlBar.TimeMode.total, .remaining, .realTime] {
        check(ControlBar.timeText(mode, position: 40, duration: 0) == "--:--", "unknown duration for \(mode)")
    }
    check(ControlBar.timeText(.realTime, position: 60, duration: 60) == "−0:00 at 1×",
          "show normal speed at the end")
    check(ControlBar.timeText(.remaining, position: 61, duration: 60) == "−0:00", "position past the end")
    check(ControlBar.timeText(.realTime, position: 61, duration: 60, speed: 2, forward: false) == "−0:00 at ◀ 2×",
          "ignore a position past the end during backward playback")
}

/// The slider never gets near the edge of its own window, so this checks the rule without one.
func previewEdgeCheck() {
    let place = TimelinePreviewPanel.place(CGSize(width: 170, height: 120), pointer: 110,
                                           bar: NSRect(x: 100, y: 100, width: 600, height: 44),
                                           window: NSRect(x: 100, y: 100, width: 600, height: 400),
                                           visible: NSRect(x: 0, y: -500, width: 2000, height: 1500))
    check(place.minX == 100, "preview stays inside a wide window")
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
            await movingChecks(42, label: label)
            await travelChecks(42)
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
        await fastStepCheck(start)
        await laterSeekCheck(start)
        await endCheck(start)
        await travelChecks(start)
        if clip.keyframeSpan > 5 {
            await movingChecks(start, label: label)
            await abandonCheck()
        }
        if clip.repeated {
            await changeChecks()
        } else {
            await playbackChecks()
            await fileChecks()
        }
    }

    /// A slow seek must not hold back the slider, and new seeks must not hold back the picture.
    /// The moves take 4 seconds, because the time of one 4K seek varies between 0.3 and 1.3 seconds.
    func movingChecks(_ start: Int, label: String) async {
        guard await prepare(start) else { return check(false, "\(label) long fine drag setup \(evidence)") }
        let fine = await drag(.fine, samples: 240)
        let updates = fine.metrics(times: clip.times, ids: clip.ids, draws: FrameProbe.shared.draws)["updates"] ?? 0
        check(updates >= 4, "\(label) \(Int(updates)) pictures while a fine drag moves")
        await wait(1)
        let deep = skimStart
        if !clip.estimated, await prepare(deep), await until(2, { fullStrip && middle?.number == deep + 1 }) {
            let skim = await skim(samples: 240)
            let updates = skim.metrics(times: clip.times, ids: clip.ids, draws: FrameProbe.shared.draws)["updates"] ?? 0
            check(updates >= 2, "\(label) \(Int(updates)) pictures while a skim moves")
            navigator.select(clip.times[start])
        }
        guard clip.estimated else { return }
        let sweep = await drag(.sweep, samples: 120)
        let rate = sweep.metrics(times: clip.times, ids: clip.ids, draws: [])["inputHz"] ?? 0
        check(rate >= 12, "\(label) \(Int(rate)) slider inputs per second in a sweep")
        await wait(1)
    }

    /// A skip right after a frame seek. The frame seek must not hold the strip or the marks back.
    func laterSeekCheck(_ start: Int) async {
        guard await prepare(start) else { return check(false, "\(clip.name) later seek setup \(evidence)") }
        navigator.select(clip.times[start])
        controller.skipForward(nil)
        let agrees = { self.player.position > self.clip.times[start] + 4
            && self.stripAgrees(at: self.clip.frame(self.player.position + 0.0005)) }
        check(await until(3) { agrees() } && navigator.currentFrame == clip.frame(player.position + 0.0005),
              "\(clip.name) strip follows a skip after a frame seek, "
              + "middle \((middle?.number ?? 0) - 1) \(evidence)")
    }

    /// The end of the file is the place where mpv has the least to report. The next drag must still work.
    func endCheck(_ start: Int) async {
        guard await prepare(start) else { return check(false, "\(clip.name) end setup \(evidence)") }
        _ = await drag(fine: false, samples: 24) { 0.5 + 0.5 * $0 }
        let last = clip.count - 1
        check(await until(3) { matches(last) && middle?.number == clip.count },
              "\(clip.name) drag to the end expected \(last) \(evidence)")
        let back = await drag(fine: false, samples: 24) { 1 - 0.53 * $0 }
        let target = clip.frame(back.aims.last?.seconds ?? 0)
        check(await until(3) { matches(target) }, "\(clip.name) drag back from the end expected \(target) \(evidence)")
    }

    /// The strip, its ticks, and the picture show the same place after rapid travel with reversals.
    func travelChecks(_ start: Int) async {
        guard await prepare(start) else { return check(false, "\(clip.name) travel setup \(evidence)") }
        var target = start
        for delta in [10, 10, -10, 10, -10, 10] {
            for _ in 0..<4 {
                scroll(delta)
                target += delta
                await wait(0.01)
            }
        }
        // mpv can combine frame steps in Matroska, so the picture decides where the travel ended.
        let agrees = { self.stripAgrees(at: self.clip.estimated ? self.clip.frame(self.player.position) : target) }
        let settled = await until(4) { agrees() }
        await wait(0.5)
        check(settled && agrees(), "\(clip.name) strip, ticks, and picture agree after travel, "
              + "middle \(middle.map { clip.frame($0.time + 0.0005) } ?? -1) \(evidence)")
        guard !clip.estimated else { return }
        let half = strip.slotCount / 2
        for delta in [half, -half, -half] {
            // The strip read ahead at rest, so a short travel shows no empty slot.
            await wait(1)
            scroll(delta)
            target += delta
            let moved = await until(0.5) { middle?.number == target + 1 }
            check(moved && fullStrip, "\(clip.name) \(delta) frames of travel use prefetched frames")
            _ = await until(2) { stripAgrees(at: target) }
        }
    }

    func stripAgrees(at frame: Int) -> Bool {
        guard fullStrip, picture == clip.ids[frame], abs(player.position - clip.times[frame]) < 0.001 else { return false }
        return slotsAgree(at: frame)
    }

    func slotsAgree(at frame: Int) -> Bool {
        let half = strip.slotCount / 2
        return fullStrip && zip(frame - half...frame + half, strip.slots).allSatisfy { expected, slot in
            guard let slot, clip.times.indices.contains(expected) else { return false }
            return abs(slot.time - clip.times[expected]) < 0.001
                && slot.image.flatMap(PictureID.read) == clip.ids[expected]
                && slot.changed == (expected > 0 && clip.ids[expected] != clip.ids[expected - 1])
        }
    }

    /// A jump away from a strip that still loads must not decode the abandoned frames first.
    func abandonCheck() async {
        guard await prepare(100) else { return check(false, "\(clip.name) abandon setup \(evidence)") }
        await wait(1)
        let start = Thumbnails.shared.total
        navigator.select(clip.times[1650])
        await wait(0.1)
        navigator.select(clip.times[450])
        let filled = await until(2) { middle?.number == 451 && fullStrip }
        let count = Thumbnails.shared.total - start
        check(filled && count <= strip.slotCount + 5, "\(clip.name) \(count) thumbnails for one strip after a jump")
        await wait(0.5)
    }

    /// Steps that arrive before mpv shows the earlier ones. In the 4K clip, one seek takes longer than the pause between steps.
    func fastStepCheck(_ start: Int) async {
        let count = 30
        guard await prepare(start) else { return check(false, "\(clip.name) fast steps setup \(evidence)") }
        for _ in 0..<count {
            step(true)
            await wait(0.05)
        }
        check(await until(2) { matches(start + count) && middle?.number == start + count + 1 },
              "\(clip.name) \(count) fast steps expected \(start + count) \(evidence)")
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
                navigator.markIn()
                check(navigator.currentFrame == target && navigator.inPoint.map(clip.frame) == target,
                      "\(name) mark just after release \(navigator.inPoint ?? -1) expected \(target)")
                navigator.clearMarks()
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
