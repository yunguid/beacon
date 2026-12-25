import Foundation
import Dispatch
import Testing
@testable import Beacon

private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("StatsLogTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

private func contents(of url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

private func write(_ text: String, to url: URL) throws {
    try Data(text.utf8).write(to: url)
}

@Suite struct StatsLogTests {
    @Test func appendsUtf8LinesAndAllowsTheExactByteLimit() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            let log = StatsLog(maxBytes: 7, retainedBytes: 6, chunkSize: 2)

            try log.append("é", to: url) // 2 UTF-8 bytes plus LF
            try log.append("abc", to: url) // Reaches exactly 7 bytes.

            #expect(try Data(contentsOf: url) == Data("é\nabc\n".utf8))
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int == 7)
        }
    }

    @Test func ordinaryAppendsUseTheExistingFileWhileThereIsHeadroom() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            let log = StatsLog(maxBytes: 64, retainedBytes: 32, chunkSize: 3)

            try log.append("first", to: url)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let originalFileNumber = attributes[.systemFileNumber] as? NSNumber
            #expect(originalFileNumber != nil)

            try log.append("second", to: url)
            try log.append("third", to: url)

            let finalFileNumber = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
            #expect(finalFileNumber?.uint64Value == originalFileNumber?.uint64Value)
            #expect(try contents(of: url) == "first\nsecond\nthird\n")
        }
    }

    @Test func overflowingAppendKeepsNewestWholeOldLinesBeforeTheNewEntry() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("a\nbb\nccc\n", to: url)
            let log = StatsLog(maxBytes: 12, retainedBytes: 8, chunkSize: 2)

            try log.append("ddd", to: url)

            #expect(try contents(of: url) == "ccc\nddd\n")
            #expect(try Data(contentsOf: url).count == 8)
        }
    }

    @Test func trimsAnOversizedExistingFileToTheNewestWholeLines() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("old\nmid\nnew\nlast\n", to: url)
            let log = StatsLog(maxBytes: 14, retainedBytes: 9, chunkSize: 3)

            try log.trimIfNeeded(at: url)

            #expect(try contents(of: url) == "new\nlast\n")
            #expect(try Data(contentsOf: url).count == 9)
        }
    }

    @Test func skipsAPartialLeadingEntryAcrossSeveralChunks() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("1234567890\nkeep\nlast\n", to: url)
            let log = StatsLog(maxBytes: 20, retainedBytes: 14, chunkSize: 2)

            try log.trimIfNeeded(at: url)

            #expect(try contents(of: url) == "keep\nlast\n")
        }
    }

    @Test func keepsANewEntryLargerThanTheRetentionTargetWhole() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("old\n", to: url)
            let log = StatsLog(maxBytes: 12, retainedBytes: 8, chunkSize: 2)

            try log.append("12345678901", to: url)

            #expect(try contents(of: url) == "12345678901\n")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["stats.jsonl"])
        }
    }

    @Test func compactionLeavesHeadroomForOrdinaryAppends() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("a\nbb\nccc\n", to: url)
            let log = StatsLog(maxBytes: 12, retainedBytes: 8, chunkSize: 2)
            try log.append("ddd", to: url)
            let fileNumber = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber

            try log.append("ee", to: url)

            #expect(try contents(of: url) == "ccc\nddd\nee\n")
            let after = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
            #expect(after == fileNumber)
        }
    }

    @Test func streamingTrimHandlesChunkSplitsInsideUtf8AndLineTerminators() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            // Two-byte chunks split both multi-byte scalars and the LF delimiters.
            try write("old\néé\n🌊\n終\npartial", to: url)
            let log = StatsLog(maxBytes: 14, retainedBytes: 9, chunkSize: 2)

            try log.trimIfNeeded(at: url)

            #expect(try contents(of: url) == "🌊\n終\n")
            #expect(try Data(contentsOf: url).count == 9)
        }
    }

    @Test func trimLeavesMissingAndWithinLimitFilesAlone() throws {
        try withTemporaryDirectory { directory in
            let missingURL = directory.appendingPathComponent("missing.jsonl")
            let existingURL = directory.appendingPathComponent("small.jsonl")
            try write("small\n", to: existingURL)
            let log = StatsLog(maxBytes: 16, retainedBytes: 8, chunkSize: 2)

            try log.trimIfNeeded(at: missingURL)
            try log.trimIfNeeded(at: existingURL)

            #expect(!FileManager.default.fileExists(atPath: missingURL.path))
            #expect(try contents(of: existingURL) == "small\n")
        }
    }

    @Test func appendRepairsAnUnterminatedTailAndKeepsEarlierCompleteLines() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("one\ntwo\npartial-tail", to: url)
            let log = StatsLog(maxBytes: 64, retainedBytes: 48, chunkSize: 3)

            try log.append("three", to: url)

            #expect(try contents(of: url) == "one\ntwo\nthree\n")
        }
    }

    @Test func oversizedOrMalformedEntriesFailWithoutChangingTheFile() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("stats.jsonl")
            try write("keep\n", to: url)
            let log = StatsLog(maxBytes: 8, retainedBytes: 6, chunkSize: 2)

            #expect(throws: (any Error).self) { try log.append("12345678", to: url) }
            #expect(throws: (any Error).self) { try log.append("two\nlines", to: url) }
            #expect(throws: (any Error).self) { try log.append("carriage\rreturn", to: url) }

            #expect(try contents(of: url) == "keep\n")
        }
    }

    @Test func concurrentAppendsToOneInstanceKeepEveryEntryWhole() throws {
        try withTemporaryDirectory { directory in
            let url = directory
                .appendingPathComponent("created", isDirectory: true)
                .appendingPathComponent("stats.jsonl")
            let log = StatsLog(maxBytes: 8_192, retainedBytes: 6_144, chunkSize: 7)
            let entryCount = 160
            let failureLock = NSLock()
            var failureCount = 0

            DispatchQueue.concurrentPerform(iterations: entryCount) { index in
                do {
                    try log.append("entry-\(index)", to: url)
                } catch {
                    failureLock.lock()
                    failureCount += 1
                    failureLock.unlock()
                }
            }

            let lines = try contents(of: url).split(separator: "\n").map(String.init)
            let expected = Set((0..<entryCount).map { "entry-\($0)" })
            #expect(failureCount == 0)
            #expect(lines.count == entryCount)
            #expect(Set(lines) == expected)
        }
    }

    @Test func appendWithEmptyLinesDoesNoDiskIO() throws {
        try withTemporaryDirectory { directory in
            let log = StatsLog(maxBytes: 64, retainedBytes: 32, chunkSize: 8)
            let missingDir = directory.appendingPathComponent("never-created", isDirectory: true)
            let missingURL = missingDir.appendingPathComponent("stats.jsonl")
            let compactedMissing = try log.append([], to: missingURL)
            #expect(!compactedMissing)
            #expect(!FileManager.default.fileExists(atPath: missingDir.path))
            #expect(!FileManager.default.fileExists(atPath: missingURL.path))

            let existingURL = directory.appendingPathComponent("partial.jsonl")
            try write("one\npartial", to: existingURL)
            let before = try FileManager.default.attributesOfItem(atPath: existingURL.path)[.systemFileNumber] as? NSNumber
            let compactedExisting = try log.append([], to: existingURL)
            let after = try FileManager.default.attributesOfItem(atPath: existingURL.path)[.systemFileNumber] as? NSNumber
            #expect(!compactedExisting)
            #expect(before == after)
            #expect(try contents(of: existingURL) == "one\npartial")
        }
    }
}

