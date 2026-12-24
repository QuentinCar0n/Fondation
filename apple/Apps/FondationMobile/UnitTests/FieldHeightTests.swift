import FondationKit
import SwiftUI
import XCTest
@testable import FondationMobile

/// The answer field of a request takes its normal height again when the text size comes back from the
/// largest one (#12). It stayed several lines high until the next key.
@MainActor
final class FieldHeightTests: XCTestCase {
    private struct Field: View {
        @State var text = ""
        var body: some View {
            HStack(spacing: 8) {
                TextField("Or type an answer", text: $text, axis: .vertical)
                    .textFont(15)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .fieldHeightFollowsTextSize()
                    .padding(.horizontal, 14).padding(.vertical, 11)
                Color.clear.frame(width: 44, height: 44)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    func testTheFieldIsLowAgainAfterTheLargestText() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let host = UIHostingController(rootView: Field())
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }

        func height(_ size: UIContentSizeCategory) -> CGFloat {
            host.traitOverrides.preferredContentSizeCategory = size
            for _ in 0..<6 { host.view.layoutIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            return host.sizeThatFits(in: CGSize(width: 390, height: 800)).height
        }
        let normal = height(.large)
        XCTAssertGreaterThan(height(.accessibilityExtraLarge), normal + 10, "the largest text needs more room")
        XCTAssertEqual(height(.large), normal, accuracy: 1)
    }
}
