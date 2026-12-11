// Live values for the readout panel, all readable without root.
// Public: CPU load, memory, battery. IORegistry: GPU utilisation.
// Private and undocumented (may change with a macOS update): SoC temperature through IOHIDEventSystemClient,
// fan speed and system power through the AppleSMC user client. A value that cannot be read stays nil.
import Foundation
import IOKit
import IOKit.ps

struct Readings {
    var socTemp: Double?      // °C, mean of the PMU tdie sensors
    var cpuLoad: Double?      // %, all cores since the previous sample
    var gpuLoad: Double?      // %, IOAccelerator device utilisation
    var memUsedGB: Double?
    var powerW: Double?       // system total, SMC PSTR
    var fanRPM: Double?       // fastest fan, SMC F<n>Ac
    var battery: Int?         // %
}

// Used only from the app's serial sensor queue.
final class Sensors: @unchecked Sendable {
    private var lastTicks: [(busy: UInt64, total: UInt64)] = []
    private let hid = HIDTemperatures()
    private let smc = SMC()
    private lazy var fanCount: Int = smc.map { Int($0.read("FNum") ?? 0) } ?? 0

    func sample() -> Readings {
        var r = Readings()
        r.cpuLoad = cpuLoad()
        r.memUsedGB = memoryUsed()
        r.gpuLoad = gpuLoad()
        r.socTemp = hid?.dieTemperature()
        if let smc {
            r.powerW = smc.read("PSTR")
            r.fanRPM = (0..<fanCount).compactMap { smc.read("F\($0)Ac") }.max()
        }
        r.battery = battery()
        return r
    }

    private func cpuLoad() -> Double? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS, let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        var ticks: [(UInt64, UInt64)] = []
        for i in 0..<Int(count) {
            let b = Int(CPU_STATE_MAX) * i
            let user = UInt64(UInt32(bitPattern: info[b + Int(CPU_STATE_USER)]))
            let sys = UInt64(UInt32(bitPattern: info[b + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(UInt32(bitPattern: info[b + Int(CPU_STATE_NICE)]))
            let idle = UInt64(UInt32(bitPattern: info[b + Int(CPU_STATE_IDLE)]))
            ticks.append((user + sys + nice, user + sys + nice + idle))
        }
        defer { lastTicks = ticks.map { (busy: $0.0, total: $0.1) } }
        guard lastTicks.count == ticks.count else { return nil }
        var busy = 0.0, total = 0.0
        for (old, new) in zip(lastTicks, ticks) where new.1 >= old.total {
            busy += Double(new.0 &- old.busy)
            total += Double(new.1 &- old.total)
        }
        return total > 0 ? busy / total * 100 : nil
    }

    private func memoryUsed() -> Double? {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard ok == KERN_SUCCESS else { return nil }
        let pages = Double(vm.active_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)
        return pages * Double(vm_kernel_page_size) / 1e9
    }

    private func gpuLoad() -> Double? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var best: Double?
        var s = IOIteratorNext(it)
        while s != 0 {
            if let stats = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
               let u = stats["Device Utilization %"] as? NSNumber {
                best = max(best ?? 0, u.doubleValue)
            }
            IOObjectRelease(s)
            s = IOIteratorNext(it)
        }
        return best
    }

    private func battery() -> Int? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            if let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
               d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType {
                return d[kIOPSCurrentCapacityKey] as? Int
            }
        }
        return nil
    }
}

// MARK: - SoC temperature (IOHIDEventSystemClient, private; C functions resolved with dlsym)

private final class HIDTemperatures {
    private typealias CopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias FloatValue = @convention(c) (CFTypeRef, Int32) -> Double
    private static let temperatureEvent: Int64 = 15

    private let client: CFTypeRef  // keeps the services alive
    private let dieSensors: [CFTypeRef]
    private let copyEvent: CopyEvent
    private let floatValue: FloatValue