@Suite struct StatsEventsSanitizationTests {
    @Test func jsonLineSanitizesNonFiniteAndNestedValuesWithoutCrashing() throws {
        let payload: [String: Any] = [
            "nan": Double.nan,
            "pos_inf": Double.infinity,
            "neg_inf": -Double.infinity,
            "float_nan": Float.nan,
            "float_inf": Float.infinity,
            "ns_nan": NSNumber(value: Double.nan),
            "flag_true": true,
            "flag_false": false,
            "count": 7,
            "label": "ok",
            "empty": NSNull(),
            "nested_dict": [
                "bad": Double.nan,
                "inf": Double.infinity,
                "good": 42.5,
                "flag": true
            ] as [String: Any],
            "nested_array": [
                1.0,
                Double.nan,
                -Double.infinity,
                ["deep": Double.infinity] as [String: Any]
            ] as [Any]
        ]

        let line = try #require(jsonLine(payload))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(parsed["nan"] is NSNull)
        #expect(parsed["pos_inf"] is NSNull)
        #expect(parsed["neg_inf"] is NSNull)
        #expect(parsed["float_nan"] is NSNull)
        #expect(parsed["float_inf"] is NSNull)
        #expect(parsed["ns_nan"] is NSNull)
        #expect(parsed["flag_true"] as? Bool == true)
        #expect(parsed["flag_false"] as? Bool == false)
        #expect(parsed["count"] as? Int == 7)
        #expect(parsed["label"] as? String == "ok")
        #expect(parsed["empty"] is NSNull)

        let dict = try #require(parsed["nested_dict"] as? [String: Any])
        #expect(dict["bad"] is NSNull)
        #expect(dict["inf"] is NSNull)
        #expect(dict["good"] as? Double == 42.5)
        #expect(dict["flag"] as? Bool == true)

        let array = try #require(parsed["nested_array"] as? [Any])
        #expect(array.count == 4)
        #expect(array[0] as? Double == 1.0)
        #expect(array[1] is NSNull)
        #expect(array[2] is NSNull)
        let deep = try #require(array[3] as? [String: Any])
        #expect(deep["deep"] is NSNull)

        // Unsupported non-JSON objects fail cleanly with nil instead of throwing an ObjC exception.
        #expect(jsonLine(["unsupported": Date()]) == nil)
    }

