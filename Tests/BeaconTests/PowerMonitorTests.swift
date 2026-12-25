import Foundation
import IOKit.ps
import Testing
@testable import Beacon

/// The connection to macOS. The rules are in `PowerStateTests`.
@Suite @MainActor struct PowerMonitorTests {
    @Test func usesTheNameThatIOKitGivesTheBattery() {
        #expect(PowerState.battery == kIOPMBatteryPowerKey)
        let source = PowerMonitor.current().source
        #expect([kIOPMACPowerKey, kIOPMBatteryPowerKey, kIOPMUPSPowerKey].contains(source))
    }

    @Test(.timeLimit(.minutes(1))) func reportsBothKindsOfChange() async throws {
        var reading: PowerMonitor.Reading = (kIOPMACPowerKey, false)
        var changes: [Bool] = []
        let monitor = PowerMonitor { reading }
        monitor.changed = { changes.append($0) }
        #expect(!monitor.onBattery)
        let events = try #require(monitor.powerSourceEvents)
        #expect(CFRunLoopContainsSource(CFRunLoopGetMain(), events, .commonModes))

        reading.source = kIOPMBatteryPowerKey
        PowerMonitor.powerSourceChanged(Unmanaged.passUnretained(monitor).toOpaque())
        #expect(monitor.onBattery && changes == [true])

        reading = (kIOPMACPowerKey, false)
        // As macOS does it, from another thread.
        DispatchQueue.global().async {
            NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        }
        while changes.count < 2, !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(!monitor.onBattery && changes == [true, false])
    }

    @Test func stopsWatchingWhenReleased() throws {
        weak var released: PowerMonitor?
        var events: CFRunLoopSource?
        do {
            let monitor = PowerMonitor()
            released = monitor
            events = monitor.powerSourceEvents
        }
        #expect(released == nil)
        let source = try #require(events)
        #expect(!CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes))
        #expect(!CFRunLoopSourceIsValid(source))
    }
}
