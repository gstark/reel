import AppKit

struct Statistic: Codable {
    let median: Double
    let minimum: Double
    let maximum: Double
    let count: Int

    init(_ values: [Double]) {
        median = percentile(values, 0.5)
        minimum = values.min()!
        maximum = values.max()!
        count = values.count
    }

    var text: String { String(format: "%.3g [%.3g, %.3g]", median, minimum, maximum) }
}

struct Report: Codable {
    let label: String
    let stamp: String
    let environment: [String: String]
    let runs: Int
    var trials = [Trial]()
    var summary = [String: [String: Statistic]]()

    @MainActor
    init(_ options: Options) throws {
        label = options.label
        runs = options.runs
        let format = ISO8601DateFormatter()
        stamp = format.string(from: Date()).replacingOccurrences(of: ":", with: "")
        func read(_ path: String, _ args: String...) throws -> String {
            guard let text = String(data: try output(path, args), encoding: .utf8) else { throw Problem(path) }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let screen = NSScreen.main
        let process = ProcessInfo.processInfo
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        let packageFile = "Reel.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        let data = try Data(contentsOf: URL(fileURLWithPath: packageFile))
        let pins = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let package = (pins?["pins"] as? [[String: Any]])?.first { $0["identity"] as? String == "mpvkit" }
        let dirty = try !read("/usr/bin/git", "status", "--porcelain").isEmpty
        environment = [
            "Mac": try read("/usr/sbin/sysctl", "-n", "hw.model"),
            "Chip": try read("/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"),
            "Memory": "\(process.physicalMemory / 1073741824) GiB",
            "macOS": process.operatingSystemVersionString,
            "Xcode": try read("/usr/bin/xcodebuild", "-version").replacingOccurrences(of: "\n", with: " "),
            "Configuration": configuration,
            "Commit": try read("/usr/bin/git", "rev-parse", "HEAD"),
            "Dirty": String(dirty),
            "MPVKit": (package?["state"] as? [String: String])?["version"] ?? "unknown",
            "Scale": "\(screen?.backingScaleFactor ?? 0)x",
            "Refresh": "\(screen?.maximumFramesPerSecond ?? 0) Hz maximum",
            "Power": try read("/usr/bin/pmset", "-g", "batt").components(separatedBy: "\n")[0],
            "Low power mode": String(process.isLowPowerModeEnabled),
            "Quick": String(options.quick)
        ]
    }

    mutating func write() throws {
        for (name, group) in Dictionary(grouping: trials, by: { $0.clip + " / " + $0.scenario }) {
            let keys = Set(group.flatMap { $0.metrics.keys })
            for key in keys {
                summary[name, default: [:]][key] = Statistic(group.compactMap { $0.metrics[key] })
            }
        }
        let folder = URL(fileURLWithPath: "build/bench")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = String(label.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        let file = folder.appendingPathComponent(stamp + "-" + safe)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: file.appendingPathExtension("json"), options: .atomic)
        let text = markdown()
        try text.write(to: file.appendingPathExtension("md"), atomically: true, encoding: .utf8)
        print(text)
        fputs("Wrote \(file.path).json and .md\n", stderr)
    }

    func markdown() -> String {
        var lines = ["# ReelBench \(label) \(stamp)", ""]
        for key in environment.keys.sorted() { lines.append("- \(key) \(environment[key]!)") }
        lines += ["", "Each cell gives the median [minimum, maximum] for \(runs) run(s). A dash means no sample.",
                  "Exact times include hits only. Repeated pictures identify a run of frames.", ""]
        let metrics = Set(summary.values.flatMap { $0.keys })
        let groups = [
            ("Draws", ["updates", "updatesPerSecond", "stallMS", "inputHz", "draws",
                       "unreadableDraws", "probeMS", "probeP90MS"]),
            ("Pointer error", metrics.filter { $0.hasPrefix("error") }.sorted() + ["unreadableInputs"]),
            ("Release", ["hit", "exactMS", "held", "steps", "endTime"]),
            ("Strip", ["travelFrames", "middleMS", "filledMS", "filled", "thumbnails"]),
            ("Player", metrics.filter { $0.hasPrefix("app") }.sorted() + ["activeSeconds"]),
            ("Decoder service", metrics.filter { $0.hasPrefix("decoder") }.sorted())
        ]
        for (title, keys) in groups where !keys.isEmpty {
            lines += ["## " + title, "", "| Clip / scenario | " + keys.joined(separator: " | ") + " |",
                      "|---|" + String(repeating: "---:|", count: keys.count)]
            for name in summary.keys.sorted() {
                let row = summary[name]!
                guard keys.contains(where: { row[$0] != nil }) else { continue }
                let cells = keys.map { key -> String in
                    guard let value = row[key] else { return "-" }
                    return value.text + (value.count < runs ? " (\(value.count)/\(runs))" : "")
                }
                lines.append("| \(name) | " + cells.joined(separator: " | ") + " |")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func compare(_ pathA: String, _ pathB: String) throws {
        func load(_ path: String) throws -> Report {
            try JSONDecoder().decode(Report.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
        let left = try load(pathA), right = try load(pathB)
        print("# \(left.label) \(left.stamp) to \(right.label) \(right.stamp)\n")
        print("| Clip / scenario | Metric | A | B | B minus A | Change |")
        print("|---|---|---:|---:|---:|---:|")
        for name in Set(left.summary.keys).union(right.summary.keys).sorted() {
            let first = left.summary[name] ?? [:], second = right.summary[name] ?? [:]
            for key in Set(first.keys).union(second.keys).sorted() {
                var delta = "-", percent = "-"
                if let oldValue = first[key]?.median, let newValue = second[key]?.median {
                    delta = String(format: "%+.4g", newValue - oldValue)
                    if oldValue != 0 { percent = String(format: "%+.1f%%", (newValue / oldValue - 1) * 100) }
                }
                print("| \(name) | \(key) | \(first[key]?.text ?? "-") | "
                      + "\(second[key]?.text ?? "-") | \(delta) | \(percent) |")
            }
        }
    }
}
