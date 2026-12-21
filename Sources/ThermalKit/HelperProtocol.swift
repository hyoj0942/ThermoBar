import Foundation

/// Names and paths shared by the app, the root helper and the installer script.
public enum HelperConstants {
    public static let label = "io.thermobar.helper"
    public static let machServiceName = "io.thermobar.helper"
    public static let helperPath = "/Library/PrivilegedHelperTools/io.thermobar.helper"
    public static let plistPath = "/Library/LaunchDaemons/io.thermobar.helper.plist"
    /// Root-owned code-signing requirement for allowed clients (cdhashes of the installed app).
    public static let requirementPath = "/Library/Application Support/ThermoBar/client.requirement"
    /// 2: the policy carries `emergencyLimit` (a version-1 helper ignores it and uses 100 °C).
    public static let protocolVersion = 2
    /// The helper releases all fans when the app has not renewed its lease for this long.
    public static let leaseSeconds: TimeInterval = 30
}

/// XPC interface exported by the root helper. Payloads are JSON so both sides share Codable types.
@objc public protocol ThermoBarHelperXPC {
    /// Applies a `FanPolicy` (JSON). Replies nil on success or an error message.
    func setPolicy(_ policyJSON: Data, withReply reply: @escaping (String?) -> Void)
    /// Keeps the session alive. Without it the helper hands fans back to macOS.
    func renewLease()
    /// Replies with a `HelperStatus` (JSON).
    func status(withReply reply: @escaping (Data) -> Void)
    /// Returns every fan to macOS immediately and switches the policy to System Auto.
    func releaseFans(withReply reply: @escaping () -> Void)
}

public struct HelperStatus: Codable, Equatable, Sendable {
    public struct Fan: Codable, Equatable, Sendable {
        public let id: Int
        public let held: Bool
        public let targetRPM: Double?

        public init(id: Int, held: Bool, targetRPM: Double?) {
            self.id = id
            self.held = held
            self.targetRPM = targetRPM
        }
    }

    public var protocolVersion: Int
    public var controlStyle: String
    public var policyMode: FanPolicy.Mode
    /// Human-readable decision for this tick, e.g. "CPU ≥ 80° → 40%" or "System Auto".
    public var decision: String
    public var emergency: String?
    public var lostControlUntil: Date?
    public var lastError: String?
    public var fans: [Fan]

    public init(protocolVersion: Int, controlStyle: String, policyMode: FanPolicy.Mode, decision: String,
                emergency: String?, lostControlUntil: Date?, lastError: String?, fans: [Fan]) {
        self.protocolVersion = protocolVersion
        self.controlStyle = controlStyle
        self.policyMode = policyMode
        self.decision = decision
        self.emergency = emergency
        self.lostControlUntil = lostControlUntil
        self.lastError = lastError
        self.fans = fans
    }
}

public enum HelperCoding {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
