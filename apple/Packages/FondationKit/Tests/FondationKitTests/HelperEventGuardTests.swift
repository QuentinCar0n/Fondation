#if os(macOS)
import AppKit
import CoreGraphics
import Testing
@testable import FondationKit

/// Card buttons of the Mac app ignore the clicks and keys Fondation Computer Helper posts:
/// the helper writes "FOND" into `eventSourceUserData` of each of its events (`EventMarker`).
@MainActor
struct HelperEventGuardTests {
    @Test func markerMatchesTheHelper() {
        // apple/Tools/FondationComputerHelper/Sources/ComputerHelperCore/EventMarker.swift
        #expect(HelperEventGuard.marker == 0x464F_4E44)
        #expect(HelperEventGuard.isHelper(userData: 0x464F_4E44))
        #expect(!HelperEventGuard.isHelper(userData: 0))
        #expect(!HelperEventGuard.isHelper(userData: nil))
    }

    /// Remote desktop input ("FDSK", `DesktopInputMarker` in the helper) is refused too: a viewer
    /// must not answer an approval or a consent.
    @Test func remoteDesktopMarkerIsRefused() throws {
        #expect(HelperEventGuard.remoteDesktopMarker == 0x4644_534B)
        #expect(HelperEventGuard.isHelper(userData: 0x4644_534B))
        let remote = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                          mouseCursorPosition: .zero, mouseButton: .left))
        remote.setIntegerValueField(.eventSourceUserData, value: 0x4644_534B)
        #expect(HelperEventGuard.shouldIgnore(current: NSEvent(cgEvent: remote)))
    }

    @Test func readsTheMarkerFromAnEvent() throws {
        let marked = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                          mouseCursorPosition: .zero, mouseButton: .left))
        marked.setIntegerValueField(.eventSourceUserData, value: 0x464F_4E44)
        let user = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                        mouseCursorPosition: .zero, mouseButton: .left))
        #expect(HelperEventGuard.isHelper(NSEvent(cgEvent: marked)))
        #expect(!HelperEventGuard.isHelper(NSEvent(cgEvent: user)))
        #expect(!HelperEventGuard.isHelper(nil))
    }

    /// The last mouse or key event decides when the action runs after its event was handled.
    @Test func remembersTheLastInputEvent() throws {
        let marked = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        marked.setIntegerValueField(.eventSourceUserData, value: 0x464F_4E44)
        HelperEventGuard.record(try #require(NSEvent(cgEvent: marked)))
        #expect(HelperEventGuard.shouldIgnore(current: nil))
        let user = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        HelperEventGuard.record(try #require(NSEvent(cgEvent: user)))
        #expect(!HelperEventGuard.shouldIgnore(current: nil))
        // The event being handled wins over the remembered one.
        #expect(HelperEventGuard.shouldIgnore(current: NSEvent(cgEvent: marked)))
    }
}
#endif
