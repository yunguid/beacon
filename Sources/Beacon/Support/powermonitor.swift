import Foundation
import IOKit.ps

/// Tells whether the Mac runs on battery or in Low Power Mode, and when that changes. macOS reports
/// both changes, so nothing is polled. Use it on the main thread, where `changed` is called too,
/// also while a menu is open. The rules are in `PowerState`.
final class PowerMonitor {
    typealias Reading = (source: String?, lowPowerMode: Bool)

    var onBattery: Bool { state.onBattery }
    /// Called with the new value of `onBattery`.
    var changed: ((Bool) -> Void)?

    private var state = PowerState()
    private let reading: () -> Reading
    private(set) var powerSourceEvents: CFRunLoopSource?
    private var lowPowerModeEvents: NSObjectProtocol?

    init(reading: @escaping () -> Reading = PowerMonitor.current) {
        self.reading = reading
        update()
        lowPowerModeEvents = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in self?.update() }
        // Reports only the charger coming and going, not every percent of the battery.
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let events = IOPSCreateLimitedPowerNotification(Self.powerSourceChanged, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), events, .commonModes)
            powerSourceEvents = events
        } else {
            DiagLog.shared.warn("power", "cannot watch the power source")
        }
        // Something may have changed before both reports were in place.
        update()
    }

    deinit {
        if let powerSourceEvents {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSourceEvents, .commonModes)
            CFRunLoopSourceInvalidate(powerSourceEvents)
        }
        if let lowPowerModeEvents { NotificationCenter.default.removeObserver(lowPowerModeEvents) }
    }

    /// IOKit calls this with the monitor as its context.
    static let powerSourceChanged: IOPowerSourceCallbackType = { context in
        guard let context else { return }
        Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue().update()
    }

    static func current() -> Reading {
        (powerSource(), ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    private static func powerSource() -> String? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return nil }
        return source as String
    }

    private func update() {
        let reading = reading()
        if state.update(source: reading.source, lowPowerMode: reading.lowPowerMode) { changed?(onBattery) }
    }
}
