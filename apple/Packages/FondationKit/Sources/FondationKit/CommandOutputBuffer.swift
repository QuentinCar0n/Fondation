import Foundation

/// Bounded, coalescing buffer behind `FondationStoreViewModel.commandOutputs`.
///
/// The daemon pushes command output in chunks, to every client, for every thread. Appending each
/// chunk to the observed dictionary grew it without limit and invalidated every view reading it
/// once per chunk. This type holds what arrived since the last flush, and `flush(into:)`
/// publishes it in one write:
/// - each command keeps only the tail of its output (`maxBytes`, cut on a line boundary when
///   one is close);
/// - only the `maxCommands` most recently written commands are kept;
/// - bytes are decoded incrementally: a UTF-8 sequence split across two chunks waits for its
///   end instead of making the chunk undecodable.
///
/// Pure value type, no clock and no actor: the store owns one on the main actor.
struct CommandOutputBuffer {
    /// Tail kept per command.
    static let maxBytesPerCommand = 256 * 1024
    /// Commands whose output is kept, least recently written evicted first.
    static let maxRetainedCommands = 128
    /// Buffered chunks reach the observed property at most this often (about 10 Hz).
    static let flushInterval: Duration = .milliseconds(100)

    let maxBytes: Int
    let maxCommands: Int

    /// Decoded text not yet published, per command.
    private var pending: [String: String] = [:]
    /// Trailing bytes of an unfinished UTF-8 sequence, per command (at most 3).
    private var partial: [String: [UInt8]] = [:]
    /// Commands whose published text is replaced by `pending`, not extended.
    private var replacing: Set<String> = []
    /// Order of the last write, for every command retained.
    private var lastUse: [String: UInt64] = [:]
    private var clock: UInt64 = 0
    /// Bytes the daemon had after the last chunk or copy received, per command (`seq` of a chunk).
    private var received: [String: Int] = [:]
    /// Chunks that arrived while a full copy was on its way: the copy may be older than they are.
    private var duringFetch: [String: [(seq: Int, bytes: [UInt8])]] = [:]
    /// Commands whose text lost its beginning to `maxBytes`.
    private(set) var cut: Set<String> = []

    /// The daemon keeps the last 1 MiB of a command: past it, `seq` no longer grows.
    static let daemonBytes = 1024 * 1024

    init(maxBytes: Int = CommandOutputBuffer.maxBytesPerCommand,
         maxCommands: Int = CommandOutputBuffer.maxRetainedCommands) {
        self.maxBytes = max(1, maxBytes)
        self.maxCommands = max(1, maxCommands)
    }

    /// Something waits for `flush(into:)`.
    var hasPending: Bool { !pending.isEmpty || !replacing.isEmpty }

    /// Adds a chunk that ends at `seq` bytes of output. False when bytes before it never came (a cut
    /// connection, a full queue): the output has a hole and must be loaded again.
    mutating func append(_ bytes: [UInt8], to commandId: String, seq: Int) -> Bool {
        if duringFetch[commandId] != nil { duringFetch[commandId]?.append((seq, bytes)) }
        guard seq < Self.daemonBytes else {
            append(bytes, to: commandId)
            return true
        }
        let before = received[commandId] ?? 0
        // Already in the copy that was loaded.
        guard seq > before else { return true }
        append(Array(bytes.suffix(seq - before)), to: commandId)
        received[commandId] = seq
        return seq - before <= bytes.count
    }

    /// A full copy is asked for: what arrives meanwhile is kept, then added to it.
    mutating func beginFetch(_ commandId: String) { duringFetch[commandId] = [] }

    /// No copy came: the chunks are already in the text.
    mutating func cancelFetch(_ commandId: String) { duringFetch[commandId] = nil }

    /// The copy the daemon made at `bytes` bytes of output, then the chunks that came after it.
    mutating func set(_ text: String, bytes: Int, for commandId: String) {
        let late = duringFetch.removeValue(forKey: commandId) ?? []
        set(text, for: commandId)
        received[commandId] = bytes
        if bytes >= Self.daemonBytes { cut.insert(commandId) }
        guard bytes < Self.daemonBytes else { return }
        for chunk in late { _ = append(chunk.bytes, to: commandId, seq: chunk.seq) }
    }

