import Foundation
import Testing
@testable import FondationKit

struct AttachmentIntakeTests {
    @Test func kinds() {
        #expect(AttachmentKind.of(filename: "a.PDF") == .pdf)
        #expect(AttachmentKind.of(filename: "main.swift") == .code)
        #expect(AttachmentKind.of(filename: "notes.md") == .text)
        #expect(AttachmentKind.of(filename: "x.zip") == .archive)
        #expect(AttachmentKind.of(filename: "Photo1", mime: "image/heic") == .image)
        #expect(AttachmentKind.of(filename: "Dockerfile") == .code)
        #expect(AttachmentKind.of(filename: "data.csv") == .spreadsheet)
        #expect(AttachmentKind.of(filename: "blob") == .other)
        #expect(AttachmentKind.badge(filename: "report.pdf") == "PDF")
        #expect(AttachmentKind.badge(filename: "noext") == "File")
    }

    @Test func sizeLimits() {
        let big = AttachmentLimits.Candidate(filename: "big.png", mime: "image/png", bytes: AttachmentLimits.maxImageBytes + 1)
        let ok = AttachmentLimits.Candidate(filename: "a.pdf", mime: "application/pdf", bytes: 20 * 1024 * 1024)
        let huge = AttachmentLimits.Candidate(filename: "h.zip", mime: "application/zip", bytes: AttachmentLimits.maxFileBytes + 1)
        let v = AttachmentLimits.check([big, ok, huge], existingCount: 0)
        #expect(v.accepted == [1])
        #expect(v.rejections == [.tooLarge(name: "big.png", limit: AttachmentLimits.maxImageBytes),
                                 .tooLarge(name: "h.zip", limit: AttachmentLimits.maxFileBytes)])
        #expect(AttachmentLimits.message(v.rejections.first!) == "'big.png' exceeds the 10 MB attachment limit.")
    }

    @Test func countLimitSaysOnce() {
        let c = AttachmentLimits.Candidate(filename: "a.txt", mime: "text/plain", bytes: 10)
        let v = AttachmentLimits.check([c, c, c], existingCount: AttachmentLimits.maxCount - 1)
        #expect(v.accepted == [0])
        #expect(v.rejections == [.tooMany])
        #expect(AttachmentLimits.message(v.rejections) == "The attachment limit has been reached.")
    }

    @Test func unsupportedImageTypeIsRefused() {
        let tiff = AttachmentLimits.Candidate(filename: "scan.tiff", mime: "image/tiff", bytes: 100)
        let svg = AttachmentLimits.Candidate(filename: "logo.svg", mime: "image/svg+xml", bytes: 100)
        let png = AttachmentLimits.Candidate(filename: "p.png", mime: "image/png", bytes: 100)
        let v = AttachmentLimits.check([tiff, svg, png], existingCount: 0)
        #expect(v.accepted == [1, 2])
        #expect(v.rejections == [.unsupportedImage(name: "scan.tiff")])
        #expect(AttachmentLimits.message(v.rejections) == "'scan.tiff' is not a supported image type. Attach GIF, HEIC, HEIF, JPEG, PNG, or WebP images.")
    }

    @Test func totalImageBytes() {
        let img = AttachmentLimits.Candidate(filename: "p.jpg", mime: "image/jpeg", bytes: 9 * 1024 * 1024)
        let v = AttachmentLimits.check([img, img], existingCount: 0, existingImageBytes: 70 * 1024 * 1024)
        #expect(v.accepted == [0])
        #expect(v.rejections == [.totalImagesTooLarge])
    }
}
