import Foundation

struct Options {
    let command: String
    var clip: String?
    var scenario: String?
    var quick = false
    var runs = 3
    var label = "run"

    init(_ arguments: [String]) throws {
        let usage = Problem("Usage: ReelBench test [--clip NAME] | memory --clip NAME | bench [--runs N] [--quick] "
                            + "[--clip NAME] [--scenario NAME] [--label TEXT] | compare A.json B.json")
        guard let command = arguments.first, ["test", "bench", "memory"].contains(command) else { throw usage }
        self.command = command
        var args = arguments.dropFirst()
        while let option = args.popFirst() {
            if option == "--quick" && command == "bench" { quick = true; continue }
            guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--"),
                  option == "--clip" || command == "bench" else { throw usage }
            switch option {
            case "--clip": clip = value
            case "--scenario": scenario = value
            case "--runs":
                runs = Int(value) ?? 0
            case "--label": label = value
            default: throw usage
            }
        }
        guard runs > 0, command != "memory" || clip != nil else { throw usage }
        runs = quick ? 1 : runs
    }
}
