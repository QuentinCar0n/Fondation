import Foundation
import Testing
@testable import FondationKit

struct IncomingShareIntakeTests {
    @Test func sharedItemsKeepOrderAndWarnInPlainWords() {
        let items: [IncomingShareIntake.Item] = [
            .init(name: "a.png", mime: "image/png", bytes: 100),
            .init(name: "lost.pdf", mime: "application/pdf", bytes: nil),
            .init(name: "empty.txt", mime: "text/plain", bytes: 0),
            .init(name: "pic.bmp", mime: "image/bmp", bytes: 10),
            .init(name: "big.jpg", mime: "image/jpeg", bytes: AttachmentLimits.maxImageBytes + 1),
            .init(name: "photo.heic", mime: "image/heic", bytes: AttachmentLimits.maxImageBytes + 1),
            .init(name: "notes.md", mime: "text/markdown", bytes: 12),
        ]
        let v = IncomingShareIntake.evaluate(items)
        #expect(v.accepted == [0, 5, 6])
        #expect(v.warnings.map(\.message) == [
            "The size of 'lost.pdf' could not be determined.",
            "'empty.txt' is empty or could not be read.",
            "'pic.bmp' is not a supported image type.",
            "'big.jpg' exceeds the 10 MB attachment limit.",
        ])
    }

    @Test func serverWithoutFilesSkipsFiles() {
        let v = IncomingShareIntake.evaluate([.init(name: "x.zip", mime: "application/zip", bytes: 5),
                                              .init(name: "y.png", mime: "image/png", bytes: 5)], serverSupportsFiles: false)
        #expect(v.accepted == [1])
        #expect(IncomingShareIntake.message(v.warnings) == "'x.zip' was skipped because this server does not support files.")
    }

    @Test func composerReadMessages() {
        #expect(IntakeWarning.unreadable(name: "a").message == "Could not read 'a'.")
        #expect(IntakeWarning.failedToRead(name: "Photo1").message == "Failed to read 'Photo1'.")
        #expect(IntakeWarning.unsupportedFileType(name: "Photo2").message == "Unsupported file type for 'Photo2'.")
        #expect(IntakeWarning.unsupportedUploadImageType(name: "i.tga").message == "Unsupported image type for 'i.tga'.")
        #expect(IncomingShareIntake.message([]) == nil)
    }
}

struct AccountFailureAlertTests {
    @Test func traceIdFollowsTheMessage() {
        let e = AccountAPIError(status: 500, code: "internal", message: "Host is busy.", traceId: "req-42")
        let a = AccountFailureAlert(title: "Could not deregister server", error: e, fallback: "Could not deregister the server.")
        #expect(a.message == "Host is busy.\n\nTrace ID: req-42")
        let b = AccountFailureAlert(title: "Could not add machine", error: URLError(.timedOut), fallback: "Try again in a moment.")
        #expect(b.message == "Try again in a moment.")
    }
}

struct SearchMatchTextTests {
    @Test func prefixesAndRanges() {
        #expect(SearchMatchText.prefix(source: "user") == "You:")
        #expect(SearchMatchText.prefix(source: "agent") == "Agent:")
        #expect(SearchMatchText.prefix(source: nil) == nil)
        let text = "Fix the QUIC reconnect and quic tests"
        #expect(SearchMatchText.tokenRanges(in: text, query: "quic").count == 2)
    }
}

struct RepositoryRowStatusTests {
    @Test func rowDescriptions() {
        #expect(RepositoryRowStatus.description(nil) == "Checking status")
        #expect(RepositoryRowStatus.description(.init(isRepository: false, branch: nil, changedFiles: 0, insertions: 0, deletions: 0)) == "Not a Git repository")
        #expect(RepositoryRowStatus.description(.init(isRepository: true, branch: "main", changedFiles: 0, insertions: 0, deletions: 0)) == "main · Clean")
        #expect(RepositoryRowStatus.description(.init(isRepository: true, branch: nil, changedFiles: 2, insertions: 1200, deletions: 3)) == "Detached HEAD · 2 files · +1.2K \u{2212}3")
    }
}
