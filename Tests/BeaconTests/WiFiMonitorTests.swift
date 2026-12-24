import CoreWLAN
import Foundation
import Testing
@testable import Beacon

private let first = "02:00:00:00:00:01", second = "02:00:00:00:00:02"

private let mainQueueMark: DispatchSpecificKey<Bool> = {
    let key = DispatchSpecificKey<Bool>()
    DispatchQueue.main.setSpecific(key: key, value: true)
    return key
}()

/// The thread alone is not enough: on Linux any thread can run the main queue.
private func isOnMain() -> Bool { Thread.isMainThread || DispatchQueue.getSpecific(key: mainQueueMark) == true }

// MARK: - Monitor

/// Answers when the test says so, on the thread the test picks.
private final class FakeSource: WiFiSource {
    var unanswered: [(WiFiReading?) -> Void] = []
    var changed: (() -> Void)?
    private(set) var reads = 0, starts = 0, stops = 0
    func read(_ done: @escaping (WiFiReading?) -> Void) { reads += 1; unanswered.append(done) }
    func start(changed: @escaping () -> Void) { starts += 1; self.changed = changed }
    func stop() { stops += 1 }
}

@Suite @MainActor struct WiFiMonitorTests {
    private let source = FakeSource()
    private let asleep = Locked<TimeInterval>(0)

    private func makeMonitor() -> WiFiMonitor { WiFiMonitor(source: source, timeAsleep: { [asleep] in asleep.value }) }

    private func reading(_ bssid: String, at seconds: TimeInterval = 0) -> WiFiReading {
        let at = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
        return WiFiReading(at: at, state: .joined,
                           sample: WiFiSample(at: at, interface: "en0", ssid: "Example Network", bssid: bssid, rssi: -60))
    }

    /// Runs what is already waiting for the main thread.
    private func mainThread() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private func answer(_ reading: WiFiReading?) async {
        guard !source.unanswered.isEmpty else { Issue.record("no reading is under way"); return }
        source.unanswered.removeFirst()(reading)
        await mainThread()
    }

    private func change() async {
        source.changed?()
        await mainThread()
    }

    @Test func startReadsAtOnceAndKeepsTheLatestReading() async {
        let monitor = makeMonitor()
        var readings: [WiFiReading] = []
        monitor.onReading = { readings.append($0) }
        monitor.poll()
        #expect(source.reads == 0)
        monitor.start()
        monitor.start()
        #expect(source.starts == 1 && source.reads == 1)
        #expect(monitor.latest == nil)
        await answer(reading(first))
        #expect(monitor.latest == reading(first))
        monitor.poll()
        await answer(reading(first, at: 5))
        #expect(readings == [reading(first), reading(first, at: 5)])
        #expect(monitor.latest == reading(first, at: 5))
    }

    @Test func pollsDoNotPileUpBehindASlowReading() async {
        let monitor = makeMonitor()
        monitor.start()
        for _ in 0..<5 { monitor.poll() }
        #expect(source.reads == 1)
        await answer(reading(first))
        // The slow reading stands in for the polls it held up.
        #expect(source.reads == 1)
        monitor.poll()
        #expect(source.reads == 2)
    }

    @Test func aChangeIsReadWithoutWaitingForThePoll() async {
        let monitor = makeMonitor()
        monitor.start()
        await answer(reading(first))
        await change()
        #expect(source.reads == 2)
    }

    @Test func changesDuringAReadingCauseExactlyOneMore() async {
        let monitor = makeMonitor()
        monitor.start()
        for _ in 0..<4 { await change() }
        #expect(source.reads == 1)
        await answer(reading(first))
        #expect(source.reads == 2)
        await answer(reading(first))
        #expect(source.reads == 2)
        #expect(source.unanswered.isEmpty)
    }

    @Test func oneRoamIsReportedForABurstOfChanges() async {
        let monitor = makeMonitor()
        var log: [String] = []
        monitor.onReading = { log.append($0.sample?.bssid ?? "-") }
        monitor.onRoam = { log.append("roam to \($0.toBSSID)") }
        monitor.start()
        await answer(reading(first))
        for _ in 0..<3 { await change() }
        await answer(reading(second, at: 2))
        await change()
        for _ in 0..<5 where !source.unanswered.isEmpty { await answer(reading(second, at: 2.1)) }
        #expect(source.unanswered.isEmpty)
        #expect(log.prefix(3) == [first, second, "roam to \(second)"])
        #expect(log.filter { $0.hasPrefix("roam") }.count == 1)
        #expect(log.count > 3)
    }

