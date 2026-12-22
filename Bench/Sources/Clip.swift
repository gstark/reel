import Foundation

struct Problem: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Clip: Decodable {
    let count: Int
    let times: [Double]
    let ids: [Int]
    let changes: [Int]
    let keyframes: [Double]
    let rotation: Int
    var url = URL(fileURLWithPath: ".")
    var name: String { url.deletingPathExtension().lastPathComponent }
    var estimated: Bool { url.pathExtension == "mkv" }
    /// The longest time between keyframes. An exact seek decodes from the keyframe, so a long span makes it slow.
    var keyframeSpan: Double { zip(keyframes, keyframes.dropFirst()).map { $1 - $0 }.max() ?? 0 }
    var repeated: Bool { changes.count < count - 1 }

    enum CodingKeys: CodingKey { case count, times, ids, changes, keyframes, rotation }

    static func load(_ filter: String? = nil) throws -> [Clip] {
        let folder = URL(fileURLWithPath: "build/bench-clips")
        let paths = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let clips = try paths.sorted().filter { $0.hasSuffix(".json") }.map { path in
            let file = folder.appendingPathComponent(path)
            var clip = try JSONDecoder().decode(Clip.self, from: Data(contentsOf: file))
            clip.url = file.deletingPathExtension()
            guard clip.times.count == clip.count, clip.ids.count == clip.count,
                  FileManager.default.fileExists(atPath: clip.url.path) else { throw Problem("Invalid \(path)") }
            return clip
        }.filter { filter == nil || filter == $0.name || filter == $0.url.lastPathComponent }
        guard !clips.isEmpty else { throw Problem("No matching clips. Run just bench-clips.") }
        return clips
    }

    func frame(_ seconds: Double) -> Int {
        times.lastIndex { $0 <= seconds + 0.000001 } ?? 0
    }
}
