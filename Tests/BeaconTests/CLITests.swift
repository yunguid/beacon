import Foundation
import Testing
@testable import Beacon

@Suite struct CLITests {
    @Test func selectsEachDiagnosticCommand() {
        #expect(CLICommand.parse(arguments: ["--sample"]) == .sample)
        #expect(CLICommand.parse(arguments: ["--local-sample"]) == .localSample)
        #expect(CLICommand.parse(arguments: ["--local-probe"]) == .localProbe)
        #expect(CLICommand.parse(arguments: ["--speedtest"]) == .speedTest(lowData: false))
        #expect(CLICommand.parse(arguments: ["--help"]) == .help)
        #expect(CLICommand.parse(arguments: ["-h"]) == .help)
        #expect(CLICommand.parse(arguments: ["--version"]) == .version)
        #expect(CLICommand.parse(arguments: ["-v"]) == .version)
    }

    @Test func lowDataAppliesToSpeedTestsRegardlessOfArgumentOrder() {
        for arguments in [["--speedtest", "--low-data"], ["--low-data", "--speedtest"],
                          ["--speedtest", "--low-data", "--speedtest", "--low-data"]] {
            #expect(CLICommand.parse(arguments: arguments) == .speedTest(lowData: true))
        }
        #expect(CLICommand.parse(arguments: ["--low-data", "--sample"]) == .sample)
        #expect(CLICommand.parse(arguments: ["--local-probe", "--low-data"]) == .localProbe)
    }

    @Test func conflictingCommandsKeepExistingPrecedence() {
        let cases: [([String], CLICommand)] = [
            (["--help", "--version", "--sample", "--local-probe", "--local-sample", "--speedtest"], .help),
            (["-h", "--unknown"], .help),
            (["--version", "--sample", "--local-probe", "--local-sample", "--speedtest"], .version),
            (["--sample", "--local-probe", "--local-sample", "--speedtest"], .sample),
            (["--local-probe", "--local-sample", "--speedtest"], .localProbe),
            (["--local-sample", "--speedtest", "--low-data"], .localSample)
        ]
        for (arguments, expected) in cases {
            #expect(CLICommand.parse(arguments: arguments) == expected)
            #expect(CLICommand.parse(arguments: arguments.reversed()) == expected)
        }
    }

    @Test func unrecognizedLongFlagsReturnUnknown() {
        #expect(CLICommand.parse(arguments: ["--foo"]) == .unknown("--foo"))
        #expect(CLICommand.parse(arguments: ["--unknown"]) == .unknown("--unknown"))
        #expect(CLICommand.parse(arguments: ["--sample=value"]) == .unknown("--sample=value"))
        #expect(CLICommand.parse(arguments: ["--SAMPLE"]) == .unknown("--SAMPLE"))
        #expect(CLICommand.parse(arguments: ["--speedtest", "--lowdata"]) == .unknown("--lowdata"))
        #expect(CLICommand.parse(arguments: ["--unknown", "--sample"]) == .unknown("--unknown"))
        #expect(CLICommand.parse(arguments: ["--first", "--second"]) == .unknown("--first"))
    }

    @Test func absentCommandsAndLaunchArgumentsPreserveGUIFallback() {
        for arguments in [
            [],
            ["--low-data"],
            [LaunchOption.noWindow],
            ["-psn_0_12345"],
            ["-NSDocumentRevisionsDebugMode", "YES"],
            ["-AppleLanguages", "(en)"],
            ["-psn_0_12345", LaunchOption.noWindow]
        ] {
            #expect(CLICommand.parse(arguments: arguments) == nil)
        }
        #expect(CLICommand.parse(arguments: ["-psn_0_12345", "--sample"]) == .sample)
        #expect(CLICommand.parse(arguments: [LaunchOption.noWindow, "--version"]) == .version)
    }

    @Test func helpVersionAndUnknownReturnExpectedExitCodes() {
        #expect(CLI.run(.help) == 0)
        #expect(CLI.run(.version) == 0)
        #expect(CLI.run(.unknown("--bad")) == 2)
        for flag in ["--sample", "--local-sample", "--local-probe", "--speedtest", "--low-data", "--version", "--help"] {
            #expect(CLI.usage.contains(flag))
        }
        #expect(CLI.versionString(version: "1.2.3") == "Beacon 1.2.3")
        #expect(CLI.versionString(version: nil) == "Beacon dev")
        #expect(CLI.versionString(version: "  ") == "Beacon dev")
    }

    @Test func applyingWiFiPopulatesSignalAndMissingIdentityFields() {
        let base = Identity(iface: "en0", type: NetType.wifi, network: PortName.wifi, bssid: nil, router: "192.0.2.1",
                            rssi: nil, noise: nil, txRate: nil, channel: nil)
        let sample = WiFiSample(at: Date(), interface: "en0", ssid: "Example Network", bssid: "02:00:00:00:00:01",
                                rssi: -58, noise: -90, txRateMbps: 866.0, channel: 149)
        let reading = WiFiReading(at: sample.at, state: .joined, sample: sample)

        let merged = CLI.applyingWiFi(reading, to: base)
        #expect(merged.rssi == -58)
        #expect(merged.noise == -90)
        #expect(merged.txRate == 866.0)
        #expect(merged.channel == 149)
        #expect(merged.bssid == "02:00:00:00:00:01")
        #expect(merged.network == "Example Network")

        var alreadyNamed = base
        alreadyNamed.network = "Other Example"
        let keptName = CLI.applyingWiFi(reading, to: alreadyNamed)
        #expect(keptName.network == "Other Example")
        #expect(keptName.rssi == -58)

        let ethernet = Identity(iface: "en5", type: NetType.ethernet, network: "Ethernet", bssid: nil, router: "192.0.2.1",
                                rssi: nil, noise: nil, txRate: nil, channel: nil)
        #expect(CLI.applyingWiFi(reading, to: ethernet) == ethernet)
        #expect(CLI.applyingWiFi(nil, to: base) == base)
    }
}
