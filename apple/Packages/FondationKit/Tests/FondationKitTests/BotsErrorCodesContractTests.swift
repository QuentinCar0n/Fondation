import Foundation
import Testing
@testable import FondationKit

/// The bots error codes the apps know match the shared contract `docs/bots/error-codes.json`
/// (the daemon's test checks the same file): every code with a `swift` case decodes to that
/// case, every other code to none, and every `NativeRefusal` case has a code in the file.
struct BotsErrorCodesContractTests {
    struct Entry: Decodable {
        let code: String
        let status: Int
        let swift: String?
    }

    struct Contract: Decodable { let codes: [Entry] }

    static func contract() throws -> [Entry] {
        var url = URL(fileURLWithPath: #filePath)
        // Tests/FondationKitTests/<file> under apple/Packages/FondationKit: six levels up is the repo root.
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let data = try Data(contentsOf: url.appendingPathComponent("docs/bots/error-codes.json"))
        return try JSONDecoder().decode(Contract.self, from: data).codes
    }

    @Test func codesMatchTheSharedContract() throws {
        let entries = try Self.contract()
        #expect(!entries.isEmpty)
        for e in entries {
            let refusal = NativeRefusal(code: e.code)
            #expect(refusal.map { String(describing: $0) } == e.swift, "\(e.code)")
            // The code wins over any text.
            let err = BotsAPIError(status: e.status, message: "some other text", code: e.code)
            #expect(err.nativeRefusal == refusal, "\(e.code)")
        }
        let named = Set(entries.compactMap(\.swift))
        for c in NativeRefusal.allCases {
            #expect(named.contains(String(describing: c)), "\(c) has no code in the contract")
        }
    }
}
