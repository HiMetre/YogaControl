import SwiftUI
import IOKit
import IOKit.ps
import ObjectiveC
import ServiceManagement

let perfNames = ["Q": "省电", "B": "均衡", "P": "性能"]

enum AMDCPPC {
    struct Status {
        let epp: Int
        let maxPerf: Int
        let nominal: Int
        let highest: Int
    }

    private static func service() -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("AMDRyzenCPUPowerManagement"))
    }

    /// Only returns non-nil when AMDRyzenCPUPowerManagement has CPPC2 active.
    /// Original 0.7.2 or non-CPPC builds lack "CPPCActive" and degrade gracefully.
    static func readStatus() -> Status? {
        let s = service()
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanaged?.takeRetainedValue() as? [String: Any],
              props["CPPCActive"] as? Bool == true else { return nil }
        let epp = props["CPPCEPP"] as? Int ?? 0x80
        let maxPerf = props["CPPCMaxPerf"] as? Int ?? 0
        let nominal = props["CPPCNominalPerf"] as? Int ?? 0
        let highest = props["CPPCHighestPerf"] as? Int ?? 0
        return Status(epp: epp, maxPerf: maxPerf, nominal: nominal, highest: highest)
    }

    /// Universal CPPC2 mapping derived from each CPU's own CAP1 (nominal & highest):
    /// - Q (省电): EPP 0xC0, capped at nominal (base clock, e.g. 5800H: 119 -> <3.2 GHz)
    /// - B (均衡): EPP 0x40, capped at 1.125x nominal (linear CPPC scale below Fmax, e.g. 5800H: 134 -> <3.6 GHz)
    /// - P (性能): EPP 0x00, uncapped (per-core highest)
    static func profile(for mode: String, nominal: Int, highest: Int) -> (epp: UInt64, maxPerf: UInt64)? {
        switch mode {
        case "Q":
            let cap = nominal > 0 ? UInt64(min(255, nominal)) : 0
            return (0xC0, cap)
        case "B":
            if nominal > 0 {
                let raw = Int((Double(nominal) * 1.125).rounded())
                let clamped = highest > 0 ? min(highest, raw) : raw
                return (0x40, UInt64(min(255, clamped)))
            }
            return (0x40, 0)
        case "P":
            return (0x00, 0)
        default:
            return nil
        }
    }

    @discardableResult
    static func apply(mode: String, nominal: Int, highest: Int) -> Bool {
        guard let target = profile(for: mode, nominal: nominal, highest: highest) else { return false }
        let s = service()
        guard s != 0 else { return false }
        defer { IOObjectRelease(s) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(s, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return false }
        defer { IOServiceClose(conn) }
        var inputs: [UInt64] = [target.epp, target.maxPerf, 0, 0]
        return IOConnectCallScalarMethod(conn, 22, &inputs, UInt32(inputs.count), nil, nil) == KERN_SUCCESS
    }
}

enum AMDGFXClk {
    static let defaultMinQ = 400
    static let defaultMinB = 800
    static let defaultMinP = 1200
    static let hardwareMin = 400

    struct Status {
        let supported: Bool
        let minMHz: Int
        let smuVersion: UInt32
        let lastResult: UInt32
    }

    private static func service() -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("AMDRyzenCPUPowerManagement"))
    }

    /// Reads the GPU's reported SysClkFreq (in 10 kHz units in IORegistry -> divide by 100 for MHz).
    /// Falls back to 2000 MHz if unavailable.
    static func readMaxMHz() -> Int {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard s != 0 else { return 2000 }
        defer { IOObjectRelease(s) }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanaged?.takeRetainedValue() as? [String: Any],
              let cfg = props["GPUConfigurationVariable"] as? [String: Any],
              let sysClk = cfg["SysClkFreq"] as? Int, sysClk > 0 else { return 2000 }
        let mhz = sysClk >= 10000 ? sysClk / 100 : sysClk
        return max(hardwareMin, min(3500, mhz))
    }

    static func readStatus() -> Status? {
        let s = service()
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanaged?.takeRetainedValue() as? [String: Any],
              props["GFXClkSupported"] as? Bool == true else { return nil }
        let minMHz = props["GFXClkMinMHz"] as? Int ?? hardwareMin
        let smuVer = UInt32(props["GFXClkSmuVersion"] as? UInt64 ?? 0)
        let lastRsp = UInt32(props["GFXClkLastResult"] as? UInt64 ?? 0)
        return Status(supported: true, minMHz: minMHz, smuVersion: smuVer, lastResult: lastRsp)
    }

    @discardableResult
    static func setMinMHz(_ mhz: Int) -> Bool {
        let s = service()
        guard s != 0 else { return false }
        defer { IOObjectRelease(s) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(s, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return false }
        defer { IOServiceClose(conn) }
        let clamped = max(hardwareMin, min(2000, mhz))
        var inputs: [UInt64] = [UInt64(clamped)]
        return IOConnectCallScalarMethod(conn, 24, &inputs, UInt32(inputs.count), nil, nil) == KERN_SUCCESS
    }
}