    /// Adds a chunk of raw output. Invalid bytes become U+FFFD; nothing is dropped.
    mutating func append(_ bytes: [UInt8], to commandId: String) {
        touch(commandId)
        var all = partial.removeValue(forKey: commandId) ?? []
        all.append(contentsOf: bytes)
        let complete = all.count - Self.incompleteSuffixLength(all)
        if complete < all.count { partial[commandId] = Array(all[complete...]) }
        guard complete > 0 else { return }
        add(String(decoding: all[..<complete], as: UTF8.self), to: commandId)
    }

    /// The command ended: bytes still waiting for the rest of a character will never get it.
    mutating func finish(_ commandId: String) {
        guard let rest = partial.removeValue(forKey: commandId), !rest.isEmpty else { return }
        add(String(decoding: rest, as: UTF8.self), to: commandId)
    }

    /// Replaces the command's output (a full copy fetched from the daemon).
    mutating func set(_ text: String, for commandId: String) {
        touch(commandId)
        partial[commandId] = nil
        if text.utf8.count > maxBytes { cut.insert(commandId) } else { cut.remove(commandId) }
        pending[commandId] = Self.tail(text, maxBytes: maxBytes)
        replacing.insert(commandId)
    }

    /// Forgets everything (the store moved to another daemon).
    mutating func removeAll() {
        pending = [:]
        partial = [:]
        replacing = []
        lastUse = [:]
        received = [:]
        duringFetch = [:]
        cut = []
    }

    /// Publishes what is pending into `outputs` and evicts the least recently written commands
    /// past `maxCommands`. Returns whether `outputs` changed.
    mutating func flush(into outputs: inout [String: String]) -> Bool {
        var changed = false
        for (id, text) in pending {
            let base = replacing.contains(id) ? "" : (outputs[id] ?? "")
            let whole = base + text
            if whole.utf8.count > maxBytes { cut.insert(id) }
            let next = Self.tail(whole, maxBytes: maxBytes)
            if outputs[id] != next {
                outputs[id] = next
                changed = true
            }
        }
        pending = [:]
        replacing = []
        while lastUse.count > maxCommands, let oldest = lastUse.min(by: { $0.value < $1.value })?.key {
            lastUse[oldest] = nil
            partial[oldest] = nil
            received[oldest] = nil
            duringFetch[oldest] = nil
            cut.remove(oldest)
            if outputs.removeValue(forKey: oldest) != nil { changed = true }
        }
        return changed
    }

    private mutating func touch(_ commandId: String) {
        clock += 1
        lastUse[commandId] = clock
    }

    private mutating func add(_ text: String, to commandId: String) {
        var all = pending[commandId] ?? ""
        all += text
        // More than the cap arrived between two flushes: what is published is already out of
        // the tail, and trimming only past twice the cap keeps appends cheap.
        if all.utf8.count > 2 * maxBytes {
            all = Self.tail(all, maxBytes: maxBytes)
            cut.insert(commandId)
            replacing.insert(commandId)
        }
        pending[commandId] = all
    }

    /// Length of the unfinished UTF-8 sequence at the end of `bytes` (0 to 3).
    static func incompleteSuffixLength(_ bytes: [UInt8]) -> Int {
        var back = 1
        while back <= 4, back <= bytes.count {
            let byte = bytes[bytes.count - back]
            if byte & 0xC0 == 0x80 {
                back += 1
                continue
            }
            let needed = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return back < needed ? back : 0
        }
        return 0
    }

    /// The last `maxBytes` bytes of `text` at most, starting on a line when a line break is
    /// close to the cut, and never inside a character.
    static func tail(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var start = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
        if utf8[utf8.index(before: start)] == 0x0A { return String(text[start...]) }
        if let lineBreak = utf8[start...].prefix(max(1, maxBytes / 4)).firstIndex(of: 0x0A) {
            let next = utf8.index(after: lineBreak)
            if next < utf8.endIndex { return String(text[next...]) }
        }
        while start < utf8.endIndex, utf8[start] & 0xC0 == 0x80 { start = utf8.index(after: start) }
        return String(text[start...])
    }
}