    @Test func aRoamDuringSleepIsNotReportedHoweverShortTheSleep() async {
        let monitor = makeMonitor()
        var roams = 0
        monitor.onRoam = { _ in roams += 1 }
        monitor.start()
        await answer(reading(first))
        asleep.set(4)
        monitor.poll()
        await answer(reading(second, at: 6))
        #expect(roams == 0)
        // Awake again: the next move counts.
        monitor.poll()
        await answer(reading(first, at: 11))
        #expect(roams == 1)
    }

    @Test func anUnansweredRadioChangesNothing() async {
        let monitor = makeMonitor()
        var readings = 0
        monitor.onReading = { _ in readings += 1 }
        monitor.start()
        await answer(reading(first))
        monitor.poll()
        await answer(nil)
        #expect(readings == 1)
        #expect(monitor.latest == reading(first))
        monitor.poll()
        #expect(source.reads == 3)
    }

    @Test func nothingArrivesAfterStop() async {
        let monitor = makeMonitor()
        var readings = 0
        monitor.onReading = { _ in readings += 1 }
        monitor.start()
        await answer(reading(first))
        monitor.poll()
        monitor.stop()
        monitor.stop()
        #expect(source.stops == 1)
        #expect(monitor.latest == nil)
        await answer(reading(second, at: 5))
        await change()
        monitor.poll()
        #expect(readings == 1)
        #expect(monitor.latest == nil)
        #expect(source.reads == 2)
    }

    @Test func aRestartDropsTheOldReadingAndStillKeepsToOneAtATime() async {
        let monitor = makeMonitor()
        var readings: [WiFiReading] = []
        monitor.onReading = { readings.append($0) }
        monitor.start()
        monitor.stop()
        monitor.start()
        #expect(source.reads == 1)
        await answer(reading(first))
        #expect(readings.isEmpty)
        #expect(source.reads == 2)
        await answer(reading(second, at: 1))
        #expect(readings == [reading(second, at: 1)])
    }

    @Test func callsBackOnTheMainThread() async {
        let monitor = makeMonitor()
        var onMain: [Bool] = []
        monitor.onReading = { _ in onMain.append(isOnMain()) }
        monitor.onRoam = { _ in onMain.append(isOnMain()) }
        monitor.start()
        for (index, bssid) in [first, second].enumerated() {
            let done = source.unanswered.removeFirst(), reading = reading(bssid, at: Double(index))
            await withCheckedContinuation { answered in
                DispatchQueue.global().async { done(reading); answered.resume() }
            }
            await mainThread()
            monitor.poll()
        }
        #expect(onMain == [true, true, true])
    }
}

// MARK: - CoreWLAN values

@Suite struct WiFiMappingTests {
    @Test func enumsAreMappedByRawValue() {
        #expect((0...4).map(WiFiMapping.band) == [nil, .ghz2, .ghz5, .ghz6, nil])
        #expect((0...5).map(WiFiMapping.widthMHz) == [nil, 20, 40, 80, 160, nil])
        #expect((0...8).map(WiFiMapping.standard) == [nil, .a, .b, .g, .wifi4, .wifi5, .wifi6, .wifi7, nil])
    }

    @Test func hiddenNamesAndEmptyValuesAreNil() {
        #expect(["Example Network", "<redacted>", "", " ", nil].map(WiFiMapping.name) == ["Example Network", nil, nil, nil, nil])
        #expect([-61, 0].map(WiFiMapping.measured) == [-61, nil])
        #expect([780.0, 0, -1, .nan, .infinity].map(WiFiMapping.measured) == [780, nil, nil, nil, nil])
    }
}

// MARK: - CoreWLAN source