final class IdeaVPC: ObservableObject {
    @Published var available = false
    @Published var perfMode = "—"
    @Published var funcMode = "—"
    @Published var dytcRevision = "—"
    @Published var conservation = false
    @Published var alwaysOnUSB = false
    @Published var fnLock = false
    @Published var version = "—"
    @Published var cycleCount = "—"
    @Published var mfgDate = "—"
    @Published var lastError = ""
    @Published var fnQEnabled = UserDefaults.standard.object(forKey: "FnQEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fnQEnabled, forKey: "FnQEnabled") }
    }
    @Published var cppcAvailable = false
    @Published var cppcEpp = 0x80
    @Published var cppcMaxPerf = 0
    @Published var cppcNominal = 0
    @Published var cppcHighest = 0
    @Published var cppcSyncEnabled = UserDefaults.standard.object(forKey: "CPPCSyncEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(cppcSyncEnabled, forKey: "CPPCSyncEnabled")
            if cppcSyncEnabled, !perfSelection.isEmpty { syncCPPC(for: perfSelection) }
        }
    }
    private var cppcInitialSynced = false

    @Published var gpuClkAvailable = false
    @Published var gpuClkMinMHz = AMDGFXClk.hardwareMin
    @Published var gpuClkMaxMHz = AMDGFXClk.readMaxMHz()
    @Published var gpuClkSyncEnabled = UserDefaults.standard.object(forKey: "GPUClkSyncEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(gpuClkSyncEnabled, forKey: "GPUClkSyncEnabled")
            if gpuClkSyncEnabled, !perfSelection.isEmpty {
                syncGPUClk(for: perfSelection)
            } else if !gpuClkSyncEnabled, gpuClkAvailable {
                _ = AMDGFXClk.setMinMHz(AMDGFXClk.hardwareMin)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.refreshGPUClk() }
            }
        }
    }
    @Published var gpuMinQ = UserDefaults.standard.object(forKey: "GPUMinQ") as? Int ?? AMDGFXClk.defaultMinQ {
        didSet {
            let clamped = max(AMDGFXClk.hardwareMin, min(gpuClkMaxMHz, gpuMinQ))
            if clamped != gpuMinQ { gpuMinQ = clamped; return }
            UserDefaults.standard.set(gpuMinQ, forKey: "GPUMinQ")
            if gpuClkSyncEnabled && perfSelection == "Q" { syncGPUClk(for: "Q") }
        }
    }
    @Published var gpuMinB = UserDefaults.standard.object(forKey: "GPUMinB") as? Int ?? AMDGFXClk.defaultMinB {
        didSet {
            let clamped = max(AMDGFXClk.hardwareMin, min(gpuClkMaxMHz, gpuMinB))
            if clamped != gpuMinB { gpuMinB = clamped; return }
            UserDefaults.standard.set(gpuMinB, forKey: "GPUMinB")
            if gpuClkSyncEnabled && perfSelection == "B" { syncGPUClk(for: "B") }
        }
    }
    @Published var gpuMinP = UserDefaults.standard.object(forKey: "GPUMinP") as? Int ?? AMDGFXClk.defaultMinP {
        didSet {
            let clamped = max(AMDGFXClk.hardwareMin, min(gpuClkMaxMHz, gpuMinP))
            if clamped != gpuMinP { gpuMinP = clamped; return }
            UserDefaults.standard.set(gpuMinP, forKey: "GPUMinP")
            if gpuClkSyncEnabled && perfSelection == "P" { syncGPUClk(for: "P") }
        }
    }
    private var gpuClkInitialSynced = false

    @Published var onAC = false
    @Published var charging = false
    @Published var batteryPercent: Int?
    // "" = don't switch automatically
    @Published var acMode = UserDefaults.standard.string(forKey: "ACMode") ?? "" {
        didSet { UserDefaults.standard.set(acMode, forKey: "ACMode"); if onAC { applyPowerMode() } }
    }
    @Published var batteryMode = UserDefaults.standard.string(forKey: "BatteryMode") ?? "" {
        didSet { UserDefaults.standard.set(batteryMode, forKey: "BatteryMode"); if !onAC { applyPowerMode() } }
    }

    private var timer: Timer?
    private var connect: io_connect_t = 0
    private var powerSource: CFRunLoopSource?
    fileprivate static weak var current: IdeaVPC?

    init() {
        IdeaVPC.current = self
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        startPowerMonitor()
    }

    private func startPowerMonitor() {
        updatePower(initial: true)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<IdeaVPC>.fromOpaque(ctx).takeUnretainedValue().updatePower(initial: false)
        }, ctx)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        powerSource = src
    }

    // Power notifications also fire on capacity changes; only switch modes when AC is plugged or unplugged
    private func updatePower(initial: Bool) {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let ac = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == kIOPMACPowerKey
        let list = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            charging = d[kIOPSIsChargingKey] as? Bool ?? false
            batteryPercent = d[kIOPSCurrentCapacityKey] as? Int
        }
        let changed = ac != onAC
        onAC = ac
        if initial || changed { applyPowerMode(showHUD: !initial) }
    }

    private func applyPowerMode(showHUD: Bool = false) {
        let mode = onAC ? acMode : batteryMode
        guard !mode.isEmpty, mode != perfSelection else { return }
        setPerf(mode)
        if showHUD { ModeHUD.shared.show(perfNames[mode]!, icon: IdeaVPC.icon(for: mode)) }
    }

    var powerStatus: String {
        let pct = batteryPercent.map { " · \($0)%" } ?? ""
        if !onAC { return "使用电池" + pct }
        return (charging ? "接通电源（充电中）" : "接通电源") + pct
    }

    // YogaSMCUserClient: selector 0 = open; notifications are SMCNotificationMessage { header, event, data, ref }
    private func listenForKeys() {
        let s = service()
        guard s != 0 else { return }
        defer { IOObjectRelease(s) }
        var c: io_connect_t = 0
        guard IOServiceOpen(s, mach_task_self_, 0, &c) == KERN_SUCCESS else { return }
        guard IOConnectCallScalarMethod(c, 0, nil, 0, nil, nil) == KERN_SUCCESS,
              let port = CFMachPortCreate(kCFAllocatorDefault, { _, msg, _, _ in
                  guard let msg else { return }
                  let offset = MemoryLayout<mach_msg_header_t>.size
                  let event = msg.load(fromByteOffset: offset, as: UInt32.self)
                  let data = msg.load(fromByteOffset: offset + 4, as: UInt32.self)
                  DispatchQueue.main.async { IdeaVPC.current?.handleEvent(event, data) }
              }, nil, nil),
              IOConnectSetNotificationPort(c, 0, CFMachPortGetPort(port), 0) == KERN_SUCCESS else {
            IOServiceClose(c)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), .commonModes)
        connect = c
    }

    private func handleEvent(_ event: UInt32, _ data: UInt32) {
        // VPC bit 0 = special button; 0x40 / 0x01 = Fn+Q
        guard fnQEnabled, event == 0, data == 0x40 || data == 0x01 else { return }
        let next: String
        switch perfSelection {
        case "Q": next = "B"
        case "B": next = "P"
        case "P": next = "Q"
        default: next = "B"
        }
        setPerf(next)
        ModeHUD.shared.show(perfNames[next]!, icon: IdeaVPC.icon(for: next))
    }

    private func service() -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IdeaVPC"))
    }

    func refresh() {
        let s = service()
        guard s != 0 else { available = false; return }
        defer { IOObjectRelease(s) }
        if connect == 0 { listenForKeys() }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanaged?.takeRetainedValue() as? [String: Any] else { available = false; return }
        available = true
        if let d = props["DYTC"] as? [String: Any] {
            perfMode = d["PerfMode"] as? String ?? "—"
            funcMode = d["FuncMode"] as? String ?? "—"
            if let r = d["Revision"] as? Int { dytcRevision = String(r) }
        }
        conservation = props["ConservationMode"] as? Bool ?? false
        alwaysOnUSB = props["AlwaysOnUSBMode"] as? Bool ?? false
        fnLock = props["FnlockMode"] as? Bool ?? false
        version = props["VersionInfo"] as? String ?? "—"
        if let b = props["Battery 0"] as? [String: Any] {
            cycleCount = b["Cycle count"] as? String ?? "—"
            mfgDate = b["Manufacture date"] as? String ?? "—"
        }
        refreshCPPC()
        refreshGPUClk()
    }

    private func refreshGPUClk() {
        if let st = AMDGFXClk.readStatus() {
            gpuClkAvailable = st.supported
            gpuClkMinMHz = st.minMHz
            if st.supported && !gpuClkInitialSynced && gpuClkSyncEnabled && !perfSelection.isEmpty {
                gpuClkInitialSynced = syncGPUClk(for: perfSelection)
            }
        } else {
            gpuClkAvailable = false
            gpuClkInitialSynced = false
        }
    }

    func targetGPUMin(for code: String) -> Int {
        switch code {
        case "Q": return gpuMinQ
        case "B": return gpuMinB
        case "P": return gpuMinP
        default:  return AMDGFXClk.hardwareMin
        }
    }

    @discardableResult
    private func syncGPUClk(for code: String) -> Bool {
        guard gpuClkAvailable && gpuClkSyncEnabled else { return false }
        let ok = AMDGFXClk.setMinMHz(targetGPUMin(for: code))
        if ok {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.refreshGPUClk() }
        }
        return ok
    }

    func resetGPUDefaults() {
        gpuMinQ = AMDGFXClk.defaultMinQ
        gpuMinB = AMDGFXClk.defaultMinB
        gpuMinP = AMDGFXClk.defaultMinP
    }

    var gpuClkSummary: String {
        "\(gpuClkMinMHz)–\(gpuClkMaxMHz) MHz"
    }

    private func refreshCPPC() {
        if let st = AMDCPPC.readStatus() {
            cppcAvailable = true
            cppcEpp = st.epp
            cppcMaxPerf = st.maxPerf
            cppcNominal = st.nominal
            cppcHighest = st.highest
            if !cppcInitialSynced && cppcSyncEnabled && !perfSelection.isEmpty {
                cppcInitialSynced = true
                syncCPPC(for: perfSelection)
            }
        } else {
            cppcAvailable = false
            cppcInitialSynced = false
        }
    }

    private func syncCPPC(for code: String) {
        guard cppcAvailable && cppcSyncEnabled else { return }
        if AMDCPPC.apply(mode: code, nominal: cppcNominal, highest: cppcHighest) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.refreshCPPC() }
        }
    }

    var cppcSummary: String {
        let eppText: String
        switch cppcEpp {
        case 0x00..<0x40: eppText = "性能"
        case 0x40..<0xB8: eppText = "均衡"
        default:          eppText = "省电"
        }

        let capText: String
        if cppcMaxPerf == 0 {
            capText = "∞"
        } else if cppcNominal > 0 {
            let baseGHz = IdeaVPC.baseClockGHz
            if baseGHz > 0 {
                // AMD CPPC perf scale is linear with baseClock / nominal up to Fmax
                let estGHz = baseGHz * Double(cppcMaxPerf) / Double(cppcNominal)
                capText = String(format: "<%.1fGHz", estGHz)
            } else {
                let pct = Int((Double(cppcMaxPerf) / Double(cppcNominal) * 100.0).rounded())
                capText = "<\(pct)%"
            }
        } else {
            capText = "限频"
        }
        return "\(eppText) \(capText)"
    }

    private static let baseClockGHz: Double = {
        var freq: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.cpufrequency", &freq, &size, nil, 0) == 0, freq > 0 {
            return Double(freq) / 1_000_000_000.0
        }
        return 0
    }()

    private func set(_ key: String, _ value: CFTypeRef) {
        let s = service()
        guard s != 0 else { lastError = "找不到 IdeaVPC（YogaSMC 驱动未加载）"; return }
        defer { IOObjectRelease(s) }
        let kr = IORegistryEntrySetCFProperty(s, key as CFString, value)
        lastError = kr == KERN_SUCCESS ? "" : "写入 \(key) 失败：0x\(String(kr, radix: 16))"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
    }

    func setPerf(_ code: String) {
        set("DYTCMode", code as CFString)
        syncCPPC(for: code)
        syncGPUClk(for: code)
    }
    func setBool(_ key: String, _ on: Bool) { set(key, on ? kCFBooleanTrue : kCFBooleanFalse) }

    var menuIcon: String { IdeaVPC.icon(for: perfSelection) }

    static func icon(for code: String) -> String {
        switch code {
        case "Q": return "tortoise"
        case "B": return "gauge.with.dots.needle.50percent"
        case "P": return "hare"
        default: return "laptopcomputer"
        }
    }

    var perfSelection: String {
        switch perfMode {
        case "Quiet": return "Q"
        case "Balance": return "B"
        case _ where perfMode.hasPrefix("Performance"): return "P"
        default: return ""
        }
    }
}