    @Test func statsSnapshotsSanitizeNonFiniteDoubles() throws {
        let identity = Identity(iface: "en0", type: NetType.wifi, network: "Example Network",
                                bssid: "02:00:00:00:00:01", router: "192.0.2.1",
                                rssi: -60, noise: -92, txRate: .nan, channel: 36,
                                localRouter: LocalRouter(interface: "en0", address: "192.0.2.1"))
        let badReport = HealthReport(score: 50, loss: .nan, jitterMs: .infinity, latencyMs: -.infinity)

        let sampleObj = buildSampleJSON(id: identity, secs: .nan, latMs: .infinity, latMin: -.infinity, latMax: .nan,
                                        latSrc: "icmp", gwMs: .nan, loss: .infinity, rejected: 0,
                                        down: .nan, up: .infinity, downPeak: -.infinity, upPeak: .nan,
                                        health: 50, localHealth: badReport, localMethod: .icmp)
        let sampleLine = try #require(jsonLine(sampleObj))
        let sampleParsed = try #require(JSONSerialization.jsonObject(with: Data(sampleLine.utf8)) as? [String: Any])
        for key in ["secs", "lat_ms", "lat_min", "lat_max", "gw_ms", "loss", "tx_rate_mbps",
                    "down_Bps", "up_Bps", "down_peak_Bps", "up_peak_Bps",
                    "local_loss", "local_jitter_ms", "local_latency_ms"] {
            #expect(sampleParsed[key] is NSNull, "expected NSNull for \(key)")
        }

        var healthConfig = HealthConfig()
        healthConfig.window = .infinity
        healthConfig.recencyHalfLife = .nan
        var monitoringConfig = MonitoringConfig()
        monitoringConfig.reconnectWindow = -.infinity
        let healthSnapshot = HealthStatsSnapshot(report: badReport, transport: badReport, local: badReport,
                                                 reconnects5m: 0, recentTrouble: [], webChecksFresh: true,
                                                 config: healthConfig, monitoring: monitoringConfig)
        let healthLine = try #require(jsonLine(healthSnapshot.json))
        let healthParsed = try #require(JSONSerialization.jsonObject(with: Data(healthLine.utf8)) as? [String: Any])
        for key in ["health_loss", "health_jitter_ms", "health_latency_ms",
                    "health_window_s", "health_weight_half_life_s", "reconnect_window_s"] {
            #expect(healthParsed[key] is NSNull, "expected NSNull for \(key)")
        }

        var speedResult = SpeedTestResult()
        speedResult.idleLatencyMs = .nan
        speedResult.elapsed = .infinity
        speedResult.download = SpeedPhaseResult(direction: .download, bytes: 1000, mbps: .nan,
                                                streams: 2, loadedLatencyMs: .infinity)
        let speedLine = try #require(jsonLine(SpeedTestStatsSnapshot(result: speedResult, identity: identity).json))
        let speedParsed = try #require(JSONSerialization.jsonObject(with: Data(speedLine.utf8)) as? [String: Any])
        for key in ["idle_latency_ms", "duration_s", "down_mbps", "down_loaded_latency_ms"] {
            #expect(speedParsed[key] is NSNull, "expected NSNull for \(key)")
        }
    }
}

