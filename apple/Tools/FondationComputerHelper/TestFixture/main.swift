// AppKit test app for the gated system tests (`ComputerHelperSystemTests`). One window titled
// "Fixture": button `fixture.button` ("Press me"), text field `fixture.text`, password field
// `fixture.password` (`NSSecureTextField`, filled from `--secret`), list `fixture.list` with 3
// rows. Every event it receives is written on stdout, one per line: `ready` once shown,
// `pressed`, `text=<len>` when the text field's length changes, `selectAll` on cmd+a. The
// password field's value is never printed. The window background is the key colour
// #FF00FF.
import AppKit

func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

@MainActor
final class FixtureDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate
{
    private var window: NSWindow?
    private let field = NSTextField(string: "")
    private let password = NSSecureTextField(string: "")
    private let rows = ["Row 1", "Row 2", "Row 3"]
    private var lastLength = 0
    private var timer: Timer?
    private var keyMonitor: Any?
    private let secret: String

    init(secret: String) {
        self.secret = secret
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 420, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Fixture"
        // Key colour #FF00FF: the never-capture test checks it is absent from a filtered
        // capture and present in an unfiltered one.
        window.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)

        let button = NSButton(title: "Press me", target: self, action: #selector(pressed))
        button.identifier = NSUserInterfaceItemIdentifier("fixture.button")
        button.setAccessibilityIdentifier("fixture.button")
        button.frame = NSRect(x: 20, y: 250, width: 120, height: 30)

        field.identifier = NSUserInterfaceItemIdentifier("fixture.text")
        field.setAccessibilityIdentifier("fixture.text")
        field.frame = NSRect(x: 20, y: 210, width: 380, height: 24)
        field.delegate = self

        password.identifier = NSUserInterfaceItemIdentifier("fixture.password")
        password.setAccessibilityIdentifier("fixture.password")
        password.frame = NSRect(x: 20, y: 175, width: 380, height: 24)
        password.stringValue = secret

        let table = NSTableView()
        table.identifier = NSUserInterfaceItemIdentifier("fixture.list")
        table.setAccessibilityIdentifier("fixture.list")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.title = "Rows"
        column.width = 360
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView(frame: NSRect(x: 20, y: 20, width: 380, height: 140))
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        for view in [button, field, password, scroll] as [NSView] {
            window.contentView?.addSubview(view)
        }
        self.window = window
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        NSApp.activate()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
                emit("selectAll")
            }
            return event
        }
        // Also catches values set through accessibility, which send no delegate message.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportLength() }
        }
        emit("ready")
    }

    @objc func pressed() {
        emit("pressed")
    }

    func controlTextDidChange(_ obj: Notification) {
        reportLength()
    }

    private func reportLength() {
        let length = field.stringValue.count
        if length != lastLength {
            lastLength = length
            emit("text=\(length)")
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int)
        -> NSView?
    {
        NSTextField(labelWithString: rows[row])
    }
}

MainActor.assumeIsolated {
    let args = CommandLine.arguments
    var secret = "fixture-secret"
    if let i = args.firstIndex(of: "--secret"), i + 1 < args.count { secret = args[i + 1] }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = FixtureDelegate(secret: secret)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
