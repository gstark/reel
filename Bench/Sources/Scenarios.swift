import AppKit

struct Trial: Codable {
    let clip: String
    let scenario: String
    var metrics: Metrics
    var draws: [Draw]
    var drag: Drag?
}

@MainActor
func benchmark(_ options: Options, clips: [Clip]) async throws {
    let names = ["strip", "skim", "steps"] + Gesture.allCases.map(\.rawValue)
    let scenarios = names.flatMap { name in
        name == "strip" || name == "skim" ? [name] : [name + "-paused", name + "-playing"]
    }.filter { name in
        guard let filter = options.scenario else { return true }
        return name == filter || name.hasPrefix(filter + "-")
    }
    guard !scenarios.isEmpty else { throw Problem("Unknown scenario. Choose \(names.joined(separator: ", ")).") }
    var report = try Report(options)
    let existing = Usage.decoders()
    for run in 1...options.runs {
        for clip in clips {
            let driver = Driver(clip)
            defer { driver.window.close() }
            var ready = false
            repeat {
                await Screen.unlocked()
                ready = await driver.ready()
            } while !ready && Screen.isLocked
            guard ready else { throw Problem("Cannot read \(clip.name) opening draw and thumbnail") }
            let new = Usage.decoders().subtracting(existing)
            let decoder = new.count == 1 ? new.first : nil
            for name in scenarios {
                fputs("Run \(run) \(clip.name) \(name)\n", stderr)
                var trial: Trial?
                while trial == nil {
                    await Screen.unlocked()
                    do {
                        let result = try await driver.measure(name, decoder: decoder, quick: options.quick)
                        // A lock during the trial makes it invalid, so run it again.
                        if !Screen.isLocked { trial = result }
                    } catch where Screen.isLocked {}
                }
                report.trials.append(trial!)
            }
        }
    }
    try report.write()
}

extension Driver {
    func measure(_ name: String, decoder: pid_t?, quick: Bool) async throws -> Trial {
        let playing = name.hasSuffix("-playing")
        let start = name == "strip" ? 32 : name == "skim" ? skimStart : 42
        guard await prepare(start) else { throw Problem("Cannot prepare \(clip.name) \(name) \(evidence)") }
        _ = await until(2) { fullStrip && abs((middle?.time ?? -1) - clip.times[start]) < 0.001 }
        let pids = [getpid(), decoder].compactMap { $0 }
        let before = pids.map { Usage(pid: $0)?.mib ?? 0 }
        if playing {
            controller.togglePlayPause(nil)
            guard await until(1, { !player.isPaused && !navigator.isActive }) else {
                throw Problem("Cannot start \(clip.name) playback")
            }
        }
        let meters = zip(pids, before).compactMap { Meter($0, idle: $1) }
        let counter = StripCounter(self)
        let begin = now()
        var trial = Trial(clip: clip.name, scenario: name, metrics: [:], draws: [])
        var lastInput = try await perform(name, quick: quick, trial: &trial, counter: counter, start: start)
        recordDraws(&trial, begin: begin)
        trial.metrics["activeSeconds"] = now() - begin
        for meter in meters {
            let prefix = meter.pid == getpid() ? "app" : "decoder"
            let idle = before[pids.firstIndex(of: meter.pid)!]
            trial.metrics.merge(meter.stop(prefix: prefix, idle: idle)) { _, value in value }
        }
        if !player.isPaused {
            player.pause()
            lastInput = now()
        }
        let deadline = lastInput + (quick ? 0.2 : 2)
        while now() < deadline {
            counter.sample()
            await wait(min(deadline - now(), 0.05))
        }
        counter.sample()
        trial.metrics["thumbnails"] = Double(counter.count)
        for pid in pids {
            trial.metrics[(pid == getpid() ? "app" : "decoder") + "AfterMiB"] = Usage(pid: pid)?.mib
        }
        return trial
    }

    private func recordDraws(_ trial: inout Trial, begin: Double) {
        let draws = FrameProbe.shared.draws
        trial.draws = Array(draws.suffix(from: draws.lastIndex { $0.wall < begin } ?? 0))
        if let drag = trial.drag {
            trial.metrics = drag.metrics(times: clip.times, ids: clip.ids, draws: trial.draws)
            trial.metrics["endTime"] = player.position
            // Playback moves on from the target, so only a paused drag can hold it.
            if !player.isPaused { trial.metrics["held"] = nil }
            // The pointer rests on each slot for a few ticks, and a rest ends a stall.
            if trial.scenario == "skim" { trial.metrics["stallMS"] = nil }
        }
        let active = trial.draws.filter { $0.wall >= begin }
        trial.metrics["draws"] = Double(active.count)
        trial.metrics["unreadableDraws"] = Double(active.filter { $0.id == nil }.count)
        if !active.isEmpty {
            trial.metrics["probeMS"] = percentile(active.map(\.costMS), 0.5)
            trial.metrics["probeP90MS"] = percentile(active.map(\.costMS), 0.9)
        }
    }

    private func perform(_ name: String, quick: Bool, trial: inout Trial,
                         counter: StripCounter, start: Int) async throws -> Double {
        var lastInput = now()
        if name == "strip" {
            return await travel(start, quick: quick, counter: counter, metrics: &trial.metrics)
        } else if name == "skim" {
            let skim = await skim(samples: quick ? 36 : 120)
            lastInput = skim.release
            trial.drag = skim
            await wait(lastInput + 1 - now())
        } else if name.hasPrefix("steps") {
            let count = quick ? 4 : 15
            for index in 0..<count * 2 {
                lastInput = now()
                step(index < count)
                counter.sample()
                if index < count * 2 - 1 { await wait(0.025) }
            }
            await wait(quick ? 0.25 : 0.5)
            trial.metrics["steps"] = Double(2 * count)
            trial.metrics["endTime"] = player.position
        } else if let gesture = Gesture(rawValue: String(name.split(separator: "-")[0])) {
            let drag = await drag(gesture, samples: quick ? 36 : 120)
            guard !drag.aims.isEmpty, drag.release > 0, drag.fine == (gesture == .fine)
            else { throw Problem("Slider tracking failed for \(name)") }
            lastInput = drag.release
            trial.drag = drag
            await wait(lastInput + 1 - now())
        } else { throw Problem("Unknown scenario \(name)") }

        return lastInput
    }

    private func travel(_ start: Int, quick: Bool, counter: StripCounter, metrics: inout Metrics) async -> Double {
        let steps = quick ? 3 : 12
        var lastInput = now()
        var target = start
        for (leg, delta) in [10, 10, -10, 10, -10, 10].enumerated() {
            for index in 0..<steps {
                lastInput = now()
                scroll(delta)
                target += delta
                counter.sample()
                if leg != 5 || index != steps - 1 { await wait(0.01) }
            }
        }
        // mpv steps can settle on another frame while an old batch is still visible.
        if clip.estimated { await wait(0.05) }
        var centered: Double?, filled: Double?
        _ = await until(quick ? 1 : 2) {
            counter.sample()
            let expected = clip.estimated ? clip.frame(player.position) : target
            if let slot = middle, abs(slot.time - clip.times[expected]) < 0.001,
               slot.image.flatMap(PictureID.read) == clip.ids[expected] {
                if centered == nil { centered = (now() - lastInput) * 1000 }
                if fullStrip { filled = (now() - lastInput) * 1000 }
            }
            return filled != nil
        }
        metrics["middleMS"] = centered
        metrics["filledMS"] = filled
        metrics["filled"] = filled == nil ? 0 : 1
        metrics["travelFrames"] = Double(steps * 60)
        return lastInput
    }
}
