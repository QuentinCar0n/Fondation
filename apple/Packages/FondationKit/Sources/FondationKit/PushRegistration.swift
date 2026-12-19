import Foundation

// Push to mobile (account service `push.go`, daemon `mobile_push.rs`). The iOS app registers its
// APNs device token with the Fondation account, as the signed-in device; the machine asks the
// account service to notify that device when a turn finishes, fails or waits for the user.
// Pure helpers here (covered by PushRegistrationTests); the app wires them to UIKit.

/// APNs device token as the account service stores it.
public enum PushToken {
    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Which APNs gateway a build's tokens belong to (`aps-environment`).
public enum APSEnvironment {
    /// True for a development-signed build (Xcode run, development profile): its tokens only
    /// work on Apple's sandbox gateway. A TestFlight or App Store build carries no profile and
    /// uses production; an ad hoc profile says `production` too.
    public static func isSandbox(provisioningProfile data: Data?) -> Bool {
        guard let data,
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil)
                as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let env = entitlements["aps-environment"] as? String
        else { return false }
        return env == "development"
    }

    /// The running build: simulators always use the sandbox.
    public static var currentIsSandbox: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        return isSandbox(provisioningProfile: url.flatMap { try? Data(contentsOf: $0) })
        #endif
    }
}

/// What the service knows about this install's token (kept on the phone to avoid repeats).
public struct PushRegistration: Codable, Equatable, Sendable {
    public var token: String
    public var deviceID: String
    public var sandbox: Bool
    public var service: String
    public var at: Date

    public init(token: String, deviceID: String, sandbox: Bool, service: String, at: Date) {
        self.token = token
        self.deviceID = deviceID
        self.sandbox = sandbox
        self.service = service
        self.at = at
    }

    func sameTarget(_ o: PushRegistration) -> Bool {
        token == o.token && deviceID == o.deviceID && sandbox == o.sandbox && service == o.service
    }
}

/// The next call to the account service, decided from the current facts.
public enum PushRegistrationStep: Equatable, Sendable {
    case nothing
    /// Send this token (new, rotated, another account device, or a daily refresh).
    case register(PushRegistration)
    /// Notifications turned off while signed in: remove the token from the service.
    case unregister
    /// Signed out: the service already dropped the token with the session; forget it here.
    case forget
}

public enum PushRegistrar {
    /// A registration older than this is sent again (the service may have dropped it).
    public static let refreshAfter: TimeInterval = 24 * 3600

    /// - Parameters:
    ///   - last: what this install registered last, if anything.
    ///   - token: the APNs token iOS gave this launch, hex.
    ///   - deviceID: the account device id while signed in and approved, else nil.
    ///   - enabled: notifications allowed and "Device Notifications" on.
    public static func step(last: PushRegistration?, token: String?, deviceID: String?, sandbox: Bool,
                            service: String, enabled: Bool, now: Date = Date()) -> PushRegistrationStep {
        guard let deviceID, !deviceID.isEmpty else { return last == nil ? .nothing : .forget }
        guard enabled else { return last == nil ? .nothing : .unregister }
        guard let token, !token.isEmpty else { return .nothing }
        let want = PushRegistration(token: token, deviceID: deviceID, sandbox: sandbox, service: service, at: now)
        if let last, last.sameTarget(want), now.timeIntervalSince(last.at) < refreshAfter { return .nothing }
        return .register(want)
    }
}
