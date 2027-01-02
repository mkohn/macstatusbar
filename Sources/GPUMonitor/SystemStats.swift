import Combine
import Foundation
import IOKit

/// Raw readings from the kernel. None of these need elevated privileges.
enum SystemReader {
    struct CPUTicks { var busy: UInt64; var total: UInt64 }

    static func cpuTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Order: user, system, idle, nice
        let t = info.cpu_ticks
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        return CPUTicks(busy: busy, total: busy + UInt64(t.2))
    }

    /// Matches Activity Monitor's "Memory Used": app memory + wired + compressed.
    static func memoryUsed() -> UInt64? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let app = UInt64(info.internal_page_count) - min(UInt64(info.purgeable_count), UInt64(info.internal_page_count))
        let pages = app + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
        return pages * UInt64(getpagesize())
    }

    /// What macOS itself thinks of memory, as Activity Monitor's pressure graph does.
    static func memoryPressure() -> MemoryPressure? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return nil }
        return MemoryPressure(rawValue: level)
    }

    /// Busiest GPU's utilization, 0...1.
    static func gpuUsage() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }

        var best: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any],
                let percent = (stats["Device Utilization %"] as? NSNumber)?.doubleValue
            else { continue }
            best = max(best ?? 0, min(percent / 100, 1))
        }
        return best
    }
}

/// Share of time the CPU was busy between two readings. Nil if there is nothing to compare,
/// or if a counter wrapped (they are 32-bit in the kernel).
func cpuUsage(from old: SystemReader.CPUTicks, to new: SystemReader.CPUTicks) -> Double? {
    guard new.total > old.total, new.busy >= old.busy else { return nil }
    return min(Double(new.busy - old.busy) / Double(new.total - old.total), 1)
}

/// The kernel's levels.
enum MemoryPressure: Int32 { case normal = 1, warning = 2, critical = 4 }

struct Sample {
    /// Seconds on a clock that keeps counting during sleep.
    let time: TimeInterval
    var cpu: Double?
    var gpu: Double?
    var memoryUsed: UInt64?
    var pressure: MemoryPressure?

    var memory: Double? {
        memoryUsed.map { Double($0) / Double(ProcessInfo.processInfo.physicalMemory) }
    }
}

/// The menu bar text. Publishes only when a displayed value changes, and at most every other
/// sample, because redrawing a menu bar item costs far more than taking a sample.
@MainActor
final class BarReadings: ObservableObject {
    struct Values: Equatable { var cpu = "–", gpu = "–", memory = "–" }

    @Published private(set) var values = Values()
    private var skipNext = false

    func update(_ sample: Sample) {
        // The first sample has no CPU reading, so it doesn't delay the second.
        if skipNext { skipNext = false; return }
        skipNext = sample.cpu != nil
        let new = Values(cpu: percent(sample.cpu), gpu: percent(sample.gpu), memory: percent(sample.memory))
        if new != values { values = new }
    }
}

@MainActor
final class StatsModel: ObservableObject {
    nonisolated static let interval: TimeInterval = 2
    nonisolated static let window: TimeInterval = 120

    /// Updated only while a view is on screen; sampling itself never stops.
    @Published private(set) var history: [Sample] = []
    let bar = BarReadings()

    var latest: Sample? { history.last }

    private var samples: [Sample] = []
    private var visibleViews: Set<ObjectIdentifier> = []
    private var previousTicks = SystemReader.cpuTicks()
    private var hasLoggedMissingGPU = false
    private var timer: Timer?

    init() {
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0.5
        // .common keeps updates flowing while the dropdown is being used.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        sample()
    }

    func setVisible(_ visible: Bool, view: ObjectIdentifier) {
        if visible { visibleViews.insert(view) } else { visibleViews.remove(view) }
        if visible { history = samples }
    }

    func sample() {
        var cpu: Double?
        if let ticks = SystemReader.cpuTicks() {
            cpu = previousTicks.flatMap { cpuUsage(from: $0, to: ticks) }
            previousTicks = ticks
        }
        let sample = Sample(
            time: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9,
            cpu: cpu,
            gpu: SystemReader.gpuUsage(),
            memoryUsed: SystemReader.memoryUsed(),
            pressure: SystemReader.memoryPressure()
        )
        if sample.gpu == nil, !hasLoggedMissingGPU {
            hasLoggedMissingGPU = true
            log.notice("No GPU utilization reading is available")
        }
        samples.append(sample)
        samples.removeAll { $0.time < sample.time - Self.window }
        bar.update(sample)
        if !visibleViews.isEmpty { history = samples }
    }
}

struct ChartPoint: Equatable {
    /// Position across the chart, 0...1. The newest sample is at 1.
    let x: Double
    let y: Double
}

/// Splits readings into separate lines wherever one is missing or time was skipped (sleep).
func chartSegments(_ readings: [(time: TimeInterval, value: Double?)]) -> [[ChartPoint]] {
    guard let end = readings.last?.time else { return [] }
    var segments: [[ChartPoint]] = []
    var previous: TimeInterval?
    for (time, value) in readings {
        guard let value else { previous = nil; continue }
        let point = ChartPoint(x: 1 - (end - time) / StatsModel.window, y: value)
        if let previous, time - previous <= StatsModel.interval * 3 {
            segments[segments.count - 1].append(point)
        } else {
            segments.append([point])
        }
        previous = time
    }
    return segments
}
