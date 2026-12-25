import Foundation
import SwiftUI

// Approval codes: 13 characters a person compares on two screens before a device or a machine
// joins the account. An app computes the code from the keys it received, and signs those keys.
// Layout and shared vectors: services/account/internal/certs.

/// The written form of an approval code, "XXXX-XXXX-XXXX-X".
public enum ApprovalCode {
    public static let placeholder = "XXXX-XXXX-XXXX-X"
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    static let length = 13

    public static let olderMachine = "This machine runs an older version of Fondation. Update it, then run `fondationd connect link` again."
    public static let enterCode = "Enter the 13-character code shown by `fondationd connect link`."
    public static let waitingHint = "If the other device shows a shorter code, update it to the latest version of Fondation."
    public static let machineHint = "Add it only if the computer shows this code. A shorter code means it needs an update."
    static let deviceChanged = "This device's code changed. Compare the new code, then approve again."
    static let machineChanged = "This machine's code changed. Compare the new code, then add it again."
    static let wrongMachine = "This machine's keys do not match the code. Do not link it."

    /// What a person typed: lower case, spaces and dashes are fine.
    public enum Typed: Equatable, Sendable {
        case code(String)
        /// The 8-character form of an older machine.
        case short
        case incomplete
    }

    public static func typed(_ raw: String) -> Typed {
        let chars = raw.uppercased().filter { c in
            !c.isWhitespace && !c.unicodeScalars.allSatisfy { $0.properties.generalCategory == .dashPunctuation }
        }
        guard chars.allSatisfy({ alphabet.contains($0) }) else { return .incomplete }
        switch chars.count {
        case length: return .code(grouped(Array(chars)))
        case 8: return .short
        default: return .incomplete
        }
    }

    /// `raw` when it is exactly a printed 13-character code, else nil.
    public static func printed(_ raw: Any?) -> String? {
        guard let s = raw as? String, typed(s) == .code(s) else { return nil }
        return s
    }

    /// First `count` groups of 5 bits of `hash`, Crockford base32, a dash every 4 characters.
    static func text(hash: Data, count: Int) -> String {
        let bytes = Array(hash)
        return grouped((0..<count).map { i in
            let bit = i * 5
            let word = UInt16(bytes[bit / 8]) << 8 | UInt16(bytes[bit / 8 + 1])
            return alphabet[Int(word >> UInt16(11 - bit % 8)) & 31]
        })
    }

    static func grouped(_ chars: [Character]) -> String {
        stride(from: 0, to: chars.count, by: 4).map { String(chars[$0..<min($0 + 4, chars.count)]) }.joined(separator: "-")
    }

    /// For VoiceOver: "783A-MRRV-TGP8-1" becomes "7 8 3 A, M R R V, T G P 8, 1".
    public static func spoken(_ code: String) -> String {
        code.split(separator: "-").map { $0.map(String.init).joined(separator: " ") }.joined(separator: ", ")
    }

    /// The same for the codes inside a sentence.
    public static func spoken(in sentence: String) -> String {
        sentence.replacing(#/\b[0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]\b/#) { spoken(String($0.output)) }
    }
}

/// The keys of a device or machine that asks to join. Its code is always computed here.
public struct ApprovalCandidate: Equatable, Sendable {
    public let id: String
    public let noise: Data
    public let sign: Data

    public var code: String { AccountCerts.approvalCode(signPub: sign, noisePub: noise) }

    /// Why a request has no code to compare.
    public enum Problem: Error, Equatable, Sendable {
        case missingKeys, otherKeys

        public var text: String {
            switch self {
            case .missingKeys: "This device didn't send the keys needed to verify its code. Update both devices, then try again."
            case .otherKeys: "This device's code doesn't match its keys. Don't approve it. If you didn't start this, deny it."
            }
        }
    }

