import Foundation

/// The most likely place of a problem. `unknown` means there is not enough evidence yet;
/// it must not be shown as healthy.
enum FaultLocation: String, Codable, Sendable, CaseIterable {
    case none, wifi, router, internet, dns, loginPage, offline, unknown
}

struct Diagnosis: Codable, Equatable, Sendable {
    var location: FaultLocation
    /// One short sentence for the menu.
    var summary: String
    /// Measurements that support the summary, such as "Signal -82 dBm".
    var evidence: [String] = []
}

/// Everything the fault finder may use. nil means not measured, which is different from bad.
struct DiagnosisInput: Equatable {
    /// A `NetType` value.
    var connectionType: String
    var wifi: WiFiReading? = nil
    var router: HealthReport? = nil
    var internet: HealthReport? = nil
    var loginPage: Bool? = nil
}