private final class FakeRadio: WiFiRadio {
    var on = true, joined = true
    var network: String? = "Example Network", accessPoint: String? = first
    var rssi = -61, noise = -92, rate = 780.0, phy = CWPHYMode.mode11ax.rawValue
    var channel = (number: 149, width: CWChannelWidth.width80MHz.rawValue, band: CWChannelBand.band5GHz.rawValue)
    /// How many of the next requests fail, the way CoreWLAN reports a failure.
    var failures = 0
    /// Runs before a request is answered, so that a test can move the Mac between two requests.
    var beforeAnswer: ((String) -> Void)?
    var requests: [String] = []
    private(set) var askedOnMain = false

    private func answer<T>(_ value: @autoclosure () -> T, orFailure failure: T, _ request: String = #function) -> T {
        requests.append(request)
        if isOnMain() { askedOnMain = true }
        if failures > 0 { failures -= 1; return failure }
        beforeAnswer?(request)
        return value()
    }
    private var linked: Bool { on && joined }
    func powerOn() -> Bool { answer(on, orFailure: false) }
    func ssid() -> String? { answer(linked ? network : nil, orFailure: nil) }
    func bssid() -> String? { answer(linked ? accessPoint : nil, orFailure: nil) }
    func rssiValue() -> Int { answer(linked ? rssi : 0, orFailure: 0) }
    func noiseMeasurement() -> Int { answer(linked ? noise : 0, orFailure: 0) }
    func transmitRate() -> Double { answer(linked ? rate : 0, orFailure: 0) }
    func currentPHYMode() -> Int { answer(linked ? phy : 0, orFailure: 0) }
    func currentChannel() -> (number: Int, width: Int, band: Int)? { answer(channel, orFailure: nil) }
}

private final class FakeClient: WiFiClient {
    var radio: FakeRadio?
    var refusesEvents = false
    private(set) var events: [CWEventType] = []
    /// Weak, as it is in CoreWLAN.
    private(set) weak var delegate: AnyObject?
    init(_ radio: FakeRadio?) { self.radio = radio }
    func radio(named name: String?) -> (interface: String, radio: WiFiRadio)? { radio.map { (name ?? "en0", $0) } }
    func report(to delegate: CWEventDelegate?) { self.delegate = delegate }
    func startMonitoringEvent(with type: CWEventType) throws {
        if refusesEvents { throw CocoaError(.featureUnsupported) }
        events.append(type)
    }
    func stopMonitoringAllEvents() throws { events = [] }
}

@Suite struct CoreWLANSourceTests {
    /// A source on fake connections and a clock that the test moves. `read` waits for the queue of
    /// the source, so whatever was asked before it has happened when it returns.
    private final class Fixture: @unchecked Sendable {
        let radio = FakeRadio()
        let time = Locked<TimeInterval>(1000)
        let changes = Locked(0)
        let clients = Locked<[(client: FakeClient, replacement: Bool)]>([])
        let connectedOnMain = Locked(false)
        private(set) lazy var source = CoreWLANSource(now: { [time] in time.value },
                                                      makeClient: { [radio, clients, connectedOnMain] replacement in
            let client = FakeClient(radio)
            clients.mutate { $0.append((client, replacement)) }
            if isOnMain() { connectedOnMain.set(true) }
            return client
        })
        var client: FakeClient { clients.value.last!.client }

        func start() { source.start { [changes] in changes.mutate { $0 += 1 } } }
        func read() -> WiFiReading? { source.read(interface: "en0") }
        func wait(_ seconds: TimeInterval) { time.mutate { $0 += seconds } }
        /// What the next reading asks of CoreWLAN.
        func requests() -> [String] { radio.requests = []; _ = read(); return radio.requests }
    }

    private let config = Configuration.wifiSampler

