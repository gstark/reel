import AppKit

func output(_ program: String, _ arguments: [String]) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Problem("\(program) failed") }
    return data
}

extension Driver {
    func fileChecks() async {
        let folder = URL(fileURLWithPath: "build").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let clip = clip
            for radius in [0, 5] {
                let frames = try await Task.detached {
                    try FrameGrabber.grab(clip.url, at: clip.times[42], before: radius, after: radius,
                                          into: folder, fileName: { _ in UUID().uuidString + ".png" })
                }.value
                let ids = frames.map { frame -> Int in
                    guard let source = CGImageSourceCreateWithURL(frame.url as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return -1 }
                    return PictureID.read(image) ?? -1
                }
                check(ids == Array(clip.ids[(42 - radius)...(42 + radius)]),
                      "\(clip.name) PNG radius \(radius) around 42 got \(ids)")
            }
        } catch { check(false, "\(clip.name) grab \(error)") }
        do {
            try await exportCheck(folder)
        } catch { check(false, "\(clip.name) export \(error)") }
    }

    private func exportCheck(_ folder: URL) async throws {
        let start = 37, end = 52
        navigator.markIn(at: clip.times[start])
        navigator.markOut(at: clip.times[end])
        defer { navigator.clearMarks() }
        let dest = folder.appendingPathComponent(clip.url.lastPathComponent)
        guard !clip.keyframes.contains(clip.times[start]), let range = navigator.markedRange,
              let offset = navigator.index?.assetOffset,
              let exporter = ClipExporter(source: clip.url,
                                          range: range.lowerBound + offset...range.upperBound + offset,
                                          destination: dest) else { throw Problem("Cannot export marked range") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.start(progress: { _ in }, completion: { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        let portrait = clip.rotation == 90
        let data = try await Task.detached {
            try output("/usr/bin/env", ["ffmpeg", "-nostdin", "-v", "error", "-i", dest.path,
                "-vf", portrait ? "scale=72:128" : "scale=128:72", "-fps_mode", "passthrough",
                "-enc_time_base:v", "1:1000000", "-pix_fmt", "gray", "-f", "rawvideo", "-"])
        }.value
        let size = 128 * 72
        let width = portrait ? 72 : 128
        let ids = stride(from: 0, through: data.count - size, by: size).map { offset in
            PictureID.sample(portrait: portrait) { horizontal, vertical in
                Int(data[offset + size / 2 + width / 2 + Int(vertical * 4) * width + Int(horizontal * 4)])
            } ?? -1
        }
        check(ids.first == clip.ids[start] && ids.last == clip.ids[end],
              "\(clip.name) exported \(start)...\(end) got \(ids.first ?? -1)...\(ids.last ?? -1)")
    }
}
