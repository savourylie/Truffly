import DigUpKit
import Foundation
import IOKit.ps

/// Monitors macOS native power, thermal, and Low Power Mode signals and forwards them to the engine's `ResourcePolicy`.
/// Event-driven: power-source, thermal, and Low Power Mode changes call `onChange`; nothing polls.
final class PowerPolicy {
    private var indexOnBattery: Bool
    private let onChange: (ResourceSignals) -> Void
    nonisolated(unsafe) private var powerSource: CFRunLoopSource?   // main thread, and deinit
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private(set) var signals: ResourceSignals
    var blocker: String? { ResourcePolicy.evaluate(signals).backfillBlocker }

    init(indexOnBattery: Bool, onChange: @escaping (ResourceSignals) -> Void) {
        self.indexOnBattery = indexOnBattery
        self.onChange = onChange
        signals = Self.currentSignals(indexOnBattery: indexOnBattery)

        let me = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource(powerSourceChanged, me)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSource = source
        }
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.reevaluate() }
            })
        }
    }

    deinit {
        if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .defaultMode) }
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The "index on battery too" setting changed.
    func setIndexOnBattery(_ on: Bool) {
        indexOnBattery = on
        reevaluate()
    }

    fileprivate func reevaluate() {
        let now = Self.currentSignals(indexOnBattery: indexOnBattery)
        guard now != signals else { return }
        signals = now
        let decision = ResourcePolicy.evaluate(now)
        log("power: backfill \(decision.backfillBlocker.map { "waits (\($0))" } ?? "may run")"
            + (decision.throttleMs > 0 ? " · throttle \(decision.throttleMs) ms" : ""))
        onChange(now)
    }

    nonisolated static func currentSignals(indexOnBattery: Bool) -> ResourceSignals {
        let info = ProcessInfo.processInfo
        let thermal: ThermalLevel
        switch info.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .nominal
        }
        return ResourceSignals(isLowPowerMode: info.isLowPowerModeEnabled,
                               thermal: thermal,
                               onACPower: onACPower(),
                               indexOnBattery: indexOnBattery)
    }

    nonisolated static func backfillBlocker(indexOnBattery: Bool) -> String? {
        ResourcePolicy.evaluate(currentSignals(indexOnBattery: indexOnBattery)).backfillBlocker
    }

    nonisolated static func onACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        else { return true }   // no power-source info: a desktop Mac
        return type == kIOPMACPowerKey
    }
}

/// IOKit calls this on the main run loop when the power source changes.
private nonisolated func powerSourceChanged(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let address = UInt(bitPattern: context)
    MainActor.assumeIsolated {
        Unmanaged<PowerPolicy>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue().reevaluate()
    }
}