    @Test func aReadingHasEveryValueInBeaconsTerms() throws {
        let reading = try #require(Fixture().read())
        #expect(reading.state == .joined)
        #expect(reading.sample == WiFiSample(at: reading.at, interface: "en0", ssid: "Example Network", bssid: first,
                                             rssi: -61, noise: -92, txRateMbps: 780, channel: 149, channelWidthMHz: 80,
                                             band: .ghz5, standard: .wifi6))
    }

    /// The counts are also in the documentation.
    @Test func aSteadyStateCostsFewRequests() {
        let fixture = Fixture()
        #expect(fixture.requests().count == 9)
        #expect(fixture.requests() == ["bssid()", "rssiValue()", "transmitRate()", "noiseMeasurement()", "currentChannel()"])
        fixture.radio.joined = false
        _ = fixture.read()
        #expect(fixture.requests().count == 5)
        fixture.radio.on = false
        _ = fixture.read()
        #expect(fixture.requests() == ["powerOn()"])
        fixture.radio.on = true; fixture.radio.joined = true; fixture.radio.network = nil; fixture.radio.accessPoint = nil
        _ = fixture.read()
        #expect(fixture.requests().count == 7)
    }

    @Test func aValueThatMacOSDoesNotSupplyIsNil() throws {
        let fixture = Fixture()
        fixture.radio.rssi = 0; fixture.radio.noise = 0; fixture.radio.rate = 0; fixture.radio.phy = 0
        fixture.radio.channel = (0, 0, 0)
        let reading = try #require(fixture.read())
        #expect(reading.state == .joined)
        #expect(reading.sample == WiFiSample(at: reading.at, interface: "en0", ssid: "Example Network", bssid: first))
    }

    @Test(arguments: ["name", "access point", "signal", "rate"])
    func anyOneValueShowsALink(_ value: String) {
        let fixture = Fixture()
        fixture.radio.network = value == "name" ? "Example Network" : nil
        fixture.radio.accessPoint = value == "access point" ? first : nil
        fixture.radio.rssi = value == "signal" ? -61 : 0
        fixture.radio.rate = value == "rate" ? 780 : 0
        #expect(fixture.read()?.state == .joined)
        fixture.radio.joined = false
        #expect(fixture.read()?.state == .notJoined)
    }

    @Test func theSignalIsReadWithoutLocationAccess() throws {
        let fixture = Fixture()
        fixture.radio.network = "<redacted>"; fixture.radio.accessPoint = nil
        let sample = try #require(fixture.read()?.sample)
        #expect(sample.ssid == nil && sample.bssid == nil)
        #expect(sample.rssi == -61)
        // Nothing announces that access was granted, so each reading asks for the names.
        fixture.radio.network = "Example Network"; fixture.radio.accessPoint = first
        #expect(fixture.read()?.sample?.ssid == "Example Network")
    }

    @Test func statesWithoutALinkAreToldApart() {
        let fixture = Fixture()
        for joinedBefore in [false, true] {
            // The fake keeps its channel, and a channel alone is not a link.
            fixture.radio.on = true; fixture.radio.joined = joinedBefore
            #expect(fixture.read()?.state == (joinedBefore ? .joined : .notJoined))
            fixture.radio.joined = false
            #expect(fixture.read()?.state == .notJoined)
            #expect(fixture.read()?.sample == nil)
            fixture.radio.joined = joinedBefore
            _ = fixture.read()
            fixture.radio.on = false
            #expect(fixture.read()?.state == .off)
        }
    }

    @Test func aFailedRequestIsNotReadAsWiFiOff() {
        let fixture = Fixture()
        fixture.radio.failures = 1
        #expect(fixture.read()?.state == .joined)
        // Four getters without an answer look like no link, and then `powerOn` fails as well.
        fixture.radio.failures = 5
        #expect(fixture.read()?.state == .joined)
        #expect(fixture.radio.failures == 0)
    }

    @Test func aNewAccessPointIsAskedForItsNameAndStandard() {
        let fixture = Fixture()
        _ = fixture.read()
        fixture.radio.accessPoint = second; fixture.radio.network = "Example Network 2"; fixture.radio.phy = 7
        let sample = fixture.read()?.sample
        #expect(sample?.ssid == "Example Network 2")
        #expect(sample?.standard == .wifi7)
    }

    @Test func namesFromTwoNetworksAreNotMixed() {
        let fixture = Fixture()
        // The Mac joins another network after its access point was read and before its name was.
        fixture.radio.beforeAnswer = { [radio = fixture.radio] in
            guard $0 == "ssid()" else { return }
            radio.accessPoint = second; radio.network = "Example Network 2"
        }
        let during = fixture.read()
        #expect(during?.state == .joined)
        #expect(during?.sample?.ssid == nil && during?.sample?.bssid == nil)
        let after = fixture.read()?.sample
        #expect(after?.bssid == second && after?.ssid == "Example Network 2")
    }

    @Test func nothingIsReusedAfterAChangeOrForLong() {
        let fixture = Fixture()
        _ = fixture.read()
        fixture.radio.phy = CWPHYMode.mode11ac.rawValue
        #expect(fixture.read()?.sample?.standard == .wifi6)
        fixture.source.linkDidChangeForWiFiInterface(withName: "en0")
        #expect(fixture.read()?.sample?.standard == .wifi5)
        fixture.radio.phy = CWPHYMode.mode11n.rawValue
        fixture.wait(config.refreshInterval - 1)
        #expect(fixture.read()?.sample?.standard == .wifi5)
        fixture.wait(1)
        #expect(fixture.read()?.sample?.standard == .wifi4)
    }

    @Test func anUnfinishedAnswerIsNotReused() {
        // A radio that has just joined can answer before its standard is known.
        let fixture = Fixture()
        fixture.radio.phy = 0
        #expect(fixture.read()?.sample?.standard == nil)
        fixture.radio.phy = CWPHYMode.mode11ax.rawValue
        #expect(fixture.read()?.sample?.standard == .wifi6)
    }

    @Test func anAdapterThatComesAndGoesIsNoticed() {
        let fixture = Fixture()
        _ = fixture.read()
        fixture.client.radio = nil
        fixture.wait(config.refreshInterval)
        #expect(fixture.read()?.state == .noAdapter)
        fixture.client.radio = fixture.radio
        #expect(fixture.read()?.state == .joined)
    }

    @Test func everyChangeIsPassedOn() {
        let fixture = Fixture()
        fixture.start()
        _ = fixture.read()
        #expect(fixture.client.events == [.powerDidChange, .ssidDidChange, .bssidDidChange, .linkDidChange])
        #expect(fixture.client.delegate === fixture.source)
        fixture.source.powerStateDidChangeForWiFiInterface(withName: "en0")
        fixture.source.ssidDidChangeForWiFiInterface(withName: "en0")
        fixture.source.bssidDidChangeForWiFiInterface(withName: "en0")
        fixture.source.linkDidChangeForWiFiInterface(withName: "en0")
        // A change during the interruption was not announced.
        fixture.source.clientConnectionInterrupted()
        _ = fixture.read()
        #expect(fixture.changes.value == 5)
        #expect(fixture.clients.value.count == 1)
    }

    @Test func aClosedConnectionIsReplacedAndListensAgain() {
        let fixture = Fixture()
        fixture.start()
        _ = fixture.read()
        let old = fixture.client
        fixture.wait(config.reconnectDelay)
        fixture.source.clientConnectionInvalidated()
        #expect(fixture.read()?.state == .joined)
        #expect(fixture.changes.value == 1)
        #expect(fixture.clients.value.map(\.replacement) == [false, true])
        #expect(old.delegate == nil)
        #expect(fixture.client.delegate === fixture.source)
        #expect(fixture.client.events == CoreWLANSource.events)
    }

    @Test func aConnectionThatKeepsClosingIsNotReplacedInALoop() {
        let fixture = Fixture()
        _ = fixture.read()
        fixture.wait(config.reconnectDelay)
        fixture.source.clientConnectionInvalidated()
        #expect(fixture.read()?.state == .joined)
        fixture.source.clientConnectionInvalidated()
        fixture.wait(config.reconnectDelay - 1)
        // Nothing is known, which is not the same as Wi-Fi off.
        #expect(fixture.read() == nil)
        #expect(fixture.clients.value.count == 2)
        fixture.wait(1)
        #expect(fixture.read()?.state == .joined)
        #expect(fixture.clients.value.count == 3)
    }

    @Test func eventsThatWereRefusedAreRequestedAgain() {
        let fixture = Fixture()
        _ = fixture.read()
        fixture.client.refusesEvents = true
        fixture.start()
        #expect(fixture.read()?.state == .joined)
        fixture.client.refusesEvents = false
        _ = fixture.read()
        #expect(fixture.client.events.isEmpty)
        for _ in 0..<2 {
            fixture.wait(config.refreshInterval)
            _ = fixture.read()
            #expect(fixture.client.events == CoreWLANSource.events)
        }
    }

    @Test func stopEndsTheEventsAndNotTheReadings() {
        let fixture = Fixture()
        fixture.start()
        fixture.source.stop()
        fixture.source.linkDidChangeForWiFiInterface(withName: "en0")
        #expect(fixture.read()?.state == .joined)
        #expect(fixture.changes.value == 0)
        #expect(fixture.client.events.isEmpty)
        fixture.wait(config.reconnectDelay)
        fixture.source.clientConnectionInvalidated()
        #expect(fixture.read()?.state == .joined)
        #expect(fixture.client.events.isEmpty)
    }

    @Test @MainActor func staysOffTheMainThread() async {
        let fixture = Fixture()
        fixture.start()
        let reading = await withCheckedContinuation { done in fixture.source.read { done.resume(returning: $0) } }
        #expect(reading?.state == .joined)
        #expect(!fixture.connectedOnMain.value)
        #expect(!fixture.radio.askedOnMain)
    }

    @Test @MainActor func aStalledServiceDoesNotHoldUpTheMainThread() async {
        let fixture = Fixture(), gate = DispatchSemaphore(value: 0), answered = Locked(false)
        // Once open, the gate stays open.
        fixture.radio.beforeAnswer = { _ in _ = gate.wait(timeout: .now() + 2); gate.signal() }
        fixture.source.read { _ in answered.set(true) }
        fixture.source.start {}
        fixture.source.stop()
        #expect(!answered.value)
        gate.signal()
        await withCheckedContinuation { done in fixture.source.read { _ in done.resume() } }
        #expect(answered.value)
    }

    @Test @MainActor func aBurstOfEventsForOneMoveIsOneRoam() async {
        let fixture = Fixture()
        var config = config
        // The readings carry the real time, and a busy Mac can take long between two of them.
        config.roamWindow = 3600
        let monitor = WiFiMonitor(source: fixture.source, config: config, timeAsleep: { 0 })
        var readings = 0, roams: [RoamEvent] = []
        monitor.onReading = { _ in readings += 1 }
        monitor.onRoam = { roams.append($0) }
        /// An event travels to the main thread, back to the source and to the main thread again.
        func settle() async {
            for _ in 0..<4 {
                await withCheckedContinuation { done in fixture.source.read { _ in done.resume() } }
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            }
        }
        monitor.start()
        await settle()
        #expect(readings == 1)
        fixture.radio.accessPoint = second; fixture.radio.rssi = -50
        fixture.source.linkDidChangeForWiFiInterface(withName: "en0")
        fixture.source.bssidDidChangeForWiFiInterface(withName: "en0")
        fixture.source.ssidDidChangeForWiFiInterface(withName: "en0")
        await settle()
        #expect(readings >= 3)
        #expect(roams.map(\.fromBSSID) == [first])
        #expect(roams.map(\.toBSSID) == [second])
        #expect(roams.first?.rssiBefore == -61)
        #expect(roams.first?.rssiAfter == -50)
    }

    /// The one test that uses the real framework. The answer depends on the Mac, so only its form is
    /// checked. The names stay out of the test output.
    @Test func theRealFrameworkAnswersOffTheMainThread() async throws {
        let source = CoreWLANSource(), answers = Locked<[WiFiReading?]>([])
        source.start {}
        source.read { reading in answers.mutate { $0.append(reading) } }
        for _ in 0..<1000 {
            if !answers.value.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        source.stop()
        let reading = try #require(answers.value.first ?? nil, "no answer within 10 seconds")
        let joined = reading.state == .joined, hasSample = reading.sample != nil
        #expect(joined == hasSample)
    }

    #if canImport(ObjectiveC)
    /// The methods are optional, so a mistyped one compiles and is never called.
    @Test func hasTheMethodsThatCoreWLANCalls() {
        for method in [#selector(CWEventDelegate.powerStateDidChangeForWiFiInterface(withName:)),
                       #selector(CWEventDelegate.ssidDidChangeForWiFiInterface(withName:)),
                       #selector(CWEventDelegate.bssidDidChangeForWiFiInterface(withName:)),
                       #selector(CWEventDelegate.linkDidChangeForWiFiInterface(withName:)),
                       #selector(CWEventDelegate.clientConnectionInterrupted),
                       #selector(CWEventDelegate.clientConnectionInvalidated)] {
            #expect(CoreWLANSource.shared.responds(to: method), "\(method)")
        }
    }
    #endif
}
