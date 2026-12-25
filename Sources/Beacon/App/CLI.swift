import Darwin
import Foundation

/// CLI selection is independent of AppKit startup and does not perform any I/O.
enum CLICommand: Equatable {
    case help
    case version
    case sample
    case localSample
    case localProbe
    case speedTest(lowData: Bool)
    case unknown(String)

    private enum Flag: String {
        case help = "--help"
        case shortHelp = "-h"
        case version = "--version"
        case shortVersion = "-v"
        case sample = "--sample"
        case localSample = "--local-sample"
        case localProbe = "--local-probe"
        case speedTest = "--speedtest"
        case lowData = "--low-data"
    }

    /// Arguments exclude the executable name. Preserve precedence when multiple commands are
    /// supplied: help, version, sample, local probe, local sample, speed test. Unrecognized `--`
    /// flags return `.unknown` unless help is requested. App launch flags (`--no-window` and
    /// single-dash macOS arguments such as `-psn_*`, `-NS*`, `-Apple*`) are ignored so GUI startup
    /// stays intact. Low Data Mode applies only to speed tests.
    static func parse(arguments: [String]) -> Self? {
        var flags = Set<Flag>()
        var unknownFlag: String?
        for arg in arguments {
            if let flag = Flag(rawValue: arg) {
                flags.insert(flag)
            } else if arg == LaunchOption.noWindow {
                continue
            } else if unknownFlag == nil, arg.hasPrefix("--"), arg.count > 2 {
                unknownFlag = arg
            }
        }
        if flags.contains(.help) || flags.contains(.shortHelp) { return .help }
        if let unknownFlag { return .unknown(unknownFlag) }
        if flags.contains(.version) || flags.contains(.shortVersion) { return .version }
        if flags.contains(.sample) { return .sample }
        if flags.contains(.localProbe) { return .localProbe }
        if flags.contains(.localSample) { return .localSample }
        if flags.contains(.speedTest) { return .speedTest(lowData: flags.contains(.lowData)) }
        return nil
    }
}

/// Executes diagnostics using the same measurement services as the menu-bar app.
/// Returns the process exit code; only main.swift terminates the process.
enum CLI {
    private static let localSampleCount = 20

    static let usage = """
    Usage: Beacon [option]

    Options:
      --sample                  Run one round of probes and print a JSON summary
      --local-sample            Send 20 probes to the local router
      --local-probe             Test each local router protocol once
      --speedtest [--low-data]  Run a speed test (8 MB budget with --low-data)
      --version, -v             Print the Beacon version
      --help, -h                Print this help message
    """

    static func versionString(
        version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    ) -> String {
        let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = (trimmed?.isEmpty == false ? trimmed : nil) ?? "dev"
        return "Beacon \(resolved)"
    }

    static func run(_ command: CLICommand) -> Int32 {
        switch command {
        case .help:
            print(usage)
            return 0
        case .version:
            print(versionString())
            return 0
        case .unknown(let flag):
            writeError("Unknown option: \(flag)\nRun Beacon --help for usage.\n")
            return 2
        case .sample: return sample()
        case .localSample: return local(probeAllProtocols: false)
        case .localProbe: return local(probeAllProtocols: true)
        case .speedTest(let lowData): return speedTest(lowData: lowData)
        }
    }

    static func applyingWiFi(_ reading: WiFiReading?, to identity: Identity) -> Identity {
        guard let sample = reading?.sample else { return identity }
        var updated = identity
        if updated.type == NetType.wifi {
            updated.rssi = updated.rssi ?? sample.rssi
            updated.noise = updated.noise ?? sample.noise
            updated.txRate = updated.txRate ?? sample.txRateMbps
            updated.channel = updated.channel ?? sample.channel
            if updated.bssid == nil { updated.bssid = sample.bssid }
            if updated.network == nil || updated.network == PortName.wifi, let ssid = sample.ssid {
                updated.network = ssid
            }
        } else if updated.type == NetType.vpn {
            if updated.bssid == nil { updated.bssid = sample.bssid }
            if updated.network == nil || updated.network == PortName.vpn, let ssid = sample.ssid {
                updated.network = ssid
            }
        }
        return updated
    }

    private static func writeError(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
    }

