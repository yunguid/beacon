"""Lets the speed test of a source tree write down what happens: trace.py TREE. For the trial only."""
import sys
from pathlib import Path
tree = Path(sys.argv[1])
engine, transport = tree / 'Sources/Beacon/Monitoring/speedtest.swift', tree / 'Sources/Beacon/Monitoring/speedtransport.swift'
s = engine.read_text()
def sub(old, new, need=True):
    global s
    if s.count(old) != 1:
        if need: sys.exit(f'{s.count(old)} times: {old[:70]!r}')
        return False
    s = s.replace(old, new); return True
s = s.replace('import Foundation\n', '''import Foundation

enum SpeedTrace {
    static let path = ProcessInfo.processInfo.environment["BEACON_TRACE"]
    static let lock = NSLock()
    nonisolated(unsafe) static var text = ""
    static func note(_ kind: String, _ stream: Int = 0, _ bytes: Int = 0, _ more: String = "") {
        guard path != nil else { return }
        let t = Int(BandwidthClock.now() * 1e5)
        lock.lock(); text += "\\(t) \\(kind) \\(stream) \\(bytes)\\(more)\\n"; lock.unlock()
    }
    static func save() {
        guard let path else { return }
        lock.lock(); try? text.write(toFile: path, atomically: true, encoding: .utf8); lock.unlock()
    }
}
''', 1)
if not sub('let stream = st.started; st.lock.unlock()', 'let stream = st.started; st.lock.unlock()\n            (transport as? URLSessionSpeedTransport)?.traceStream = stream', need=False):
    sub('st.lock.lock(); st.running += 1; st.started += 1; st.lock.unlock()',
        'st.lock.lock(); st.running += 1; st.started += 1; let stream = st.started; st.lock.unlock()\n            (transport as? URLSessionSpeedTransport)?.traceStream = stream')
sub('                    do {\n                        try autoreleasepool {\n', '                    SpeedTrace.note("b", stream, granted)\n                    do {\n                        try autoreleasepool {\n')
sub('timeout: config.requestTimeout) { n in\n', 'timeout: config.requestTimeout) { n in\n                                SpeedTrace.note(direction == .upload ? "c" : "r", stream, n)\n')
sub('                    guard granted > 0 else {\n', '                    guard granted > 0 else {\n                        SpeedTrace.note("x", stream)\n')
s = s.replace('failures += 1\n', 'failures += 1; SpeedTrace.note("f", stream)\n')
sub('        let began = now()\n        var result = SpeedPhaseResult(direction: direction)\n',
    '        let began = now()\n        SpeedTrace.note("P" + direction.rawValue, 0, budget.limit, " rtt \\(idleRTTms ?? -1)")\n        var result = SpeedPhaseResult(direction: direction)\n')
sub('        result.loadedLatencyMs = median(steadyLoaded',
    '        SpeedTrace.note("R", streams, result.bytes, String(format: " mbps %.2f limited %d stable %d seconds %.3f elapsed %.3f", result.mbps ?? -1, result.budgetLimited ? 1 : 0, result.stable ? 1 : 0, result.seconds, result.elapsed)); SpeedTrace.save()\n        result.loadedLatencyMs = median(steadyLoaded')
sub('        let started = now()\n        var result = SpeedTestResult(budgetBytes: config.budgetBytes, lowData: lowData)\n',
    '        var config = config\n        if let n = ProcessInfo.processInfo.environment["BEACON_STREAMS"].flatMap({ Int($0) }) { config.initialStreams = n; config.maxStreams = n }\n        let started = now()\n        var result = SpeedTestResult(budgetBytes: config.budgetBytes, lowData: lowData)\n')
engine.write_text(s)
s = transport.read_text()
sub('    private var cancelled = false\n\n', '    private var cancelled = false\n    var traceStream = 0\n\n')
sub('        current(task)?.metrics = metrics\n', '''        current(task)?.metrics = metrics
        if traceStream > 0 {
            for x in metrics.transactionMetrics {
                func ms(_ d: Date?) -> Int { d.map { Int($0.timeIntervalSince(metrics.taskInterval.start) * 1000) } ?? -1 }
                SpeedTrace.note("m", traceStream, x.isReusedConnection ? 1 : 0, " \\(x.networkProtocolName ?? "-") port \\(x.localPort.map { "\\($0)" } ?? "-") connect \\(ms(x.connectStartDate)) request \\(ms(x.requestStartDate))-\\(ms(x.requestEndDate)) response \\(ms(x.responseStartDate))-\\(ms(x.responseEndDate))")
            }
        }
''')
sub('    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting', '''    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if traceStream > 0 { SpeedTrace.note("s", traceStream, Int(bytesSent)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting''')
transport.write_text(s)
