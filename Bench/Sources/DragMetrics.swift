import Foundation

func percentile(_ values: [Double], _ fraction: Double) -> Double {
    let sorted = values.sorted()
    let position = Double(sorted.count - 1) * fraction
    let low = Int(position), high = Int(ceil(position))
    return sorted[low] + (sorted[high] - sorted[low]) * (position - Double(low))
}

extension Drag {
    func metrics(times: [Double], ids: [Int], draws: [Draw]) -> Metrics {
        guard let first = aims.first, let last = aims.last, release > first.wall else { return [:] }
        func target(_ aim: Aim) -> Int { times.lastIndex { $0 <= aim.seconds + 0.000001 } ?? 0 }
        func picture(_ time: Double) -> Int? { draws.last { $0.wall <= time }?.id }
        var seconds = [Double](), frames = [Double]()
        for aim in aims {
            guard let id = picture(aim.wall), let low = ids.firstIndex(of: id), let high = ids.lastIndex(of: id)
            else { continue }
            // A repeated picture identifies an interval. Only the minimum error is observable.
            let requested = target(aim)
            let shown = min(max(requested, low), high)
            frames.append(Double(abs(requested - shown)))
            seconds.append(abs(times[shown] - aim.seconds))
        }

        var previous = picture(first.wall)
        var updates = [Double]()
        for draw in draws where draw.wall > first.wall && draw.wall <= release {
            if let id = draw.id, id != previous {
                updates.append(draw.wall)
                previous = id
            }
        }
        var stall = 0.0, since = first.wall
        for (earlier, later) in zip(aims, aims.dropFirst()) {
            if earlier.seconds == later.seconds { since = later.wall; continue }
            for update in updates where update > earlier.wall && update <= later.wall {
                stall = max(stall, update - since)
                since = update
            }
            stall = max(stall, later.wall - since)
        }

        let wanted = ids[target(last)]
        let deadline = release + 1
        let hit = picture(release) == wanted ? release : draws.first {
            $0.wall > release && $0.wall <= deadline && $0.id == wanted
        }?.wall
        var result: Metrics = [
            "updates": Double(updates.count), "updatesPerSecond": Double(updates.count) / (release - first.wall),
            "stallMS": stall * 1000, "held": picture(deadline) == wanted ? 1 : 0,
            "hit": hit == nil ? 0 : 1, "unreadableInputs": Double(aims.count - frames.count),
            "inputHz": Double(aims.count) / (release - first.wall)
        ]
        if let hit { result["exactMS"] = (hit - release) * 1000 }
        for (name, samples) in [("errorSeconds", seconds), ("errorFrames", frames)] where !samples.isEmpty {
            result[name + "Median"] = percentile(samples, 0.5)
            result[name + "P90"] = percentile(samples, 0.9)
            result[name + "Max"] = samples.max()
        }
        return result
    }
}
