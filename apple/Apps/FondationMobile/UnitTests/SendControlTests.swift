@testable import FondationMobile
import Testing

/// The composer's action button during a running turn (#11): the same in Simple and Advanced mode.
@Suite struct SendControlTests {
    private func control(_ followUp: MobileFollowUp, working: Bool = true, canSend: Bool = true, saving: Bool = false) -> MobileSendControl {
        .of(working: working, canSend: canSend, saving: saving, followUp: followUp)
    }

    @Test func askOpensTheChoiceOnATap() {
        #expect(control(.ask) == .choose)
    }

    @Test func everyOtherSettingSendsOnATapAndChoosesOnALongPress() {
        for followUp in [MobileFollowUp.auto, .queue, .steer] {
            #expect(control(followUp) == .sendOrChoose)
        }
    }

    @Test func askAlsoAsksForADictatedMessageAndTheReturnKey() {
        #expect(MobileSendControl.asks(working: true, picked: nil, setting: "ask"))
        // The choice is made, the setting decides, or no turn runs.
        #expect(!MobileSendControl.asks(working: true, picked: .queue, setting: "ask"))
        #expect(!MobileSendControl.asks(working: true, picked: nil, setting: "auto"))
        #expect(!MobileSendControl.asks(working: false, picked: nil, setting: "ask"))
    }

    @Test func anEmptyFieldStopsAndAnIdleChatSends() {
        #expect(control(.ask, canSend: false) == .stop)
        #expect(control(.ask, working: false) == .send)
        #expect(control(.auto, canSend: false, saving: true) == .saving)
    }
}
