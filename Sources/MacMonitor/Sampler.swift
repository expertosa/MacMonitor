import Foundation
import Combine
import MacMonitorCore

/// One immutable snapshot published per tick (single objectWillChange per tick).
struct Snapshot {
    var cpu: Double = 0                 // 0...1
    var cpuHistory: [Double] = Array(repeating: 0, count: 60)
    var memory = MemoryStats()
    var volumes: [Volume] = []          // boot volume first, then other local disks
    var netIn: Double = 0               // bytes/s
    var netOut: Double = 0              // bytes/s
    var gpu: Double?
    var battery: BatteryStats?
    // CPU detail
    var cpuUser: Double = 0
    var cpuSystem: Double = 0
    var perCore: [Double] = []
    var load: [Double] = []
    // Disk activity (bytes/s); nil until two samples exist or while the section is off
    var diskIO: (read: Double, write: Double)?
    // Network detail
    var localIP: String?
    var netTotalIn: UInt64 = 0          // bytes since boot
    var netTotalOut: UInt64 = 0
    var thermal: ProcessInfo.ThermalState = .nominal
    #if !APPSTORE
    var sensors = SensorReadings()
    var processes: [ProcessUsage] = []
    #endif

    var memFraction: Double { memory.fraction }
}

/// Samples this Mac on a timer whose interval follows Preferences.updateInterval.
/// Expensive readers (GPU, battery, SMC, processes) only run when something shows them.
@MainActor
final class Sampler: NSObject, ObservableObject {
    @Published private(set) var snapshot = Snapshot()

    /// Called on the main thread after every tick (status bar title, alerts, widget bridge).
    var onTick: ((Snapshot) -> Void)?

    private let reader = LocalStatsReader()
    private let prefs: Preferences
    private var timer: Timer?
    private var tickCount = 0
    private var prefsSub: AnyCancellable?
    /// False while the desktop panel is hidden or completely covered (window occlusion).
    /// Panel-only readers then pause and SwiftUI isn't re-rendered; the menu bar, alerts and
    /// widget bridge keep getting every tick through `onTick`.
    var panelActive = true {
        didSet {
            guard panelActive != oldValue, panelActive else { return }
            snapshot = working
        }
    }
    private var working = Snapshot()
    /// The newest tick's values, even while the panel isn't being redrawn.
    var latest: Snapshot { working }

    #if !APPSTORE
    private lazy var smc: SMC? = SMC()
    private lazy var processSampler = ProcessSampler()
    #endif

    init(prefs: Preferences) {
        self.prefs = prefs
        super.init()
        snapshot.memory = reader.memory()
        _ = reader.cpuLoad()                    // establish baselines
        _ = reader.networkRates()
        snapshot.volumes = reader.volumes()
        snapshot.battery = reader.battery()
        snapshot.localIP = SystemInfo.localIPv4()
        snapshot.load = SystemInfo.loadAverage()
        working = snapshot
        tick()
        schedule(interval: prefs.updateInterval)
        prefsSub = prefs.$updateInterval.removeDuplicates().dropFirst()
            .sink { [weak self] value in self?.schedule(interval: value) }
    }

    private func schedule(interval: Double) {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        t.tolerance = interval * 0.2
        RunLoop.main.add(t, forMode: .common)   // keep firing while the menu is open
        timer = t
    }

    /// Seconds covered by the history bars.
    var historySeconds: Int { Int(prefs.updateInterval) * snapshot.cpuHistory.count }

    @objc private func tick() {
        var s = working                        // copy, mutate, publish once
        tickCount &+= 1
        let every = { (seconds: Double) -> Bool in
            let n = max(1, Int((seconds / self.prefs.updateInterval).rounded()))
            return self.tickCount % n == 0
        }

        if let c = reader.cpuLoad() {
            s.cpu = c
            s.cpuUser = reader.cpuUser
            s.cpuSystem = reader.cpuSystem
            s.perCore = reader.perCore
        }
        s.cpuHistory.removeFirst()
        s.cpuHistory.append(s.cpu)
        s.memory = reader.memory()
        if let n = reader.networkRates() { s.netIn = n.rx; s.netOut = n.tx }
        s.netTotalIn = reader.netTotals.rx
        s.netTotalOut = reader.netTotals.tx
        if every(10) {
            s.volumes = reader.volumes()
            s.localIP = SystemInfo.localIPv4()
        }
        if every(2) {
            s.load = SystemInfo.loadAverage()
            s.thermal = ProcessInfo.processInfo.thermalState
        }

        let menu = prefs.menuBarItems
        let panel = panelActive
        if (panel && prefs.shows(.gpu)) || menu.contains(.gpu) {
            s.gpu = reader.gpuUtilization()
        } else if !panel && prefs.shows(.gpu) {
            // keep the last value (and the layout) while the panel is covered
        } else {
            s.gpu = nil
        }
        if prefs.shows(.diskActivity) {
            if panel, let io = reader.diskIORates() { s.diskIO = io }
        } else {
            s.diskIO = nil
        }
        if every(10) || menu.contains(.battery) { s.battery = reader.battery() }

        #if !APPSTORE
        if (prefs.shows(.sensors) || menu.contains(.temperature)) && every(3) {
            s.sensors = smc?.readings() ?? SensorReadings()
        } else if !prefs.shows(.sensors) && !menu.contains(.temperature) {
            s.sensors = SensorReadings()
        }
        if prefs.shows(.processes) {
            if panel && every(3) { s.processes = processSampler.top(3) }
        } else if !s.processes.isEmpty {
            s.processes = []
        }
        #endif

        working = s
        if panelActive { snapshot = s }
        onTick?(s)
    }
}