struct ContentView: View {
    @ObservedObject var vpc: IdeaVPC

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !vpc.available {
                Text("未检测到 YogaSMC 驱动（IdeaVPC）。请确认 config.plist 中 YogaSMC.kext 已启用。")
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }

            HStack(alignment: .top, spacing: 16) {
                // 左列：性能模式 + 电源 + 电池与接口
                Form {
                    Section("性能模式") {
                        Picker("模式", selection: Binding(get: { vpc.perfSelection }, set: { vpc.setPerf($0) })) {
                            Text("省电").tag("Q")
                            Text("均衡").tag("B")
                            Text("性能").tag("P")
                        }
                        .pickerStyle(.segmented)
                        LabeledContent("当前", value: "\(vpc.perfMode) / \(vpc.funcMode)")
                        Toggle("Fn+Q 循环切换性能模式", isOn: $vpc.fnQEnabled)
                        if vpc.cppcAvailable {
                            Toggle("联动 CPU 智能调频", isOn: $vpc.cppcSyncEnabled)
                            LabeledContent("CPU 策略", value: vpc.cppcSummary)
                        }
                    }

                    Section("电源") {
                        LabeledContent("当前电源", value: vpc.powerStatus)
                        Picker("接通电源时", selection: $vpc.acMode) { autoModeOptions }
                        Picker("使用电池时", selection: $vpc.batteryMode) { autoModeOptions }
                        Text("插拔电源时自动切换；启动软件时按当前电源切换一次。")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    Section("电池与接口") {
                        Toggle("电池养护模式（充电上限约 60%）", isOn: Binding(get: { vpc.conservation }, set: { vpc.setBool("ConservationMode", $0) }))
                        Toggle("关机时 USB 供电", isOn: Binding(get: { vpc.alwaysOnUSB }, set: { vpc.setBool("AlwaysOnUSBMode", $0) }))
                    }
                }
                .formStyle(.grouped)
                .frame(width: 350)

                // 右列：GPU 频率联动与微调 + 键盘 + 信息
                Form {
                    Section("GPU 频率联动") {
                        Toggle("同步 GPU 最低频率", isOn: $vpc.gpuClkSyncEnabled)
                            .disabled(!vpc.gpuClkAvailable)
                        if vpc.gpuClkAvailable {
                            LabeledContent("当前范围", value: vpc.gpuClkSummary)
                        } else {
                            Text("未检测到支持接口（需新版 AMDRyzenCPUPowerManagement，Renoir / Cezanne）。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        gpuTierRow(label: "省电下限", value: $vpc.gpuMinQ, maxMHz: vpc.gpuClkMaxMHz, enabled: vpc.gpuClkSyncEnabled)
                        gpuTierRow(label: "均衡下限", value: $vpc.gpuMinB, maxMHz: vpc.gpuClkMaxMHz, enabled: vpc.gpuClkSyncEnabled)
                        gpuTierRow(label: "性能下限", value: $vpc.gpuMinP, maxMHz: vpc.gpuClkMaxMHz, enabled: vpc.gpuClkSyncEnabled)
                        HStack {
                            Text("上限保持 \(vpc.gpuClkMaxMHz) MHz，调整后立即保存。")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("恢复默认") { vpc.resetGPUDefaults() }
                                .controlSize(.small)
                        }
                    }

                    Section("键盘") {
                        Toggle("Fn 锁", isOn: Binding(get: { vpc.fnLock }, set: { vpc.setBool("FnlockMode", $0) }))
                        Text("键盘背光用 Fn+空格 切换。").font(.caption).foregroundStyle(.secondary)
                    }

                    Section("信息") {
                        LabeledContent("电池循环次数", value: vpc.cycleCount)
                        LabeledContent("电池生产日期", value: vpc.mfgDate)
                        LabeledContent("DYTC 版本", value: vpc.dytcRevision)
                        LabeledContent("YogaSMC", value: vpc.version)
                    }
                }
                .formStyle(.grouped)
                .frame(width: 360)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            if !vpc.lastError.isEmpty {
                Text(vpc.lastError)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
        .frame(width: 742)
        .fixedSize(horizontal: true, vertical: true)
    }

    @ViewBuilder
    private func gpuTierRow(label: String, value: Binding<Int>, maxMHz: Int, enabled: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: 56, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Int(($0 / 50.0).rounded()) * 50 }
                ),
                in: Double(AMDGFXClk.hardwareMin)...Double(max(AMDGFXClk.hardwareMin + 50, maxMHz)),
                step: 50
            )
            Text("\(value.wrappedValue)")
                .monospacedDigit()
                .frame(width: 40, alignment: .trailing)
            Text("MHz")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!enabled)
    }
}

