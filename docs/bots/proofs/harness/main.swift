import AppKit
import FondationKit
import SwiftUI

// Renders the Mac Today screen (real BotTodayTab.swift, BotTabBar, BotSidebarRow) with a sample
// feed into PNGs. No daemon: the store points at a closed port.

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func ms(_ h: Int, _ m: Int, dayOffset: Int = 0) -> Int64 {
    let cal = Calendar.current
    let d = cal.date(bySettingHour: h, minute: m, second: 0, of: Date().addingTimeInterval(Double(dayOffset) * 86400))!
    return Int64(d.timeIntervalSince1970 * 1000)
}
let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

let feedJSON = """
{"botId":"bot_a","generatedAt":\(nowMs),
 "proactive":{"enabled":true,"heartbeatMinutes":30,"quietNow":false,"nextCheckAt":\(nowMs + 12 * 60_000 + 20_000)},
 "needsYou":[
  {"kind":"approval","requestId":"req_1","threadId":"thr_a","title":"Send reply to Marc (Augura)?","detail":"“Thursday 14:00 works, I'll bring the updated deck.” Drafted from his mail of 09:12.","openedAt":\(ms(9, 14))},
  {"kind":"memory","id":"sug_1","text":"You prefer meetings after 10:00 and never on Friday afternoon.","reason":"you declined 3 invites like this.","createdAt":\(ms(10, 2))},
  {"kind":"loop","id":"loop_1","title":"Follow up with the landlord — Mora Dr","dueAt":\(ms(17, 0)),"status":"open","sourceRef":"mail","createdAt":\(ms(8, 0, dayOffset: -5))}
 ],
 "done":[
  {"id":"pro_2","kind":"proactive","at":\(ms(10, 42)),"title":"Ops la nuit finished the iOS build — 2 tests flaky, nothing blocking.","text":"Ops la nuit finished the iOS build — 2 tests flaky, nothing blocking.","inboxId":"inb_2","deliveredVia":"imessage"},
  {"id":"pro_1","kind":"briefing","at":\(ms(8, 0)),"title":"Morning briefing","text":"3 meetings, 1 conflict at 15:00 (SKA sync ↔ dentist). 2 mails need a reply. Package arrives today.","inboxId":"inb_1","deliveredVia":"app"}
 ],
 "quietChecks":{"count":6,"since":\(ms(8, 30))},
 "upcoming":{"nextCheckAt":\(nowMs + 12 * 60_000 + 20_000),"morningBriefingAt":\(ms(8, 0, dayOffset: 1)),"eveningBriefingAt":\(ms(18, 0)),
   "quietHours":{"enabled":true,"start":"22:00","end":"08:00"},"schedules":[],
   "loops":[{"id":"l2","title":"Renew passport","dueAt":\(ms(9, 0, dayOffset: 1)),"status":"open","createdAt":1},{"id":"l3","title":"Call the bank","dueAt":\(ms(11, 0, dayOffset: 1)),"status":"open","createdAt":1}]}
}
"""

func bot(_ id: String, _ name: String, _ avatar: String, status: String) -> Bot {
    let json = """
    {"id":"\(id)","name":"\(name)","avatar":"\(avatar)","persona":"p","engine":{"kind":"provider","providerInstanceId":"claude","model":"opus"},
     "mode":"auto","workspace":{"kind":"session"},"policy":{"allowedApps":[],"allowedFolders":[],"approvalTimeoutSecs":1800,"autoResume":true},
     "limits":{"maxTurnSecs":1800,"maxActionsPerTurn":300,"maxCostUsdPerDay":5.0},"homeThreadId":"thr_\(id)","status":"\(status)","createdAt":1,"updatedAt":1}
    """
    return try! JSONDecoder().decode(Bot.self, from: Data(json.utf8))
}

@MainActor
func makeStore() -> FondationStoreViewModel {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("today-proof", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let closed = URL(string: "http://127.0.0.1:9")!
    let auth = LocalDaemonAuth()
    auth.setProvider { LocalDaemonRegistration(baseURL: closed, dataDirectory: dir) }
    return FondationStoreViewModel(baseURL: closed, localAuth: auth)
}

struct ProofScreen: View {
    let store: FondationStoreViewModel
    let assistant: Bot
    let feed: BotTodayFeed
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Bots").font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.leading, 18).frame(height: 26)
                BotSidebarRow(item: .make(bot: assistant, homeThread: nil), active: true, proactive: true, needsYou: 3) {}
                BotSidebarRow(item: .make(bot: bot("bot_b", "Ops la nuit", "🛠️", status: "working"), homeThread: nil), active: false, proactive: true, needsYou: 0) {}
                BotSidebarRow(item: .make(bot: bot("bot_c", "Opérateur CAD", "🎛️", status: "paused"), homeThread: nil), active: false) {}
                Text("Projects").font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.leading, 18).frame(height: 26).padding(.top, 12)
                ForEach(["fondation-ultra", "augura-app", "ska-robotics"], id: \.self) { p in
                    Text(p).font(.system(size: 13.5)).foregroundStyle(FStyle.text(scheme)).padding(.leading, 18).frame(height: 30)
                }
                Spacer()
            }
            .padding(.top, 44)
            .frame(width: 236)
            .background(FStyle.sidebarOpaque(scheme))
            Rectangle().fill(FStyle.divider(scheme)).frame(width: 1)
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        BotAvatar(avatar: assistant.avatar, name: assistant.name, size: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(assistant.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
                            HStack(spacing: 6) {
                                BotStatusDot(status: assistant.status)
                                Text(assistant.status.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(assistant.status.color)
                                Text("·").foregroundStyle(FStyle.textDim(scheme))
                                Text(assistant.mode.title).font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                            }
                        }
                        Spacer()
                        ProactivePill(feed: feed)
                    }
                    .padding(.top, 6)
                    BotTabBar(tab: .constant(.today), needsYou: 3)
                }
                .padding(.horizontal, 20).padding(.top, 14)
                .overlay(alignment: .bottom) { Rectangle().fill(FStyle.divider(scheme)).frame(height: 1) }
                BotTodayTab(store: store, bot: assistant, openConversation: {}, openSettings: {})
            }
            .background(FStyle.canvas(scheme))
        }
    }
}

@MainActor
func render(dark: Bool, size: CGSize, to path: String) {
    let store = makeStore()
    let feed = try! JSONDecoder().decode(BotTodayFeed.self, from: Data(feedJSON.utf8))
    BotProactiveStore.shared.setFeed(feed)
    let view = ProofScreen(store: store, assistant: bot("bot_a", "Assistant perso", "🦉", status: "idle"), feed: feed)
        .environment(\.colorScheme, dark ? .dark : .light)
        .frame(width: size.width, height: size.height)
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.orderFrontRegardless()
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(1.2))
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    window.orderOut(nil)
    print("wrote", path)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    render(dark: false, size: CGSize(width: 1120, height: 880), to: out + "/today-mac-light.png")
    render(dark: true, size: CGSize(width: 1120, height: 880), to: out + "/today-mac-dark.png")
}
