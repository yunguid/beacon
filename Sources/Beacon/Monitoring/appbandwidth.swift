// Best-effort per-process attribution for the live physical-interface byte totals.

import AppKit
import Darwin
import Foundation

struct AppBandwidthUsage: Equatable {
    let id: String
    let name: String
    let downBytes: Double
    let upBytes: Double
}

struct AppBandwidthSnapshot: Equatable {
    let apps: [AppBandwidthUsage]
    let totalBytes: Double
    let seconds: TimeInterval
    var connections: ConnectionCounts? = nil
}

struct NetTopProcessCounters: Equatable {
    let processName: String
    let pid: Int32
    let bytesIn: UInt64
    let bytesOut: UInt64
}

/// Parses nettop's repeated bytes_in/bytes_out tables. The first table is its lifetime baseline;
/// only the second table contains the requested interval delta.
enum AppBandwidthParser {
    static func parse(_ output: String) -> [NetTopProcessCounters]? {
        let lines = output.components(separatedBy: .newlines)
        let headers = lines.indices.filter { isHeader(lines[$0]) }
        guard headers.count >= 2 else { return nil }
        let end = headers.count > 2 ? headers[2] : lines.endIndex
        let intervalLines = lines[(headers[1] + 1)..<end].compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let header = lines[headers[1]]
        let columns = header.hasPrefix(NettopFormat.headerPrefix)
            ? Array(header.components(separatedBy: ",").dropFirst().dropLast()) : NettopFormat.byteColumns
        var rows: [NetTopProcessCounters] = []
        for line in intervalLines {
            // A process can disappear between nettop's sample and PID attribution, and some
            // process labels cannot be resolved to a PID. Keep the rows we can attribute.
            if let row = parseRow(line, columns: columns) { rows.append(row) }
        }
        // Header-only interval blocks are valid idle samples. A non-empty interval that has no
        // parseable process rows is malformed, so callers can expose unavailable exceptionally.
        guard intervalLines.isEmpty || !rows.isEmpty else { return nil }
        return rows
    }

    private static func isHeader(_ line: String) -> Bool {
        guard line.contains(NettopFormat.bytesIn) else { return false }
        let columns = line.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return columns.contains(NettopFormat.bytesIn) && columns.contains(NettopFormat.bytesOut)
    }

    private static func parseRow(_ line: String, columns: [String]) -> NetTopProcessCounters? {
        // A connection row read as a process would be listed as an app named after its
        // addresses, with the remote port as its pid, and its bytes counted twice.
        guard !NettopFormat.isSocketRow(line) else { return nil }
        var fields = line.split(separator: ",", omittingEmptySubsequences: false)
        // nettop emits a trailing delimiter after each data row.
        if fields.last?.isEmpty == true { fields.removeLast() }
        guard fields.count >= columns.count + 1,
              let inIndex = columns.firstIndex(of: NettopFormat.bytesIn),
              let outIndex = columns.firstIndex(of: NettopFormat.bytesOut) else { return nil }
        let values = Array(fields.suffix(columns.count))
        guard let bytesIn = UInt64(values[inIndex].trimmingCharacters(in: .whitespaces)),
              let bytesOut = UInt64(values[outIndex].trimmingCharacters(in: .whitespaces)) else { return nil }

        // Rejoin everything before the numeric tail so process names containing commas remain
        // intact. nettop appends the pid after the final dot in that process label.
        var label = fields.dropLast(columns.count).joined(separator: ",").trimmingCharacters(in: .whitespaces)
        if label.count >= 2, label.first == "\"", label.last == "\"" {
            label.removeFirst(); label.removeLast()
            label = label.replacingOccurrences(of: "\"\"", with: "\"")
        }
        guard let dot = label.lastIndex(of: ".") else { return nil }
        let pidText = label[label.index(after: dot)...]
        guard let pid = Int32(pidText), pid > 0 else { return nil }
        let name = String(label[..<dot]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return NetTopProcessCounters(processName: name, pid: pid, bytesIn: bytesIn, bytesOut: bytesOut)
    }
}

struct AppBandwidthProcessIdentity: Equatable {
    private static let applicationPrefix = "app:"
    private static let executablePrefix = "exec:"
    private static let processPrefix = "process:"

    var isApplication: Bool { id.hasPrefix(Self.applicationPrefix) }
    static func applicationID(path: String) -> String { applicationPrefix + path }
    static func executableID(path: String) -> String { executablePrefix + path }
    static func processID(name: String, pid: Int32) -> String { "\(processPrefix)\(name.lowercased()):\(pid)" }