@ViewBuilder var autoModeOptions: some View {
    Text("不自动切换").tag("")
    Text("省电").tag("Q")
    Text("均衡").tag("B")
    Text("性能").tag("P")
}

final class PanelWindow: NSObject, NSWindowDelegate {
    static let shared = PanelWindow()
    private var window: NSWindow?

    func show(_ vpc: IdeaVPC) {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: ContentView(vpc: vpc)))
            w.title = "Yoga 14s 控制"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func hideToMenuBar() {
        window?.close()
        NSApp.setActivationPolicy(.accessory)
    }
}

final class ModeHUD {
    static let shared = ModeHUD()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(_ text: String, icon: String) {
        let view = VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 44))
            Text(text).font(.title2.bold())
        }
        .frame(width: 160, height: 140)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))

        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel = p
        }
        guard let panel else { return }
        panel.contentView = NSHostingView(rootView: view)
        panel.setContentSize(NSSize(width: 160, height: 140))
        if let screen = NSScreen.main?.frame {
            panel.setFrameOrigin(NSPoint(x: screen.midX - 80, y: screen.minY + screen.height * 0.2))
        }
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak panel] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel?.animator().alphaValue = 0 },
                                                 completionHandler: { panel?.orderOut(nil) })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }
}

struct MenuContent: View {
    @ObservedObject var vpc: IdeaVPC
    @State private var launchAtLogin = LoginItem.isEnabled || SMAppService.mainApp.status == .enabled

