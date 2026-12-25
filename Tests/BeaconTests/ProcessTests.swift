import Foundation
import Testing
@testable import Beacon

@Suite(.serialized) struct ProcessTests {
    private static func openFDs() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    }

    /// Without blocking a thread, see `onOwnThread`.
    private static func runHelpers(atOnce count: Int) async {
        let group = DispatchGroup()
        for _ in 0..<count {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for _ in 0..<25 { _ = runProc("/usr/bin/true", []) }
                group.leave()
            }
        }
        await withCheckedContinuation { done in group.notify(queue: .global()) { done.resume() } }
    }

    @Test func returnsStdout() {
        #expect(runProc("/bin/echo", ["hi"]) == "hi\n")
        #expect(runProc("/usr/bin/false", [], requireSuccess: true) == nil)
    }

    /// The probe loop runs helpers back to back on busy GCD threads whose autorelease pools rarely
    /// drain. Pipe handles left for dealloc piled up into thousands of fds until spawns failed.
    @Test func doesNotLeakPipeDescriptors() async {
        let before = Self.openFDs()
        await Self.runHelpers(atOnce: 8)
        let grown = Self.openFDs() - before
        #expect(grown < 20, "200 helper runs left \(grown) descriptors open")
    }

    /// Live NSConcreteTask objects in this process, via heap(1).
    private static func liveTasks() -> Int? {
        let r = runProcess("/usr/bin/heap", ["\(getpid())"], timeout: 60)
        guard let line = r.stdout.split(separator: "\n").first(where: { $0.contains("NSConcreteTask") }) else {
            return r.succeeded ? 0 : nil
        }
        return line.split(separator: " ").first.flatMap { Int($0) }
    }

    @Test func finishedHelpersAreFreed() async throws {
        guard let before = Self.liveTasks() else { return }  // heap(1) unavailable here
        await Self.runHelpers(atOnce: 4)
        let after = try #require(Self.liveTasks())
        #expect(after - before < 10, "100 helper runs left \(after - before) Process objects alive")
    }

    @Test func launchFailureIsDistinctFromFailure() {
        let missing = runProcess("/nonexistent/ping", [])
        #expect(!missing.launched)
        #expect(runProc("/nonexistent/ping", []) == nil)
        let failed = runProcess("/bin/sh", ["-c", "exit 2"])
        #expect(failed.launched)
        #expect(failed.outcome == .exited(2))
    }

    @Test func helperIgnoringSigtermIsKilled() {
        let t0 = Date()
        let r = runProcess("/bin/sh", ["-c", "trap '' TERM; sleep 30"], timeout: 0.3)
        #expect(r.outcome == .timedOut)
        #expect(Date().timeIntervalSince(t0) < 6)
    }
}

@Suite(.serialized) struct DiagLogTests {
    func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("beacon-diaglog-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func totalBytes(_ dir: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.reduce(0) { sum, name in
            let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path))?[.size] as? Int
            return sum + (size ?? 0)
        }
    }

    @Test func rotationBoundsTotalSize() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let log = DiagLog(directory: dir, maxFileBytes: 20_000, archives: 2)
        log.enable()
        for i in 0..<2000 { log.info("test", "line \(i) " + String(repeating: "x", count: 100)) }
        log.flush()
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["Beacon.1.log", "Beacon.2.log", "Beacon.log"])
        #expect(totalBytes(dir) <= 3 * 20_000)
        let newest = try String(contentsOf: log.fileURL, encoding: .utf8)
        #expect(newest.contains("line 1999 "))
    }

    @Test func reopensAfterDeletionAndSanitizesLines() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let log = DiagLog(directory: dir, maxFileBytes: 100_000, archives: 1)
        log.enable()
        log.info("test", "first")
        log.flush()
        try FileManager.default.removeItem(at: dir)
        log.info("test", "second\nforged line")
        log.info("test", String(repeating: "y", count: 50_000))
        log.flush()
        let text = try String(contentsOf: log.fileURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("second ⏎ forged line"))
        #expect(lines[1].utf8.count <= DiagLog.maxLineBytes)
    }

    @Test func disabledLogWritesNothing() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let log = DiagLog(directory: dir, maxFileBytes: 100_000, archives: 1)
        log.info("test", "hello")
        log.flush()
        #expect(!FileManager.default.fileExists(atPath: log.fileURL.path))
    }
}

@Suite struct WatchdogTests {
    @Test func healthyProcessHasNoProblems() {
        let r = Watchdog.Reading(fileDescriptors: ResourceUsage.openFileDescriptors(),
                                 threads: ResourceUsage.threadCount(),
                                 footprintBytes: ResourceUsage.footprintBytes(), mainUnresponsive: 0)
        #expect(r.fileDescriptors != nil && r.threads != nil && r.footprintBytes != nil)
        #expect(Watchdog.problems(r, limits: .init()).isEmpty)
    }

    @Test func leaksAndHangsAreReported() {
        let r = Watchdog.Reading(fileDescriptors: 4856, threads: 20, footprintBytes: 50_000_000, mainUnresponsive: 300)
        let problems = Watchdog.problems(r, limits: .init())
        #expect(problems.count == 2)
        #expect(problems[0].contains("4856"))
    }