    let id: String
    let name: String
}

/// Resolves processes to their outer .app bundle when possible, so nested XPC/helper executables
/// contribute to the owning application. Standalone executables group by their full path.
enum AppBandwidthProcessGrouper {
    static func identity(processName: String,
                         pid: Int32,
                         executablePath: String?,
                         runningApplicationName: String? = nil) -> AppBandwidthProcessIdentity {
        let processName = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        let runningName = nonEmpty(runningApplicationName)

        if let executablePath, !executablePath.isEmpty {
            let resolved = resolve(executablePath)
            if let application = resolved.application { return application }
            let path = resolved.path

            let executableName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return AppBandwidthProcessIdentity(
                id: AppBandwidthProcessIdentity.executableID(path: path),
                name: runningName ?? nonEmpty(executableName) ?? processName
            )
        }

        let fallback = runningName ?? processName
        // Without a path we cannot know whether equal or truncated nettop names belong to the
        // same executable, so keep the pid in the key to avoid merging unrelated processes.
        return AppBandwidthProcessIdentity(id: AppBandwidthProcessIdentity.processID(name: fallback, pid: pid), name: fallback)
    }

    /// What an executable path alone determines. The same few dozen paths recur in every
    /// sample, and resolving one stats each path component and loads its bundle.
    private struct Resolved {
        let path: String
        let application: AppBandwidthProcessIdentity?
    }
    private static let resolvedLock = NSLock()
    private static var resolvedPaths: [String: Resolved] = [:]
    private static let resolvedLimit = 2048

