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

@MainActor
final class StatsModel: ObservableObject {
    struct Sample: Identifiable {
        let id: Int
        var cpu: Double?
        var gpu: Double?
        var memory: Double?
    }

    static let interval: TimeInterval = 2
    static let capacity = 60 // two minutes

    @Published private(set) var history: [Sample] = []
    @Published private(set) var memoryUsed: UInt64 = 0
    let memoryTotal = ProcessInfo.processInfo.physicalMemory

    var latest: Sample? { history.last }

    private var previousTicks = SystemReader.cpuTicks()
    private var nextID = 0
    private var timer: Timer?

    init() {
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0.2
        // .common keeps updates flowing while the dropdown is being used.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func sample() {
        var cpu: Double?
        if let now = SystemReader.cpuTicks() {
            // Counters are 32-bit in the kernel and can wrap; skip that sample.
            if let old = previousTicks, now.total > old.total, now.busy >= old.busy {
                cpu = min(Double(now.busy - old.busy) / Double(now.total - old.total), 1)
            }
            previousTicks = now
        }
        let used = SystemReader.memoryUsed()
        if let used { memoryUsed = used }

        history.append(Sample(
            id: nextID,
            cpu: cpu,
            gpu: SystemReader.gpuUsage(),
            memory: used.map { Double($0) / Double(memoryTotal) }
        ))
        nextID += 1
        if history.count > Self.capacity { history.removeFirst(history.count - Self.capacity) }
    }
}
