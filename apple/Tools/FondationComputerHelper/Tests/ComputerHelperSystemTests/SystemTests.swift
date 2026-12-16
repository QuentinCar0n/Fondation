import CoreGraphics
import Testing

@testable import ComputerHelperCore

/// Always run: pure parts of the system layer, no permission and no event posted.
struct SystemTests {
    @Test func parsesKeyCombos() {
        let save = KeyCombo.parse("cmd+s")
        #expect(save?.keyCode == 1)
        #expect(save?.flags == .maskCommand)

        let saveAs = KeyCombo.parse("cmd+shift+s")
        #expect(saveAs?.keyCode == 1)
        #expect(saveAs?.flags == [.maskCommand, .maskShift])

        let enter = KeyCombo.parse("return")
        #expect(enter?.keyCode == 36)
        #expect(enter?.flags == [])

        #expect(KeyCombo.parse("hyper+x") == nil)
    }

    @Test func scaleTo1280KeepsAspect() {
        #expect(
            scaledSize(CGSize(width: 2880, height: 1800), toWidth: 1280)
                == CGSize(width: 1280, height: 800))
        // 1964 * 1280 / 3024 = 831.3, rounded.
        #expect(
            scaledSize(CGSize(width: 3024, height: 1964), toWidth: 1280)
                == CGSize(width: 1280, height: 831))
        // Points or pixels give the same image size.
        #expect(
            scaledSize(CGSize(width: 1512, height: 982), toWidth: 1280)
                == scaledSize(CGSize(width: 3024, height: 1964), toWidth: 1280))
        #expect(scaledSize(CGSize(width: 1512, height: 982), toWidth: 320).width == 320)
        #expect(scaledSize(.zero, toWidth: 1280) == .zero)
    }
}