    private static func resolve(_ executablePath: String) -> Resolved {
        resolvedLock.lock()
        let known = resolvedPaths[executablePath]
        resolvedLock.unlock()
        if let known { return known }

        let path = URL(fileURLWithPath: executablePath).standardizedFileURL.path
        var application: AppBandwidthProcessIdentity?
        if let bundlePath = outermostAppBundle(in: path) {
            let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            let bundle = Bundle(url: bundleURL)
            let bundleName = nonEmpty(bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                ?? nonEmpty(bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? nonEmpty(bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
                ?? nonEmpty(bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            // Never empty: the path component matched because it ends in ".app".
            let directoryName = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
            application = AppBandwidthProcessIdentity(
                id: AppBandwidthProcessIdentity.applicationID(path: bundlePath),
                // A helper may have a localizedName such as "Codex (Service)". The owning
                // outer bundle's own metadata or directory name is the stable display name.
                name: AppMenuNames.shortName(bundleID: bundle?.bundleIdentifier,
                                             fallback: bundleName ?? directoryName))
        }
        let resolved = Resolved(path: path, application: application)
        resolvedLock.lock()
        if resolvedPaths.count >= resolvedLimit { resolvedPaths.removeAll() }
        resolvedPaths[executablePath] = resolved
        resolvedLock.unlock()
        return resolved
    }

    /// One entry per identity, in no particular order: the menu ranks them.
    static func aggregate(_ rows: [NetTopProcessCounters],
                          identityFor: (NetTopProcessCounters) -> AppBandwidthProcessIdentity)
        -> [AppBandwidthUsage] {
        struct Totals {
            var identity: AppBandwidthProcessIdentity
            var down = 0.0
            var up = 0.0
        }

        var totals: [String: Totals] = [:]
        for row in rows {
            let identity = identityFor(row)
            var current = totals[identity.id] ?? Totals(identity: identity)
            current.down += Double(row.bytesIn)
            current.up += Double(row.bytesOut)
            // Prefer an identity with a non-empty display name if a fallback row was seen first.
            if current.identity.name.isEmpty, !identity.name.isEmpty { current.identity = identity }
            totals[identity.id] = current
        }

        return totals.values.map {
            AppBandwidthUsage(id: $0.identity.id, name: $0.identity.name,
                              downBytes: $0.down, upBytes: $0.up)
        }
    }

    private static func outermostAppBundle(in path: String) -> String? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard let index = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(components.prefix(index + 1)))
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// When and how long nettop runs. It reads the counters of every socket on the Mac, so it runs
/// only while the menu shows the result.
struct AppSamplingConfig {
    /// Length of the measurements until the first one succeeds, so that a menu that just
    /// opened has its list within a few seconds.
    var firstWindow: TimeInterval = 3
    /// A menu that closes again within this time never starts nettop.
    var openDelay: TimeInterval = 0.25
}

extension Configuration {
    /// Sampling of the traffic of each app.
    static let appSampling = AppSamplingConfig()
}

/// Repeatedly samples nettop away from the main thread while sampling is on, and pairs process
/// byte deltas with an optional physical-interface delta. Attribution is approximate because the
/// samplers start at slightly different times; process totals remain available when interface
/// counters cannot be read.
final class AppBandwidthMonitor {
    static let sampleInterval = Configuration.monitoring.appSampleInterval
    typealias Command = (path: String, arguments: [String])

    private let config: AppSamplingConfig
    private let command: (TimeInterval) -> Command
    private let callbackQueue: DispatchQueue
    /// Runs one sampling loop at a time. When the menu opens again its loop waits here until the
    /// last nettop has ended, so opening and closing quickly cannot pile them up.
    let queue = DispatchQueue(label: "beacon.apps", qos: .utility)

    private let condition = NSCondition()
    private var generation = 0
    private var sampling = false
    private var handler: ((AppBandwidthSnapshot?) -> Void)?
    private var currentProcess: Process?
    private var isActive: Bool { sampling && handler != nil }

    init(config: AppSamplingConfig = Configuration.appSampling, callbackQueue: DispatchQueue = .main,
         command: @escaping (TimeInterval) -> Command = AppBandwidthMonitor.nettop) {
        self.config = config
        self.callbackQueue = callbackQueue
        self.command = command
    }

    /// nettop accumulates all bytes between the baseline and the second sample, so its result
    /// ranks the whole window.
    static func nettop(window: TimeInterval) -> Command {
        ("/usr/bin/nettop", ["-L", "2", "-n", "-x", "-d", "-s", String(Int(window)),
                             "-J", NettopFormat.requestedColumns, "-t", "wifi", "-t", "wired", "-c"])
    }

    /// Sets who receives the results. Nothing is measured before `setSampling` is on.
    func start(handler: @escaping (AppBandwidthSnapshot?) -> Void) { change { self.handler = handler } }

    /// On while the menu is open. Turning it off stops nettop at once.
    func setSampling(_ on: Bool) { change { sampling = on } }

    /// Starts over when the active network connection changes. In-flight results and callbacks
    /// already queued are invalidated.
    func reset() { change(startOver: true) {} }

    func stop() { change { sampling = false; handler = nil } }

    /// Every change of what should run goes through here: the loop that is no longer wanted ends
    /// with its nettop, and a new one starts if sampling is still on.
    private func change(startOver: Bool = false, _ body: () -> Void) {
        condition.lock()
        let wasActive = isActive
        body()
        guard startOver || isActive != wasActive else { condition.unlock(); return }
        generation += 1
        let token = generation, runs = isActive
        let process = currentProcess
        currentProcess = nil
        condition.broadcast()
        condition.unlock()
        requestTermination(process)
        if runs { queue.async { [weak self] in self?.sampleLoop(generation: token) } }
    }

    private func sampleLoop(generation token: Int) {
        guard wait(seconds: config.openDelay, generation: token) else { return }
        var window = config.firstWindow
        var failures = 0
        while isCurrent(token) {
            // This loop is one never-ending work item: without a pool per sample, everything
            // Process, Pipe and NSRunningApplication autorelease piles up (~35 MB/day).
            let snapshot = autoreleasepool { collect(generation: token, window: window) }
            deliver(snapshot, generation: token)
            if snapshot != nil {
                failures = 0
                window = Self.sampleInterval
            } else {
                failures += 1
                let backoff = min(Configuration.monitoring.appRetryMaxDelay, pow(2.0, Double(min(failures - 1, Configuration.monitoring.appRetryMaxExponent))))
                guard wait(seconds: backoff, generation: token) else { return }
            }
        }
    }

    private func collect(generation token: Int, window: TimeInterval) -> AppBandwidthSnapshot? {
        guard isCurrent(token) else { return nil }
        var ancestry = ProcessAncestry()
        ancestry.capture()
        let before = readCounters()
        let beganAt = BandwidthClock.now()
        let timeout = window + Configuration.monitoring.appSampleAllowance
        guard let output = runNettop(generation: token, window: window, timeout: timeout,
                                     captureProcesses: { ancestry.capture() }), isCurrent(token),
              let rows = AppBandwidthParser.parse(output) else { return nil }
        let after = readCounters()
        guard isCurrent(token) else { return nil }
        let seconds = BandwidthClock.now() - beganAt
        guard seconds.isFinite, seconds > 0, seconds <= timeout else { return nil }

        func resolveIdentity(_ row: NetTopProcessCounters) -> AppBandwidthProcessIdentity {
            // A helper that Beacon runs, such as curl, counts as Beacon, not as the user's own.
            if HelperPIDs.shared.contains(row.pid) {
                return AppBandwidthProcessGrouper.identity(processName: "Beacon", pid: getpid(),
                                                           executablePath: Bundle.main.executablePath,
                                                           runningApplicationName: "Beacon")
            }
            return ancestry.identity(processName: row.processName, pid: row.pid)
        }
        let resolved = Dictionary(rows.map { ($0.pid, resolveIdentity($0)) }, uniquingKeysWith: { first, _ in first })
        let identities = AppBandwidthProcessGrouper.aggregate(rows) { resolved[$0.pid]! }
        // The log states packets for a full window, so a short first one has no counts.
        var connections = window == Self.sampleInterval ? ConnectionCounts.parse(output) : nil
        let connectionApps = connections?.processCounts.compactMap { pid, count in
            resolved[pid].map { AppConnectionUsage(id: $0.id, name: $0.name, open: count,
                received: connections?.processPackets[pid]?.received ?? 0,
                sent: connections?.processPackets[pid]?.sent ?? 0) }
        } ?? []
        connections?.apps = connectionApps
        let processTotal = identities.reduce(0.0) { $0 + $1.downBytes + $1.upBytes }
        var totalBytes = processTotal
        if let before, let after {
            let rates = deltaRates(old: before, new: after, dt: seconds)
            let physicalDown = max(0, rates.down * seconds)
            let physicalUp = max(0, rates.up * seconds)
            let physicalTotal = physicalDown + physicalUp
            if physicalTotal.isFinite { totalBytes = physicalTotal }
        }
        return AppBandwidthSnapshot(apps: identities, totalBytes: totalBytes, seconds: seconds,
                                    connections: connections)
    }

    private func runNettop(generation token: Int, window: TimeInterval, timeout: TimeInterval,
                           captureProcesses: () -> Void) -> String? {
        let process = Process()
        let (path, arguments) = command(window)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        // macOS nettop busy-spins if stdin is EOF. Keep the pipe writer open for the full run.
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do { try process.run() } catch {
            for pipe in [inputPipe, outputPipe, errorPipe] {
                try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close()
            }
            DiagLog.shared.warn("apps", "cannot launch nettop: \(error.localizedDescription)", throttleKey: "nettop-launch")
            return nil
        }
        guard attach(process, generation: token) else {
            // Stop nettop first: draining a running nettop would block until it exits on its own.
            terminateAndWait(process)
            try? inputPipe.fileHandleForWriting.close()
            _ = drainAndClose(outputPipe); _ = drainAndClose(errorPipe)
            terminateAndWait(process)
            return nil
        }

        final class DataBox: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
        }
        let output = DataBox()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = drainAndClose(outputPipe)
            output.lock.lock(); output.data = data; output.lock.unlock()
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            _ = drainAndClose(errorPipe)
            drainGroup.leave()
        }
        defer { try? inputPipe.fileHandleForWriting.close() }

        let startedAt = BandwidthClock.now()
        var timedOut = false
        // One wake a second to record short-lived processes; nettop's exit ends the wait at
        // once, including when `change` terminates it.
        while exited.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
            captureProcesses()
            if !isCurrent(token) {
                requestTermination(process)
                break
            }
            if BandwidthClock.now() - startedAt >= timeout {
                timedOut = true
                requestTermination(process)
                break
            }
        }
        if process.isRunning { terminateAndWait(process) }
        if !process.isRunning { process.waitUntilExit() }
        _ = drainGroup.wait(timeout: .now() + Configuration.reliability.helperDrainTimeout)
        detach(process, generation: token)

        // terminationStatus raises an Objective-C exception while the process is still running.
        guard !process.isRunning else {
            DiagLog.shared.error("apps", "nettop survived SIGKILL", throttleKey: "nettop-zombie")
            return nil
        }
        guard !timedOut, isCurrent(token) else {
            if timedOut { DiagLog.shared.warn("apps", "nettop timed out", throttleKey: "nettop-timeout") }
            return nil
        }
        guard process.terminationStatus == 0 else {
            DiagLog.shared.warn("apps", "nettop exited \(process.terminationStatus)", throttleKey: "nettop-exit")
            return nil
        }
        captureProcesses()
        output.lock.lock(); let data = output.data; output.lock.unlock()
        return String(data: data, encoding: .utf8)
    }

    private func attach(_ process: Process, generation token: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard isActive, generation == token else { return false }
        currentProcess = process
        return true
    }

    private func detach(_ process: Process, generation token: Int) {
        condition.lock(); defer { condition.unlock() }
        if generation == token, currentProcess === process { currentProcess = nil }
    }

    private func isCurrent(_ token: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return isActive && generation == token
    }

    /// False when the run ended before or during the wait.
    private func wait(seconds: TimeInterval, generation token: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let until = Date().addingTimeInterval(seconds)
        while isActive, generation == token {
            guard condition.wait(until: until) else { break }
        }
        return isActive && generation == token
    }

    private func deliver(_ snapshot: AppBandwidthSnapshot?, generation token: Int) {
        callbackQueue.async { [weak self] in
            guard let self else { return }
            self.condition.lock()
            let handler = self.isActive && self.generation == token ? self.handler : nil
            self.condition.unlock()
            handler?(snapshot)
        }
    }

    private func requestTermination(_ process: Process?) {
        guard let process, process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            if process.isRunning { _ = Darwin.kill(pid, SIGKILL) }
        }
    }

    private func terminateAndWait(_ process: Process) {
        terminateProcess(process, grace: Configuration.reliability.helperTerminateGrace)
    }

}