    static func check(id: String, noisePub: String, signPub: String, derivedID: (Data) -> String) -> Result<ApprovalCandidate, Problem> {
        guard let noise = AccountB64.decode(noisePub), noise.count == 32,
              let sign = AccountB64.decode(signPub), sign.count == 32 else { return .failure(.missingKeys) }
        guard derivedID(sign) == id else { return .failure(.otherKeys) }
        return .success(ApprovalCandidate(id: id, noise: noise, sign: sign))
    }
}

extension Result where Success == ApprovalCandidate, Failure == ApprovalCandidate.Problem {
    var code: String? { try? get().code }
    var problem: ApprovalCandidate.Problem? { if case .failure(let p) = self { p } else { nil } }
}

public extension AccountDeviceRecord {
    var candidate: Result<ApprovalCandidate, ApprovalCandidate.Problem> {
        ApprovalCandidate.check(id: id, noisePub: noisePub, signPub: signPub) { AccountCerts.deviceID(signPub: $0) }
    }
    /// The code to compare with the device's screen, nil when `approvalProblem` says why.
    var approvalCode: String? { candidate.code }
    var approvalProblem: String? { candidate.problem?.text }
    /// The notice that asks about this device with these keys: other keys are another request.
    var approvalNoticeID: String { AppNoticeID.accountDevice(id, code: approvalCode ?? "") }
}

public extension AccountHostRecord {
    var candidate: Result<ApprovalCandidate, ApprovalCandidate.Problem> {
        ApprovalCandidate.check(id: id, noisePub: noisePub, signPub: signPub) { AccountCerts.hostID(signPub: $0) }
    }
    var approvalCode: String? { candidate.code }
    var approvalProblem: String? { candidate.problem?.text }
}

/// Which keys each request had when this app first listed it.
struct ApprovalMemory: Sendable {
    private var seen: [String: ApprovalCandidate] = [:]

    mutating func note(_ c: Result<ApprovalCandidate, ApprovalCandidate.Problem>) {
        if case .success(let k) = c, seen[k.id] == nil { seen[k.id] = k }
    }

    enum Decision: Equatable {
        case sign(ApprovalCandidate)
        case changed
        case refused(ApprovalCandidate.Problem)
    }

    /// `read`: the request whose code was on screen. `latest`: the same request in the newest
    /// list. Signs only keys that are the same in both and since the first listing; otherwise
    /// the newest keys become the ones to compare.
    mutating func decide(read: Result<ApprovalCandidate, ApprovalCandidate.Problem>,
                         latest: Result<ApprovalCandidate, ApprovalCandidate.Problem>?) -> Decision {
        switch latest ?? read {
        case .failure(let p): return .refused(p)
        case .success(let now):
            let first = seen[now.id] ?? now
            seen[now.id] = now
            guard case .success(let shown) = read, shown == now, first == now else { return .changed }
            return .sign(now)
        }
    }
}

/// An approval code on screen: one line, or two, or one group per line when the text is large.
/// Never cut. VoiceOver reads it group by group.
public struct ApprovalCodeText: View {
    private let code: String

    public init(_ code: String) { self.code = code }

    public var body: some View {
        let groups = code.split(separator: "-").map(String.init)
        ViewThatFits(in: .horizontal) {
            lines([groups])
            lines([Array(groups.prefix(2)), Array(groups.dropFirst(2))])
            lines(Self.oneByOne(groups))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ApprovalCode.spoken(code))
        .accessibilityAddTraits(.isStaticText)
    }

    /// One group a line. A last group of one character stays with the group before it: alone, it is easy to miss.
    static func oneByOne(_ groups: [String]) -> [[String]] {
        var rows = groups.map { [$0] }
        if rows.count > 1, rows.last?.first?.count == 1 { rows[rows.count - 2] += rows.removeLast() }
        return rows
    }

    private func lines(_ rows: [[String]]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                Text(verbatim: row.joined(separator: "-") + (i < rows.count - 1 ? "-" : "")).lineLimit(1).fixedSize()
            }
        }
    }
}