    var body: some View {
        Picker("性能模式", selection: Binding(get: { vpc.perfSelection }, set: { vpc.setPerf($0) })) {
            Text("省电").tag("Q")
            Text("均衡").tag("B")
            Text("性能").tag("P")
        }
        .pickerStyle(.inline)
        Toggle("Fn+Q 切换性能模式", isOn: $vpc.fnQEnabled)
        if vpc.cppcAvailable {
            Toggle("联动 CPU 调频（\(vpc.cppcSummary)）", isOn: $vpc.cppcSyncEnabled)
        }
        if vpc.gpuClkAvailable {
            Toggle("联动 GPU 频率（\(vpc.gpuClkSummary)）", isOn: $vpc.gpuClkSyncEnabled)
        }
        Text("电源：\(vpc.powerStatus)")

        Divider()
        Toggle("电池养护模式", isOn: Binding(get: { vpc.conservation }, set: { vpc.setBool("ConservationMode", $0) }))
        Toggle("关机时 USB 供电", isOn: Binding(get: { vpc.alwaysOnUSB }, set: { vpc.setBool("AlwaysOnUSBMode", $0) }))
        Toggle("Fn 锁", isOn: Binding(get: { vpc.fnLock }, set: { vpc.setBool("FnlockMode", $0) }))

        Divider()
        Button("打开面板…") { PanelWindow.shared.show(vpc) }
        Toggle("登录时启动", isOn: Binding(get: { launchAtLogin }, set: { on in
            do {
                try LoginItem.setEnabled(on)
            } catch {
                vpc.lastError = "登录项设置失败：\(error.localizedDescription)"
            }
            launchAtLogin = LoginItem.isEnabled
        }))
        Divider()
        Button("退出") {
            AppDelegate.allowTerminate = true
            NSApp.terminate(nil)
        }
    }
}

