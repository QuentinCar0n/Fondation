import Foundation
import VitalsScreen

// The program of the Vitals extension. stdin and stdout carry the JSON-RPC link with the daemon and
// nothing else; `--once` prints the screen after a few seconds of measures (development).

/// A closed pipe must end the program through the read loop, not through a signal.
signal(SIGPIPE, SIG_IGN)

let monitor = Monitor()
let server = Server { MainActor.assumeIsolated { VitalsScreen.build(monitor.readings()) } }

if CommandLine.arguments.contains("--once") {
    monitor.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
        MainActor.assumeIsolated { print(VitalsScreen.build(monitor.readings()).line) }
        exit(0)
    }
} else {
    monitor.start()
    Thread.detachNewThread {
        while let line = readLine() {
            let (reply, stop) = DispatchQueue.main.sync { MainActor.assumeIsolated { server.answer(line) } }
            if let reply {
                do { try FileHandle.standardOutput.write(contentsOf: Data((reply + "\n").utf8)) } catch { exit(0) }
            }
            if stop { break }
        }
        // End of stdin: the daemon is gone. Never outlive it.
        exit(0)
    }
}
dispatchMain()
