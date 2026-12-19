import Foundation

/// The folder shared read-only with a bot's VM (`<vm dir>/share`, mounted in the guest under
/// `/Volumes/My Shared Files`), refreshed at each start:
/// - `Fondation/FondationComputerHelper.app`: a `ditto` copy of the running helper app;
/// - `Fondation/guest.json`: `{"port":7100,"vmId":"<id>"}`, the guest marker (`GuestMode`);
/// - `Fondation/Install Fondation Guest.command` (mode 755): the user runs it once in the VM;
///   it installs the helper in `/Applications`, writes the marker and opens the helper in
///   `guest-setup` mode (the permission checklist).
public enum GuestInstallKit {
    public static let folderName = "Fondation"
    public static let appName = "FondationComputerHelper.app"
    public static let markerName = "guest.json"
    public static let commandName = "Install Fondation Guest.command"

    /// Exact content of the install script.
    public static let command = """
        #!/bin/bash
        # Installs the Fondation guest helper in this virtual machine. Run it once from My Shared Files.
        set -euo pipefail
        SRC="$(cd "$(dirname "$0")" && pwd)"
        ditto "$SRC/FondationComputerHelper.app" /Applications/FondationComputerHelper.app
        mkdir -p "$HOME/Library/Application Support/FondationGuest"
        cp "$SRC/guest.json" "$HOME/Library/Application Support/FondationGuest/guest.json"
        open /Applications/FondationComputerHelper.app --args guest-setup

        """

    /// What `guest.json` holds.
    public struct Marker: Codable, Equatable, Sendable {
        public var vmId: String
        public var port: UInt32
    }

    /// Writes the kit into `<dir>/share/Fondation` and returns `<dir>/share`. `helperApp` must be
    /// an `.app` bundle (a bare `swift build` binary is refused: its folder is the whole build
    /// directory). The previous copy of the app is replaced, never merged.
    public static func prepareShare(vmId: String, dir: URL, helperApp: URL) throws -> URL {
        guard helperApp.pathExtension == "app" else {
            throw VMError.failed("The computer helper is not an app bundle; the guest kit needs one.")
        }
        let fm = FileManager.default
        let share = dir.appendingPathComponent("share", isDirectory: true)
        let kit = share.appendingPathComponent(folderName, isDirectory: true)
        try fm.createDirectory(at: kit, withIntermediateDirectories: true)

        // New copy next to the old one, then swapped in: a failed copy keeps the old one.
        let app = kit.appendingPathComponent(appName, isDirectory: true)
        let staging = kit.appendingPathComponent(".\(appName).partial", isDirectory: true)
        try? fm.removeItem(at: staging)
        try ditto(helperApp, staging)
        if fm.fileExists(atPath: app.path) { try fm.removeItem(at: app) }
        try fm.moveItem(at: staging, to: app)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Marker(vmId: vmId, port: GuestProtocol.port))
            .write(to: kit.appendingPathComponent(markerName), options: .atomic)

        let script = kit.appendingPathComponent(commandName)
        try Data(command.utf8).write(to: script, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return share
    }

    /// `/usr/bin/ditto src dst` (keeps the bundle's symlinks, extended attributes and code
    /// signature as they are).
    private static func ditto(_ src: URL, _ dst: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [src.path, dst.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VMError.failed("Copying the helper into the shared folder failed (ditto \(process.terminationStatus)).")
        }
    }
}