// SF Symbols differ in aspect ratio; fit each into the same box so the menu bar icon size stays constant
func menuBarImage(_ name: String) -> NSImage {
    let box = NSSize(width: 25, height: 18)
    let config = NSImage.SymbolConfiguration(pointSize: 32, weight: .regular)
    guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(config) else { return NSImage() }
    let s = symbol.size
    let scale = min(box.width / s.width, box.height / s.height)
    let size = NSSize(width: s.width * scale, height: s.height * scale)
    let image = NSImage(size: box, flipped: false) { _ in
        symbol.draw(in: NSRect(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2,
                               width: size.width, height: size.height))
        return true
    }
    image.isTemplate = true
    return image
}

// Dock 的“退出”和 Command-Q 都走 NSApplication.terminate；只有菜单里的“退出”会放行
enum TerminateGuard {
    static func install() {
        guard let original = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.terminate(_:))),
              let swizzled = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.yoga_terminate(_:)))
        else { return }
        method_exchangeImplementations(original, swizzled)
    }
}

extension NSApplication {
    @objc func yoga_terminate(_ sender: Any?) {
        guard AppDelegate.allowTerminate else {
            PanelWindow.shared.hideToMenuBar()
            return
        }
        yoga_terminate(sender)
    }
}

enum LoginItem {
    static let label = "local.yoga14s.YogaControl"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    static func setEnabled(_ on: Bool) throws {
        try? SMAppService.mainApp.unregister()
        if !on {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            task.arguments = ["bootout", "gui/\(getuid())/\(label)"]
            try? task.run()
            task.waitUntilExit()
            if FileManager.default.fileExists(atPath: plistURL.path) {
                try FileManager.default.removeItem(at: plistURL)
            }
            return
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>/Applications/YogaControl.app/Contents/MacOS/YogaControl</string>
                <string>--launched-at-login</string>
            </array>
            <key>RunAtLoad</key><true/>
            <key>LimitLoadToSessionType</key><string>Aqua</string>
            <key>AssociatedBundleIdentifiers</key>
            <array><string>\(label)</string></array>
        </dict>
        </plist>
        """
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try xml.write(to: plistURL, atomically: true, encoding: .utf8)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var allowTerminate = false
    private var suppressReopenUntil = Date.distantPast

    override init() {
        super.init()
        TerminateGuard.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if SMAppService.mainApp.status == .enabled { try? LoginItem.setEnabled(true) }
        if CommandLine.arguments.contains("--launched-at-login") {
            suppressReopenUntil = Date().addingTimeInterval(3)
        } else {
            DispatchQueue.main.async { self.showPanel() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard Date() >= suppressReopenUntil else { return false }
        showPanel()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func showPanel() {
        if let vpc = IdeaVPC.current { PanelWindow.shared.show(vpc) }
    }
}

@main
struct YogaControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var vpc = IdeaVPC()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(vpc: vpc)
        } label: {
            Image(nsImage: menuBarImage(vpc.menuIcon))
        }
    }
}
