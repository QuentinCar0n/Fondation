import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import ComputerHelperCore

/// Pure parts of `System/` that run everywhere: events are built but never posted, no
/// screen is captured, no permission is asked. Kept out of `ComputerHelperSystemTests` so the
/// gated filter run on a granted Mac only holds the plan's tests.
struct SystemPureTests {
    @Test func builtEventsCarryMarker() throws {
        let point = CGPoint(x: 10, y: 20)
        var events: [CGEvent] = []
        events += EventSynth.mouseMove(to: point)
        events += EventSynth.click(at: point, button: .left, count: 2)
        events += EventSynth.click(at: point, button: .right, count: 1)
        events += EventSynth.keyPress(keyCode: 1, flags: .maskCommand)
        events += EventSynth.character("é")
        events += EventSynth.character("\n")
        events += EventSynth.scroll(at: point, dx: 0, dy: 40)
        events += EventSynth.dragSteps(from: point, to: CGPoint(x: 200, y: 20), steps: 4).flatMap { $0 }
        #expect(events.count > 10)
        for event in events {
            #expect(event.getIntegerValueField(.eventSourceUserData) == EventMarker.value)
        }
    }

    @Test func keyPressCarriesFlagsOnDownAndUp() throws {
        let events = EventSynth.keyPress(keyCode: 0, flags: [.maskCommand, .maskShift])
        #expect(events.count == 2)
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        for event in events {
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 0)
            #expect(event.flags.contains(.maskCommand) && event.flags.contains(.maskShift))
        }
    }

    @Test func doubleClickCountsClicks() {
        let events = EventSynth.click(at: .zero, button: .left, count: 2)
        let downs = events.filter { $0.type == .leftMouseDown }
        #expect(downs.map { $0.getIntegerValueField(.mouseEventClickState) } == [1, 2])
        let right = EventSynth.click(at: .zero, button: .right, count: 1)
        #expect(right.contains { $0.type == .rightMouseDown })
    }

    @Test func keySequencesAndNames() {
        #expect(KeyCombo.parse("Cmd+A", layout: nil)?.keyCode == 0)
        #expect(
            KeyCombo.parse("ctrl+option+cmd+.", layout: nil)?.flags
                == [.maskControl, .maskAlternate, .maskCommand])
        #expect(KeyCombo.parse("escape", layout: nil)?.keyCode == 53)
        #expect(KeyCombo.parse("f5", layout: nil)?.keyCode == 96)
        #expect(KeyCombo.parse("", layout: nil) == nil)
        #expect(KeyCombo.parse("cmd+", layout: nil) == nil)
        #expect(KeyCombo.parse("cmd", layout: nil) == nil)
        #expect(KeyCombo.parseSequence("cmd+a delete", layout: nil)?.count == 2)
        #expect(KeyCombo.parseSequence("cmd+a nokey", layout: nil) == nil)
        #expect(KeyCombo.parseSequence("   ", layout: nil) == nil)
    }

    /// A fake AZERTY layout: shortcuts follow the character, not the ANSI key position.
    /// C2: at most 8 steps in one `key` call.
    @Test func keySequencesAreCappedAtEightSteps() {
        #expect(KeyCombo.parseSequence("a b c d e f g h", layout: nil)?.count == 8)
        #expect(KeyCombo.parseSequence("a b c d e f g h i", layout: nil) == nil)
    }

    /// C2: before each step the active app must be the judged one (pid first), or for pointer
    /// tools a judged window owner. No expectation (Full access): no check.
    @Test func targetExpectationChecksTheActiveApp() throws {
        let args: JSONValue = .object([
            "expectPid": .int(42), "expectApp": .string("com.apple.Safari"),
            "expectApps": .array([.string("com.apple.dt.Xcode")]),
        ])
        let pointer = try #require(try TargetExpectation.parse(args, pointer: true))
        #expect(pointer.allows(pid: 42, bundleId: "com.apple.Safari"))
        #expect(pointer.allows(pid: 7, bundleId: "com.apple.dt.Xcode"))
        #expect(!pointer.allows(pid: 7, bundleId: "com.apple.Terminal"))
        // Same bundle, another process: refused when a pid was judged.
        #expect(!pointer.allows(pid: 43, bundleId: "com.apple.Safari"))
        // `type` and `key` ignore window owners.
        let keys = try #require(try TargetExpectation.parse(args, pointer: false))
        #expect(!keys.allows(pid: 7, bundleId: "com.apple.dt.Xcode"))
        // Without a pid, the bundle ID decides.
        let byApp = try #require(
            try TargetExpectation.parse(.object(["expectApp": .string("com.apple.Safari")]), pointer: false))
        #expect(byApp.allows(pid: 1, bundleId: "com.apple.Safari"))
        #expect(!byApp.allows(pid: 1, bundleId: "com.apple.Terminal"))
        #expect(try TargetExpectation.parse(.object(["x": .int(1)]), pointer: true) == nil)
        for bad: JSONValue in [
            .object(["expectPid": .string("42")]), .object(["expectApp": .int(1)]),
            .object(["expectApps": .string("com.apple.Safari")]),
            .object(["expectApps": .array([.int(1)])]),
        ] {
            #expect(throws: HelperFailure.self) { try TargetExpectation.parse(bad, pointer: true) }
        }
    }

    /// C2: the topmost window under the point, any layer; the menu bar acts on the
    /// frontmost app; no window is the desktop.
    @Test func pointOwnerIsTheTopmostWindow() {
        let windows = [
            OwnedWindow(pid: 1, ownerName: "Window Server", frame: CGRect(x: 0, y: 0, width: 1440, height: 24)),
            OwnedWindow(pid: 2, ownerName: "Panel", frame: CGRect(x: 100, y: 100, width: 50, height: 50)),
            OwnedWindow(pid: 3, ownerName: "Back", frame: CGRect(x: 0, y: 24, width: 800, height: 600)),
        ]
        #expect(PointOwner.owner(at: CGPoint(x: 120, y: 120), windows: windows) == .pid(2))
        #expect(PointOwner.owner(at: CGPoint(x: 400, y: 300), windows: windows) == .pid(3))
        #expect(PointOwner.owner(at: CGPoint(x: 10, y: 10), windows: windows) == .frontmost)
        #expect(PointOwner.owner(at: CGPoint(x: 1000, y: 700), windows: windows) == .desktop)
    }

    /// Verdict P1: the menu bar (Window Server), a status item and an open menu are the menu
    /// bar, whoever owns them; an app window above them is not.
    @Test func menuBarIsTheWindowServerOrAMenuLayer() {
        let mainMenu = Int(CGWindowLevelForKey(.mainMenuWindow))
        let status = Int(CGWindowLevelForKey(.statusWindow))
        let popUp = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let windows = [
            OwnedWindow(pid: 5, ownerName: "TextEdit", frame: CGRect(x: 0, y: 30, width: 200, height: 300), layer: popUp),
            OwnedWindow(pid: 4, ownerName: "Control Center", frame: CGRect(x: 1300, y: 0, width: 40, height: 24), layer: status),
            OwnedWindow(pid: 1, ownerName: "Window Server", frame: CGRect(x: 0, y: 0, width: 1440, height: 24), layer: mainMenu),
            OwnedWindow(pid: 6, ownerName: "Window Server", frame: CGRect(x: 600, y: 600, width: 10, height: 10)),
            OwnedWindow(pid: 3, ownerName: "TextEdit", frame: CGRect(x: 0, y: 24, width: 800, height: 600)),
        ]
        #expect(PointOwner.inMenuBar(at: CGPoint(x: 10, y: 10), windows: windows))
        #expect(PointOwner.inMenuBar(at: CGPoint(x: 1310, y: 10), windows: windows))
        #expect(PointOwner.inMenuBar(at: CGPoint(x: 50, y: 100), windows: windows))
        #expect(PointOwner.inMenuBar(at: CGPoint(x: 605, y: 605), windows: windows))
        #expect(!PointOwner.inMenuBar(at: CGPoint(x: 400, y: 300), windows: windows))
        #expect(!PointOwner.inMenuBar(at: CGPoint(x: 1000, y: 700), windows: windows))
        #expect(PointOwner.menuRoles == ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"])
    }

    /// Verdict P1: session keys are judged on the key pressed, after the layout. A Russian
    /// layout types "й" on the ANSI Q key, an AZERTY one "q" on the ANSI A key.
    @Test func sessionKeysAreRefusedAfterTheLayout() throws {
        func table(_ id: String, _ map: [CGKeyCode: (String, String, String)]) -> LayoutTable {
            LayoutTable.build(id: id) { code, modifier in
                map[code].map {
                    switch modifier {
                    case .none: $0.0
                    case .shift: $0.1
                    case .command: $0.2
                    }
                }
            }
        }
        // Worst case: cmd keeps the Cyrillic letters, so "q" is nowhere on the layout.
        let russian = table("test.russian", [12: ("й", "Й", "й"), 0: ("ф", "Ф", "ф")])
        let azerty = table("test.azerty", [12: ("a", "A", "a"), 0: ("q", "Q", "q")])
        func ends(_ keys: String, _ layout: LayoutTable?) throws -> Bool {
            let combo = try #require(KeyCombo.parse(keys, layout: layout), "\(keys)")
            return KeyCombo.endsSession(combo, layout: layout)
        }
        for keys in ["cmd+shift+й", "cmd+opt+shift+й", "ctrl+cmd+й", "CMD+Shift+Й"] {
            #expect(try ends(keys, russian), "\(keys)")
        }
        #expect(try !ends("cmd+й", russian))
        #expect(try !ends("cmd+shift+ф", russian))
        for keys in ["cmd+shift+q", "cmd+opt+shift+q", "ctrl+cmd+q", "ctrl+opt+cmd+q"] {
            #expect(try ends(keys, azerty), "\(keys)")
            #expect(try ends(keys, nil), "\(keys) on ANSI")
        }
        #expect(try !ends("cmd+q", azerty))
        #expect(try !ends("opt+shift+q", azerty))
        #expect(try !ends("cmd+shift+s", nil))
        // The power and eject keys cannot be named, so no step presses them.
        for keys in ["ctrl+cmd+power", "ctrl+opt+cmd+eject", "power", "eject"] {
            #expect(KeyCombo.parse(keys, layout: azerty) == nil, "\(keys)")
        }
    }

    /// I4: only a reported "no value" means no focus; any failed read is unknown.
    @Test func focusReadFailsClosed() {
        typealias R = AccessibilityReader
        #expect(R.classifyFocus(focusError: .noValue, role: nil, roleError: .success, subrole: nil, subroleError: .success) == .none)
        #expect(R.classifyFocus(focusError: .success, role: "AXTextField", roleError: .success, subrole: nil, subroleError: .noValue) == .role("AXTextField"))
        #expect(R.classifyFocus(focusError: .success, role: "AXTextField", roleError: .success, subrole: nil, subroleError: .attributeUnsupported) == .role("AXTextField"))
        #expect(R.classifyFocus(focusError: .success, role: "AXTextField", roleError: .success, subrole: AXTree.secureRole, subroleError: .success) == .role(AXTree.secureRole))
        for error in [AXError.cannotComplete, .failure, .apiDisabled, .attributeUnsupported] {
            #expect(R.classifyFocus(focusError: error, role: nil, roleError: .success, subrole: nil, subroleError: .success) == .unknown)
        }
        #expect(R.classifyFocus(focusError: .success, role: nil, roleError: .cannotComplete, subrole: nil, subroleError: .noValue) == .unknown)
        #expect(R.classifyFocus(focusError: .success, role: "", roleError: .success, subrole: nil, subroleError: .noValue) == .unknown)
        #expect(R.classifyFocus(focusError: .success, role: "AXTextField", roleError: .success, subrole: nil, subroleError: .cannotComplete) == .unknown)
        #expect(R.classifyFocus(focusError: .success, role: "AXTextField", roleError: .success, subrole: nil, subroleError: .success) == .unknown)
    }

    @Test func layoutTableResolvesShortcutsByCharacter() {
        // (plain, shifted, with cmd). Like Apple's French layout, cmd gives digits.
        let azerty: [CGKeyCode: (String, String, String)] = [
            12: ("a", "A", "a"), 0: ("q", "Q", "q"), 13: ("z", "Z", "z"), 6: ("w", "W", "w"),
            1: ("s", "S", "s"), 18: ("&", "1", "1"), 47: (";", ".", ";"), 83: ("1", "1", "1"),
            36: ("\r", "\r", "\r"),
        ]
        let table = LayoutTable.build(id: "test.azerty") { code, modifier in
            azerty[code].map {
                switch modifier {
                case .none: $0.0
                case .shift: $0.1
                case .command: $0.2
                }
            }
        }
        // cmd+a is the key that types "a" (12), not ANSI A (0, which types "q": cmd+Q).
        #expect(KeyCombo.parse("cmd+a", layout: table)?.keyCode == 12)
        #expect(KeyCombo.parse("cmd+q", layout: table)?.keyCode == 0)
        // Under cmd the cmd keymap wins: cmd+1 is the "&" key without shift.
        let cmdOne = KeyCombo.parse("cmd+1", layout: table)
        #expect(cmdOne?.keyCode == 18)
        #expect(cmdOne?.flags == [.maskCommand])
        // Without cmd, a digit that needs shift gets it; the keypad never wins.
        let ctrlOne = KeyCombo.parse("ctrl+1", layout: table)
        #expect(ctrlOne?.keyCode == 18)
        #expect(ctrlOne?.flags == [.maskControl, .maskShift])
        // Named keys keep their fixed codes; characters the layout lacks are refused.
        #expect(KeyCombo.parse("return", layout: table)?.keyCode == 36)
        #expect(KeyCombo.parse("cmd+x", layout: table) == nil)
        // Control characters never enter the tables.
        #expect(table.keys["\r"] == nil)
        #expect(table.commandKeys["\r"] == nil)
        #expect(table.keys["a"] == LayoutKey(keyCode: 12, shift: false))
    }

    /// R2-I1: a cached content that lacks a running never captured app's window owner cannot
    /// leave it out, so it is refetched. Owners come from every window layer.
    @Test func neverCapturedOwnerMissingFromContentForcesRefetch() {
        let guarded: Set<pid_t> = [100, 200]
        // A never captured app with no window: nothing to leave out, the cache is fine.
        #expect(!ScreenCapture.contentMissesNeverCaptured(
            neverCapturePids: guarded, windowOwners: [1, 2], contentPids: [1, 2]))
        // Its floating panel appeared after the cache was read: refetch.
        #expect(ScreenCapture.contentMissesNeverCaptured(
            neverCapturePids: guarded, windowOwners: [1, 100], contentPids: [1]))
        // The cache knows the app: it can be excluded.
        #expect(!ScreenCapture.contentMissesNeverCaptured(
            neverCapturePids: guarded, windowOwners: [1, 100, 200], contentPids: [1, 100, 200]))
        // One of two is missing.
        #expect(ScreenCapture.contentMissesNeverCaptured(
            neverCapturePids: guarded, windowOwners: [100, 200], contentPids: [100]))
        // Other unknown owners do not matter; no never captured app running, nothing to do.
        #expect(!ScreenCapture.contentMissesNeverCaptured(
            neverCapturePids: guarded, windowOwners: [7, 100], contentPids: [100]))
        #expect(!ScreenCapture.contentMissesNeverCaptured(
            neverCapturePids: [], windowOwners: [7, 8], contentPids: []))
    }

    /// R2-I2: the value is read only when the role is known and the subrole was read or is
    /// reported absent. Any failed read keeps the value out.
    @Test func valueReadFailsClosed() {
        func axError(_ code: AXError) -> AnyObject {
            var raw = code
            return AXValueCreate(.axError, &raw)!
        }
        let role = "AXTextField" as AnyObject
        let secure = AXTree.secureRole as AnyObject
        // Read normally, with or without a subrole.
        #expect(AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: role, subroleSlot: "AXSearchField" as AnyObject))
        #expect(AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: role, subroleSlot: axError(.noValue)))
        #expect(AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: role, subroleSlot: axError(.attributeUnsupported)))
        // Secure role or subrole.
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: secure, subroleSlot: axError(.noValue)))
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: role, subroleSlot: secure))
        // The batched read failed.
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .cannotComplete, roleSlot: role, subroleSlot: "AXSearchField" as AnyObject))
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .failure, roleSlot: nil, subroleSlot: nil))
        // The role was not read.
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: axError(.cannotComplete), subroleSlot: axError(.noValue)))
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: nil, subroleSlot: axError(.noValue)))
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: "" as AnyObject, subroleSlot: axError(.noValue)))
        // The subrole read failed (not "absent"), is missing, or is not a string.
        for code in [AXError.cannotComplete, .failure, .apiDisabled, .invalidUIElement] {
            #expect(!AccessibilityReader.mayReadValue(
                batchError: .success, roleSlot: role, subroleSlot: axError(code)))
        }
        #expect(!AccessibilityReader.mayReadValue(batchError: .success, roleSlot: role, subroleSlot: nil))
        #expect(!AccessibilityReader.mayReadValue(
            batchError: .success, roleSlot: role, subroleSlot: 3 as NSNumber))
    }

    /// R2-m3: an action brings a down takeover tap back at most once every 5 s.
    @Test func tapRetryIsRateLimited() {
        let last = Mutex<ContinuousClock.Instant?>(nil)
        let start = ContinuousClock.now
        let offsets: [Duration] = [.zero, .seconds(1), .milliseconds(4999), .seconds(5), .seconds(6)]
        let claimed = offsets.map { SystemBackend.claimRetry(last, now: start + $0) }
        #expect(claimed == [true, false, false, true, false])
    }

    @Test func scrollUsesLinesAndPositiveDyScrollsDown() throws {
        let events = EventSynth.scroll(at: .zero, dx: 2, dy: 3)
        let wheel = try #require(events.first { $0.type == .scrollWheel })
        #expect(wheel.getIntegerValueField(.scrollWheelEventIsContinuous) == 0)
        #expect(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -3)
        #expect(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -2)
        let huge = try #require(EventSynth.scroll(at: .zero, dx: 0, dy: 1e9).first { $0.type == .scrollWheel })
        #expect(huge.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -200)
    }

    @Test func captureGeometryMapsPixelsToPoints() throws {
        let g = CaptureGeometry(
            frame: CGRect(x: 100, y: 50, width: 1440, height: 900),
            imageSize: CGSize(width: 1280, height: 800))
        #expect(try g.screenPoint(x: 640, y: 400) == CGPoint(x: 820, y: 500))
        #expect(try g.screenPoint(x: 0, y: 0) == CGPoint(x: 100, y: 50))
        #expect(throws: HelperFailure.self) { try g.screenPoint(x: 1281, y: 10) }
        // The far edges stay on this display, not the first point of the next one.
        #expect(try g.screenPoint(x: 1280, y: 800) == CGPoint(x: 1539.5, y: 949.5))
        #expect(g.imagePoint(CGPoint(x: 820, y: 500)) == CGPoint(x: 640, y: 400))
        #expect(throws: HelperFailure.self) { try g.screenPoint(x: -1, y: 10) }
        #expect(throws: HelperFailure.self) { try g.screenPoint(x: .nan, y: 10) }

        let fallback = CaptureGeometry.display(
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), width: 1280)
        #expect(fallback.imageSize == CGSize(width: 1280, height: 831))
    }

    @Test func displayOrderPutsMainFirst() {
        #expect(ScreenCapture.orderedDisplays([5, 1, 3], main: 3) == [3, 1, 5])
        #expect(ScreenCapture.orderedDisplays([2, 1], main: 9) == [1, 2])
    }

    @Test func captureExclusionsCoverNeverCaptureAndHelper() {
        let list = NeverCapture.defaults
        #expect(
            ScreenCapture.isExcluded(
                bundleId: "com.1password.1password", pid: 10, neverCapture: list, ownPid: 1))
        #expect(
            ScreenCapture.isExcluded(
                bundleId: "COM.APPLE.KEYCHAINACCESS", pid: 10, neverCapture: list, ownPid: 1))
        // The helper's own windows (the banner) are always left out.
        #expect(ScreenCapture.isExcluded(bundleId: nil, pid: 1, neverCapture: list, ownPid: 1))
        #expect(
            !ScreenCapture.isExcluded(
                bundleId: "com.apple.TextEdit", pid: 10, neverCapture: list, ownPid: 1))
    }

    @Test func jpegAndThumbnail() throws {
        let image = try #require(solidImage(width: 1280, height: 800))
        let data = try #require(ScreenCapture.jpeg(image))
        #expect(data.prefix(2) == Data([0xFF, 0xD8]))
        let thumb = try #require(ScreenCapture.thumbnail(image))
        #expect(thumb.width == 320)
        #expect(thumb.height == 200)
    }

    @Test func effectiveRoleReportsSecureSubrole() {
        #expect(
            AccessibilityReader.effectiveRole(role: "AXTextField", subrole: "AXSecureTextField")
                == "AXSecureTextField")
        #expect(AccessibilityReader.effectiveRole(role: "AXButton", subrole: nil) == "AXButton")
        #expect(
            AccessibilityReader.effectiveRole(role: "AXSecureTextField", subrole: nil)
                == "AXSecureTextField")
        #expect(AccessibilityReader.effectiveRole(role: nil, subrole: nil) == nil)
    }

    @Test func lockStateReadsSessionDictionary() {
        #expect(LockState.isLocked(session: ["CGSSessionScreenIsLocked": true]))
        #expect(LockState.isLocked(session: ["CGSSessionScreenIsLocked": 1]))
        #expect(!LockState.isLocked(session: ["kCGSSessionOnConsoleKey": true]))
        #expect(!LockState.isLocked(session: ["CGSSessionScreenIsLocked": false]))
        // Another user on the console, or no window server session: the screen is not ours.
        #expect(LockState.isLocked(session: ["kCGSSessionOnConsoleKey": false]))
        #expect(LockState.isLocked(session: nil))
        #expect(LockState.isLocked(session: ["kCGSSessionLoginDoneKey": false]))
        #expect(
            !LockState.isLocked(session: ["kCGSSessionLoginDoneKey": true, "kCGSSessionOnConsoleKey": true]))
    }

    @Test func toolsNeedTheirPermissions() {
        #expect(Permissions.needed(for: "screenshot") == [.screenRecording])
        #expect(Permissions.needed(for: "ax_tree") == [.accessibility])
        #expect(Permissions.needed(for: "type") == [.accessibility])
        #expect(Permissions.needed(for: "app_list").isEmpty)
        #expect(Permissions.needed(for: "app_open").isEmpty)
        #expect(
            Permissions.failure(.accessibility)
                == HelperFailure(.permissionMissing, "accessibility permission missing"))
        #expect(
            Permissions.failure(.inputMonitoring)
                == HelperFailure(.permissionMissing, "input monitoring permission missing"))
    }

    private func solidImage(width: Int, height: Int) -> CGImage? {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx?.makeImage()
    }
}
