import ActivityKit
import FondationKit
import FondationWidgetCore
import UIKit

// Background dictation (#19): what must work with no screen on display.
// - Live Activity buttons on a cold launch: iOS starts the process for the intent, without a scene, so
//   the bridge is set in `application(_:didFinishLaunchingWithOptions:)`, never in a SwiftUI task.
// - Orphan Live Activities (the process was killed mid-take) end as "Saved" at launch.
// - After Stop the app may be in another app: a background task keeps it running until the text is final.
// - `fondation://dictation` (tap on the Live Activity) opens the draft being dictated, or Saved dictations.

@MainActor
enum MSDictationLaunch {
    private static var installed = false
    /// Saved dictations sheet requested by the Live Activity link.
    static let openReview = Notification.Name("fondation.dictation.review")

    /// Called once, from the app delegate, before any scene.
    static func install() {
        guard !installed else { return }
        installed = true
        FondationDictationBridge.handler = { handle($0) }
        FondationDictationBridge.resume = {
            let session = MobileDictation.shared.session
            guard session.phase == .recording else { return nil }
            return await session.resumeAndWait()
        }
        // A fresh process has no take recording: one left `recording` on disk was cut by a kill.
        MSDictationLive.shared.journal.sealInterrupted()
        endOrphanActivities()
        #if DEBUG
        demoActivity()
        #endif
    }

    #if DEBUG
    /// Simulator proof of the Live Activity with no microphone:
    /// `FONDATION_DICTATION_DEMO=starting|recording|paused|stopped|killed` shows a dictation Live Activity this
    /// process does not drive (the next launch ends it as an orphan). `killed`: a recording with no more news.
    private static func demoActivity() {
        let d = UserDefaults.standard
        guard let demo = d.string(forKey: "FONDATION_DICTATION_DEMO") ?? ProcessInfo.processInfo.environment["FONDATION_DICTATION_DEMO"] else { return }
        let killed = demo == "killed"
        let status = killed ? "recording" : demo
        let start = Date().addingTimeInterval(-623) // 10:23, a wide clock
        let message = ["paused": "Paused by a call or another app", "stopped": "Microphone stopped sending audio"][status]
        let state = FondationDictationAttributes.ContentState(status: status, startedAt: start, level: 0.6, message: message,
                                                             pausedAt: status == "paused" ? Date() : nil)
        let stale = killed ? FondationDictationFreshness.staleDate(status, pausedAt: nil, maxPause: 0, now: .now) : nil
        _ = try? Activity.request(attributes: FondationDictationAttributes(label: "Bug bash on Settings"),
                                  content: ActivityContent(state: state, staleDate: stale))
    }
    #endif

    /// False: no take here and no Live Activity left by a kill, so there was nothing to act on.
    private static func handle(_ action: FondationDictationAction) -> Bool {
        let d = MobileDictation.shared
        guard d.session.phase != .idle else {
            // No take in this process (cold launch after a kill, or the take already ended): its audio is in
            // the journal. Stop seals it, then the activity says so instead of showing a running clock.
            let orphan = Activity<FondationDictationAttributes>.activities.contains { !FondationDictationText.isFinal($0.content.state.status) }
            MSDictationLive.shared.journal.sealInterrupted()
            endOrphanActivities()
            return orphan
        }
        switch action {
        case .stop:
            MSDictationLive.shared.holdWhileFinishing() // also while the microphone gets ready: this end was asked
            MSGlobalVoice.shared.stop() // the recording row of its composer goes at once (#18)
        case .pause: d.pause()
        case .resume: d.resume()
        }
        return true
    }

    /// Ends every dictation Live Activity this process does not drive.
    static func endOrphanActivities() {
        guard MobileDictation.shared.session.phase == .idle else { return }
        for a in Activity<FondationDictationAttributes>.activities {
            let old = a.content.state
            // One that already says why its take stopped keeps that text, even when its process never ended it.
            let stopped = old.status == "stopped"
            guard stopped ? a.activityState != .ended : !FondationDictationText.isFinal(old.status) else { continue }
            let final = stopped ? old : FondationDictationAttributes.ContentState(status: "saved", startedAt: old.startedAt,
                                                                                 message: FondationDictationText.onOpen)
            let empty = old.status == "starting" // the microphone gave nothing yet: nothing was saved
            let id = a.id
            Task.detached {
                let activity = Activity<FondationDictationAttributes>.activities.first { $0.id == id }
                await activity?.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: empty ? .immediate : .after(.now.addingTimeInterval(30)))
            }
        }
    }

    /// `fondation://dictation`: the draft of the take in progress, or of the one the activity says has stopped,
    /// else Saved dictations when some wait.
    static func open(_ url: URL) {
        let d = MobileDictation.shared
        if d.session.phase != .idle || MSDictationLive.shared.endReason != nil, let key = MSGlobalVoice.shared.ownerKey {
            openDraft(key)
            return
        }
        MSDictationLive.shared.refreshSaved()
        if !MSDictationLive.shared.saved.isEmpty { NotificationCenter.default.post(name: openReview, object: nil) }
    }

    /// A thread id opens the thread; `draft:<project>` is the new chat of the Chats tab.
    static func openDraft(_ key: String) {
        if key.hasPrefix("draft:") {
            NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "dictationDraft")
        } else {
            NotificationCenter.default.post(name: .mobileB2PushThread, object: key)
        }
    }
}

/// `UIApplication` background task held while a take finishes or a saved take is transcribed: the
/// process keeps running after Stop from the Live Activity while another app is in front.
@MainActor
final class MSBackgroundHold {
    private var task: UIBackgroundTaskIdentifier = .invalid
    private let name: String
    /// Called when iOS takes the time back before `end()` (the audio stays in the journal).
    var onExpire: (() -> Void)?

    init(_ name: String) { self.name = name }

    var isHeld: Bool { task != .invalid }

    func begin() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                self?.onExpire?()
                self?.end()
            }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
