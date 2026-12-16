import Foundation
import Testing
@testable import FondationKit

@Suite("Push registration")
struct PushRegistrationTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let service = "https://account.example"

    func reg(_ token: String = "ab01", device: String = "dev_1", sandbox: Bool = true, at: Date? = nil) -> PushRegistration {
        PushRegistration(token: token, deviceID: device, sandbox: sandbox, service: service, at: at ?? t0)
    }

    @Test func tokenIsLowercaseHex() {
        #expect(PushToken.hex(Data([0x00, 0xAB, 0x0F, 0xFF])) == "00ab0fff")
        #expect(PushToken.hex(Data()) == "")
    }

    @Test func firstTokenRegisters() {
        let s = PushRegistrar.step(last: nil, token: "ab01", deviceID: "dev_1", sandbox: true, service: service, enabled: true, now: t0)
        #expect(s == .register(reg()))
    }

    @Test func sameTokenIsNotSentAgainUntilTheDailyRefresh() {
        let last = reg()
        #expect(PushRegistrar.step(last: last, token: "ab01", deviceID: "dev_1", sandbox: true, service: service,
                                   enabled: true, now: t0.addingTimeInterval(3600)) == .nothing)
        let later = t0.addingTimeInterval(PushRegistrar.refreshAfter + 1)
        #expect(PushRegistrar.step(last: last, token: "ab01", deviceID: "dev_1", sandbox: true, service: service,
                                   enabled: true, now: later) == .register(reg(at: later)))
    }

    @Test func rotationAnotherDeviceOrGatewayRegistersAgain() {
        let last = reg()
        #expect(PushRegistrar.step(last: last, token: "cd02", deviceID: "dev_1", sandbox: true, service: service, enabled: true, now: t0)
            == .register(reg("cd02")))
        #expect(PushRegistrar.step(last: last, token: "ab01", deviceID: "dev_2", sandbox: true, service: service, enabled: true, now: t0)
            == .register(reg(device: "dev_2")))
        #expect(PushRegistrar.step(last: last, token: "ab01", deviceID: "dev_1", sandbox: false, service: service, enabled: true, now: t0)
            == .register(reg(sandbox: false)))
    }

    @Test func turningNotificationsOffUnregisters() {
        #expect(PushRegistrar.step(last: reg(), token: "ab01", deviceID: "dev_1", sandbox: true, service: service, enabled: false, now: t0)
            == .unregister)
        #expect(PushRegistrar.step(last: nil, token: "ab01", deviceID: "dev_1", sandbox: true, service: service, enabled: false, now: t0)
            == .nothing)
    }

    @Test func signOutForgetsWithoutACall() {
        #expect(PushRegistrar.step(last: reg(), token: "ab01", deviceID: nil, sandbox: true, service: service, enabled: true, now: t0)
            == .forget)
        #expect(PushRegistrar.step(last: nil, token: "ab01", deviceID: nil, sandbox: true, service: service, enabled: true, now: t0)
            == .nothing)
    }

    @Test func noTokenYetWaits() {
        #expect(PushRegistrar.step(last: nil, token: nil, deviceID: "dev_1", sandbox: true, service: service, enabled: true, now: t0)
            == .nothing)
    }

    func profile(_ env: String?) -> Data {
        var ent = ""
        if let env { ent = "<key>aps-environment</key><string>\(env)</string>" }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Name</key><string>Fondation</string>
        <key>Entitlements</key><dict>\(ent)</dict></dict></plist>
        """
        // The profile is a signed CMS envelope around the plist.
        return Data([0x30, 0x80, 0x06, 0x09]) + Data(plist.utf8) + Data([0x00, 0x00, 0xA0])
    }

    @Test func apsEnvironmentFromTheProvisioningProfile() {
        #expect(APSEnvironment.isSandbox(provisioningProfile: profile("development")))
        #expect(!APSEnvironment.isSandbox(provisioningProfile: profile("production")))
        #expect(!APSEnvironment.isSandbox(provisioningProfile: profile(nil)))
        // No profile: an App Store or TestFlight build, production.
        #expect(!APSEnvironment.isSandbox(provisioningProfile: nil))
        #expect(!APSEnvironment.isSandbox(provisioningProfile: Data("garbage".utf8)))
    }

    @Test func presenceSnapshotReadsRemotePush() throws {
        let with = #"{"now_ms":1,"stale_ms":75000,"devices":[],"reads":{},"remote_push":true}"#
        let without = #"{"now_ms":1,"stale_ms":75000,"devices":[],"reads":{}}"#
        #expect(try JSONDecoder().decode(NoticePresenceSnapshot.self, from: Data(with.utf8)).remotePush)
        #expect(try !JSONDecoder().decode(NoticePresenceSnapshot.self, from: Data(without.utf8)).remotePush)
    }

    @Test func remoteCategoriesLeaveTheBackgroundAlertToThePush() {
        var e = NoticeEngine()
        var p = NoticePreferences.default
        p.remoteCategories = [.turnFinished]
        let away = NoticeContext(appActive: false)
        let d = e.submit(NoticeDraft(key: NoticeKeys.finished("t1"), occurrence: "completed:r1", category: .turnFinished,
                                     title: "Fix login", body: "Finished", threadId: "t1"),
                         preferences: p, context: away, now: t0)
        #expect(d.reason == .remotePush)
        #expect(!d.surfaces.contains(.system) && !d.surfaces.contains(.sound))
        #expect(d.surfaces.contains(.history) && d.surfaces.contains(.badge))
        // Categories the machine does not push still alert locally.
        let pr = e.submit(NoticeDraft(key: "pr:repo#1", occurrence: "ci", category: .pullRequest, title: "PR", body: "CI failed"),
                          preferences: p, context: away, now: t0)
        #expect(pr.surfaces.contains(.system))
        // In front, the in-app banner still speaks.
        var e2 = NoticeEngine()
        let here = e2.submit(NoticeDraft(key: NoticeKeys.finished("t2"), occurrence: "completed:r2", category: .turnFinished,
                                         title: "x", body: "Finished", threadId: "t2"),
                             preferences: p, context: NoticeContext(appActive: true), now: t0)
        #expect(here.surfaces.contains(.banner))
    }
}