    @Test func descriptorLimitLeavesHeadroomBelowProcessLimit() {
        let r = Watchdog.Reading(fileDescriptors: 200, threads: 20, footprintBytes: 1, mainUnresponsive: 0, fileLimit: 256)
        #expect(Watchdog.problems(r, limits: .init()).count == 1)
    }

    /// The watchdog as it runs: a check every minute, each of them up to `watchdogLeeway` late, and a
    /// main thread that answers at once except in `stall`. Returns when and for how long it was silent.
    private func checks(_ late: (Int) -> TimeInterval, stall: Range<TimeInterval>, minutes: Int = 40) -> [(at: TimeInterval, silent: TimeInterval)] {
        let limits = ReliabilityConfig()
        var main = Watchdog.MainThread(at: 0), answerAt = TimeInterval.infinity
        return (1...minutes).map { minute in
            let now = Double(minute) * limits.watchdogInterval + late(minute)
            if answerAt <= now { main.answered(); answerAt = .infinity }
            let silent = main.check(at: now, interval: limits.watchdogInterval)
            answerAt = min(answerAt, stall.contains(now) ? stall.upperBound : now)
            return (now, silent)
        }
    }

    @Test func onlyAMainThreadThatIsSilentForTheWholeLimitCountsAsHung() throws {
        let limits = ReliabilityConfig(), leeway = limits.watchdogLeeway
        // Each check on time, each one late, and changing from one to the other.
        for late: (Int) -> TimeInterval in [{ _ in 0 }, { _ in leeway }, { $0 % 2 == 0 ? 0 : leeway }, { $0 % 3 == 0 ? leeway : 0 }] {
            for start in stride(from: 300.0, to: 480, by: 7) {
                // A Mac that is only busy.
                for length in [31, 55, 90, limits.mainHang] {
                    let longest = checks(late, stall: start..<start + length).map(\.silent).max()
                    #expect(try #require(longest) <= limits.mainHang, "busy for \(length) s from \(start)")
                }
                // An app that hangs is found within five minutes.
                let found = try #require(checks(late, stall: start..<(.infinity)).first { $0.silent > limits.mainHang })
                #expect(found.at - start <= 300)
            }
        }
    }

    @Test func sleepIsNoSilenceOfTheMainThread() {
        var main = Watchdog.MainThread(at: 0)
        // The Mac falls asleep after the first check, before the main thread can answer.
        let silences = [60.0, 30_000, 30_090].map { main.check(at: $0, interval: 60) }
        #expect(silences == [0, 0, 90])
    }

    @Test func learningTheNameOfTheSameLinkIsNotANetworkChange() {
        let unnamed = Identity(iface: "en0", type: NetType.wifi, network: PortName.wifi, bssid: nil, router: "192.0.2.1",
                               rssi: nil, noise: nil, txRate: nil, channel: nil)
        var named = unnamed; named.network = "Example Network"; named.bssid = "02:00:00:00:00:01"
        var other = named; other.network = "Other Example"; other.bssid = "02:00:00:00:00:02"
        var elsewhere = unnamed; elsewhere.router = "192.0.2.254"
        #expect(unnamed.sameNetwork(as: named))
        #expect(named.sameNetwork(as: unnamed))
        #expect(!named.sameNetwork(as: other))
        #expect(!elsewhere.sameNetwork(as: named))
    }

    /// With a name it is a roam. Without one it can just as well be another network.
    @Test func anotherAccessPointIsTheSameNetworkOnlyWhenItHasAName() {
        func link(_ name: String, _ bssid: String) -> Identity {
            Identity(iface: "en0", type: NetType.wifi, network: name, bssid: bssid, router: "192.0.2.1",
                     rssi: nil, noise: nil, txRate: nil, channel: nil)
        }
        let old = "02:00:00:00:00:01", new = "02:00:00:00:00:02"
        #expect(link("Example Network", old).sameNetwork(as: link("Example Network", new)))
        #expect(!link("Example Network", old).sameNetwork(as: link("Other Example", new)))
        #expect(!link(PortName.wifi, old).sameNetwork(as: link(PortName.wifi, new)))
        var elsewhere = link("Example Network", new)
        elsewhere.router = "192.0.2.254"
        #expect(!link("Example Network", old).sameNetwork(as: elsewhere))
    }

    @Test func helperPIDsAreRememberedBoundedly() {
        let reg = HelperPIDs()
        reg.add(42, at: 0)
        #expect(reg.contains(42, at: 10))
        #expect(!reg.contains(42, at: HelperPIDs.maxAge + 1))
        for i in 0..<(HelperPIDs.maxCount + 50) { reg.add(Int32(1000 + i), at: Double(i)) }
        #expect(reg.count <= HelperPIDs.maxCount)
        let r = runProcess("/bin/sh", ["-c", "echo $$"])
        #expect(HelperPIDs.shared.contains(Int32(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1))
    }

    @Test func redactedSSIDIsNotANetworkName() {
        #expect(isRedactedSSID("<redacted>"))
        #expect(isRedactedSSID(" "))
        #expect(!isRedactedSSID("Example Network"))
    }
}