@Suite(.serialized) struct DiagLogSafetyTests {
    @Test func createsBeaconLogWithOwnerOnlyPermissions() throws {
        try withTemporaryDirectory { directory in
            let log = DiagLog(directory: directory, maxFileBytes: 100_000, archives: 1)
            log.enable()
            log.info("test", "private network details")
            log.flush()
            let permissions = try FileManager.default.attributesOfItem(atPath: log.fileURL.path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }
    }

    @Test func throttledMessagesUseMonotonicClockAcrossBackwardWallClockSteps() throws {
        try withTemporaryDirectory { directory in
            var config = LoggingConfig()
            config.diagnosticThrottleInterval = 0.05
            let log = DiagLog(directory: directory, config: config)
            log.enable()
            log.log(.warn, "test", "first-warning", throttleKey: "monotonic-key", at: Date(timeIntervalSince1970: 2_000_000_000))
            // Forward wall-clock jump within monotonic throttle interval stays suppressed.
            log.log(.warn, "test", "suppressed-warning", throttleKey: "monotonic-key", at: Date(timeIntervalSince1970: 2_000_001_000))
            Thread.sleep(forTimeInterval: 0.08)
            // Backward wall-clock step after monotonic interval elapses must not silence warnings.
            log.log(.warn, "test", "after-backward-step", throttleKey: "monotonic-key", at: Date(timeIntervalSince1970: 1_000_000_000))
            log.flush()

            let text = try contents(of: log.fileURL)
            #expect(text.contains("first-warning"))
            #expect(!text.contains("suppressed-warning"))
            #expect(text.contains("after-backward-step"))
        }
    }

    @Test func deinitClosesOpenFileDescriptor() throws {
        try withTemporaryDirectory { directory in
            let before = ResourceUsage.openFileDescriptors()
            for index in 0..<25 {
                let sub = directory.appendingPathComponent("run-\(index)", isDirectory: true)
                weak var released: DiagLog?
                do {
                    let log = DiagLog(directory: sub, maxFileBytes: 100_000, archives: 1)
                    released = log
                    log.enable()
                    log.info("test", "entry \(index)")
                    log.flush()
                }
                #expect(released == nil)
            }
            if let before, let after = ResourceUsage.openFileDescriptors() {
                #expect(after - before < 10, "25 released DiagLog instances grew open fds by \(after - before)")
            }
        }
    }

    @Test func watchdogRepeatedStartAndDeinitDoNotLeak() {
        weak var released: Watchdog?
        do {
            let watchdog = Watchdog()
            released = watchdog
            watchdog.start()
            watchdog.start()
        }
        #expect(released == nil)
    }
}
