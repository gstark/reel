import AppKit

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "compare", args.count == 3 {
    do { try Report.compare(args[1], args[2]); exit(0) } catch { print(error); exit(2) }
}
let app = NSApplication.shared
_ = app.setActivationPolicy(.prohibited)
guard app.activationPolicy() == .prohibited, Bundle.main.bundleIdentifier == "com.gstark.ReelBench" else {
    print("Cannot isolate ReelBench.")
    exit(2)
}
FrameProbe.install()
Thumbnails.install()
Task { @MainActor in
    do {
        let options = try Options(args)
        let process = ProcessInfo.processInfo
        let activity = process.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Playback timing")
        defer { process.endActivity(activity) }
        if options.command == "bench" {
            try await benchmark(options, clips: Clip.load(options.clip))
            exit(0)
        }
        if options.command == "memory" {
            let clips = try Clip.load(options.clip)
            guard clips.count == 1 else { throw Problem("Select one clip with --clip NAME.") }
            try await memoryReport(clips[0])
            exit(0)
        }
        instrumentChecks()
        previewEdgeCheck()
        for clip in try Clip.load(options.clip) {
            await Screen.unlocked()
            if clip.name == "phone-rotated" {
                try await windowChecks(clip)
                try await audioPreviewCheck(clip)
            }
            let driver = Driver(clip)
            defer { if driver.window.isVisible { driver.window.close() } }
            await driver.regression()
            await driver.previewChecks()
            if clip.name == "screen-vfr" || clip.name == "bframes" { try await driver.cacheChecks() }
            guard !Screen.isLocked else { throw Problem("The screen locked during the checks. Run them again.") }
        }
        print("\(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    } catch {
        print(error)
        exit(2)
    }
}
app.run()