    private static func sample() -> Int32 {
        let bandwidth = measureBandwidth()
        let down = bandwidth.rates.down, up = bandwidth.rates.up
        var r = Latency.measure(gateway: nil)
        // There may well be a router. A ping to it would make macOS ask for the local network.
        r.gatewayOutcome = .unmeasured("skipped")
        let wifiReading = readWiFi()
        let id = applyingWiFi(wifiReading, to: resolveIdentitySample())
        let latStr = r.ms.map { String(format: "%.1f", $0) } ?? "nan"
        let netName = id.network ?? "none"
        let netJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: [netName]),
           let s = String(data: data, encoding: .utf8) {
            netJSON = String(s.dropFirst().dropLast())
        } else {
            netJSON = "\"\(netName)\""
        }
        let downI = UInt64(finiteNonNeg(down, max: 1e13)?.rounded() ?? 0)
        let upI = UInt64(finiteNonNeg(up, max: 1e13)?.rounded() ?? 0)
        print("latency_ms=\(latStr) down_Bps=\(downI) up_Bps=\(upI) type=\(id.type) network=\(netJSON)")
        print("probe: \(r.logLine)")
        let loss = r.total > 0 ? Double(r.failed + r.rejected) / Double(r.total) : 1.0
        let obj = buildSampleJSON(id: id, secs: bandwidth.seconds, latMs: r.ms, latMin: r.ms, latMax: r.ms, latSrc: r.source?.rawValue,
                                  gwMs: nil, loss: r.ms == nil ? 1.0 : loss, rejected: r.rejected,
                                  down: down, up: up, downPeak: down, upPeak: up,
                                  health: r.internetReachable ? nil : 0,
                                  internetChecks: r.internetChecks, captive: r.captive)
        print("wifi: \(formatWiFi(wifiReading))")
        guard let line = jsonLine(obj) else {
            writeError("Failed to encode sample JSON.\n")
            return 1
        }
        print(line)
        return 0
    }

    /// The Wi-Fi service of macOS can take long to answer, so the wait has an end.
    private static func readWiFi() -> WiFiReading? {
        let answer = Locked<WiFiReading?>(nil), answered = DispatchSemaphore(value: 0)
        CoreWLANSource.shared.read { answer.set($0); answered.signal() }
        _ = answered.wait(timeout: .now() + 3)
        return answer.value
    }

    private static func formatWiFi(_ reading: WiFiReading?) -> String {
        guard let reading else { return "no answer" }
        let readout = WiFiReadout(reading)
        return ([readout.value] + readout.details).joined(separator: ", ")
    }

    private static func local(probeAllProtocols: Bool) -> Int32 {
        func router() -> LocalRouter? {
            resolveLocalRouter(preferred: parseRoute().iface, ports: hardwarePorts())
        }
        guard let target = router() else {
            print(LocalHealthTracker().menuTitle(router: nil, report: nil)); return 1
        }
        if probeAllProtocols {
            print("Router: \(target.address) on \(target.interface)")
            for method in LocalProbeMethod.allCases {
                switch LocalProtocols.probe(method, target) {
                case .reply(let r): print(String(format: "%@: %.2fms", method.label, r.ms))
                case .lost: print("\(method.label): no reply")
                case .unmeasured(let why): print("\(method.label): unavailable (\(why))")
                }
            }
            return 0
        }
        let session = LocalProbeSession()
        print("Router: \(target.address) on \(target.interface); \(localSampleCount) probes, \(String(format: "%g", Configuration.monitoring.probeInterval)) seconds apart")
        var tracker = LocalHealthTracker()
        var lastMethod: LocalProbeMethod?
        var i = 0
        while i < localSampleCount {
            let start = HealthTracker.now()
            guard let result = session.poll(target) else {
                Thread.sleep(forTimeInterval: Configuration.monitoring.localConfirmationInterval)
                continue
            }
            tracker.record(result.outcome, method: result.method)
            if result.method != lastMethod {
                print("method: \(result.method.label)")
                lastMethod = result.method
            }
            switch result.outcome {
            case .reply(let reply): print(String(format: "probe %d: %.2fms", i + 1, reply.ms))
            case .lost: print("probe \(i + 1): no reply")
            case .unmeasured(let why): print("probe \(i + 1): unavailable (\(why))")
            }
            i += 1
            if i < localSampleCount {
                Thread.sleep(forTimeInterval: max(0, Configuration.monitoring.localConfirmationInterval - (HealthTracker.now() - start)))
            }
        }
        guard router() == target else { print("Local network changed; result discarded"); return 1 }
        print(tracker.menuTitle(router: target.address, report: tracker.report()))
        return 0
    }

    private static func speedTest(lowData: Bool) -> Int32 {
        // Same engine as the menu, without the UI. `--low-data` uses the smaller budget.
        let config = lowData ? SpeedTestConfig.lowData : SpeedTestConfig.standard
        var last = ""
        let result = SpeedTest.run(config: config, lowData: lowData,
                                   makeTransport: { URLSessionSpeedTransport() }, progress: { p in
            let line: String
            switch p {
            case .latency: line = "measuring latency"
            case .transfer(let d, let mbps): line = "\(d.rawValue) " + (mbps.map { String(format: "%.1f Mbps", $0) } ?? "starting")
            }
            if line != last {
                print(line)
                fflush(stdout)
                last = line
            }
        })
        print(result.title)
        print(result.detail)
        return result.status == .failed ? 1 : 0
    }
}
