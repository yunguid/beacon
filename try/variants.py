"""Adds switches for the upload to a source tree that trace.py has changed, and records what the interface really sent: variants.py TREE. For the trial only."""
import sys
from pathlib import Path
engine = Path(sys.argv[1]) / 'Sources/Beacon/Monitoring/speedtest.swift'
s = engine.read_text()
def sub(old, new):
    global s
    if s.count(old) != 1: sys.exit(f'{s.count(old)} times: {old[:70]!r}')
    s = s.replace(old, new)
sub('enum SpeedTrace {\n', '''enum SpeedTrace {
    static func number(_ name: String) -> Double? { ProcessInfo.processInfo.environment["BEACON_" + name].flatMap { Double($0) } }
    static let growth = number("GROWTH") ?? 2
    /// Writes down every 5 ms how many bytes all interfaces have sent and received.
    static func watchTheWire() {
        guard path != nil, let first = readCounters() else { return }
        func sum(_ c: [String: UInt64]) -> Int { Int(c.values.reduce(0, +)) }
        let sent = sum(first.tx), received = sum(first.rx)
        Thread.detachNewThread {
            while true {
                if let c = readCounters() { note("w", 0, sum(c.tx) - sent, " \\(sum(c.rx) - received)") }
                usleep(5000)
            }
        }
    }
''')
sub('        var config = config\n', '''        var config = config
        SpeedTrace.watchTheWire()
        if let n = SpeedTrace.number("FIRST") { config.initialRequest = Int(n) }
        if let n = SpeedTrace.number("TARGET") { config.uploadRequestTarget = n }
        if SpeedTrace.number("PATIENT") != nil { config.minSteady = 60 }
''')
sub('        for direction in [SpeedDirection.download, .upload] {\n',
    '        for direction in SpeedTrace.number("UP") == nil ? [SpeedDirection.download, .upload] : [.upload] {\n')
sub('            let phaseBudget = ByteBudget(limit: max(0, cap))\n',
    '            let phaseBudget = ByteBudget(limit: Int(SpeedTrace.number("UP") ?? Double(max(0, cap))))\n')
sub('extendTo: max(0, ceiling)', 'extendTo: SpeedTrace.number("UP") == nil ? max(0, ceiling) : nil')
sub('Double(2 * size)', 'SpeedTrace.growth * Double(size)')
engine.write_text(s)