    init?() {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = dlsym(lib, "IOHIDEventSystemClientCreate"),
              let setMatching = dlsym(lib, "IOHIDEventSystemClientSetMatching"),
              let copyServices = dlsym(lib, "IOHIDEventSystemClientCopyServices"),
              let copyProperty = dlsym(lib, "IOHIDServiceClientCopyProperty"),
              let copyEvent = dlsym(lib, "IOHIDServiceClientCopyEvent"),
              let floatValue = dlsym(lib, "IOHIDEventGetFloatValue") else { return nil }
        typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias SetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Int32
        typealias CopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
        guard let client = unsafeBitCast(create, to: Create.self)(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
        // Usage page 0xff00, usage 5: Apple's temperature sensors.
        _ = unsafeBitCast(setMatching, to: SetMatching.self)(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let services = unsafeBitCast(copyServices, to: CopyServices.self)(client)?.takeRetainedValue() else { return nil }
        let prop = unsafeBitCast(copyProperty, to: CopyProperty.self)
        // "PMU tdie<n>" are the die sensors; "tcal" is a calibration constant and the rest are NAND and battery.
        self.dieSensors = (0..<CFArrayGetCount(services)).map { unsafeBitCast(CFArrayGetValueAtIndex(services, $0), to: CFTypeRef.self) }
            .filter { ((prop($0, "Product" as CFString)?.takeRetainedValue() as? String) ?? "").contains("tdie") }
        guard !dieSensors.isEmpty else { return nil }
        self.client = client
        self.copyEvent = unsafeBitCast(copyEvent, to: CopyEvent.self)
        self.floatValue = unsafeBitCast(floatValue, to: FloatValue.self)
    }

    func dieTemperature() -> Double? {
        let field = Int32(Self.temperatureEvent << 16)
        let values = dieSensors.compactMap { s -> Double? in
            guard let e = copyEvent(s, Self.temperatureEvent, 0, 0)?.takeRetainedValue() else { return nil }
            let v = floatValue(e, field)
            return v > 0 && v < 150 ? v : nil
        }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - SMC (AppleSMC user client, private)

private final class SMC {
    // Mirrors the kernel's SMCParamStruct (80 bytes); KeyInfo carries explicit padding to keep the C layout.
    private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0; var release: UInt16 = 0 }
    private struct PLimit { var version: UInt16 = 0, length: UInt16 = 0; var cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct KeyInfo { var size: UInt32 = 0, type: UInt32 = 0; var attributes: UInt8 = 0, pad0: UInt8 = 0, pad1: UInt8 = 0, pad2: UInt8 = 0 }
    private struct Param {
        var key: UInt32 = 0
        var version = Version()
        var pLimit = PLimit()
        var keyInfo = KeyInfo()
        var result: UInt8 = 0, status: UInt8 = 0, selector: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }
    private static let readKey: UInt8 = 5, keyInfo: UInt8 = 9

    private var conn: io_connect_t = 0
    private var infoCache: [UInt32: KeyInfo] = [:]

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS, MemoryLayout<Param>.stride == 80 else { return nil }
    }

    deinit { IOServiceClose(conn) }

    private func call(_ input: Param) -> Param? {
        var input = input, output = Param()
        var size = MemoryLayout<Param>.stride
        let r = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<Param>.stride, &output, &size)
        return r == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    /// Reads a numeric key as Double (flt, ui8, ui16, ui32); nil if the key is missing or of another type.
    func read(_ name: String) -> Double? {
        let key = name.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        if infoCache[key] == nil {
            var p = Param(); p.key = key; p.selector = Self.keyInfo
            guard let out = call(p) else { return nil }
            infoCache[key] = out.keyInfo
        }
        let info = infoCache[key]!
        var p = Param(); p.key = key; p.keyInfo.size = info.size; p.selector = Self.readKey
        guard let out = call(p) else { return nil }
        let b = withUnsafeBytes(of: out.bytes) { Array($0.prefix(Int(info.size))) }
        let type = String(bytes: [24, 16, 8, 0].map { UInt8((info.type >> $0) & 0xff) }, encoding: .ascii)
        switch (type, b.count) {
        case ("flt ", 4): return Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case ("ui8 ", 1): return Double(b[0])
        case ("ui16", 2): return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        case ("ui32", 4): return Double(b.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        default: return nil
        }
    }
}
