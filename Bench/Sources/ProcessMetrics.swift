import Foundation

typealias Metrics = [String: Double]

struct Usage {
    let cpu: Double
    let mib: Double
    let joules: Double

    init?(pid: pid_t) {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard result == 0 else { return nil }
        var clock = mach_timebase_info_data_t()
        mach_timebase_info(&clock)
        cpu = Double(info.ri_user_time + info.ri_system_time) * Double(clock.numer) / Double(clock.denom) / 1e9
        mib = Double(info.ri_phys_footprint) / 1048576
        joules = Double(info.ri_energy_nj) / 1e9
    }

    // A new service can belong to another app. Check its responsible process too.
    static func decoders() -> Set<pid_t> {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return [] }
        let owner = unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
        let responsible = owner(getpid())
        guard responsible > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 128)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var name = [CChar](repeating: 0, count: 128)
        return Set(pids.prefix(max(0, Int(count))).filter { pid in
            proc_name(pid, &name, 128) > 0 && String(cString: name) == "VTDecoderXPCService"
                && owner(pid) == responsible
        })
    }
}
final class Meter {
    let pid: pid_t
    let initial: Usage
    private let start = now()
    private let queue = DispatchQueue(label: "ReelBench.footprint")
    private let timer: DispatchSourceTimer
    private var peak: Double

    init?(_ pid: pid_t, idle: Double) {
        guard let initial = Usage(pid: pid) else { return nil }
        self.pid = pid
        self.initial = initial
        peak = max(idle, initial.mib)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            if let self, let sample = Usage(pid: pid) { self.peak = max(self.peak, sample.mib) }
        }
        timer.resume()
    }

    func stop(prefix: String, idle: Double) -> Metrics {
        timer.cancel()
        guard let final = Usage(pid: pid) else { return [:] }
        return [prefix + "CPU%": (final.cpu - initial.cpu) * 100 / (now() - start),
                prefix + "EnergyJ": final.joules - initial.joules,
                prefix + "PeakMiB": max(queue.sync { peak }, final.mib),
                prefix + "BeforeMiB": idle]
    }

    deinit { timer.cancel() }
}
