import Testing
@testable import VitalsCore

@Test func interfaceNamesReloadOnceForAnUnknownName() {
    var loads = 0
    var table = ["en0": "Wi-Fi"]
    let names = InterfaceNames(load: { loads += 1; return table })
    #expect(names.label(for: "en0") == "Wi-Fi")
    #expect(loads == 1)
    table["en7"] = "USB 10/100/1000 LAN"   // an adapter plugged in later
    #expect(names.label(for: "en7") == "USB 10/100/1000 LAN")
    #expect(loads == 2)
    #expect(names.label(for: "utun3") == nil)
    #expect(names.label(for: "utun3") == nil)
    #expect(loads == 3)   // one reload per unknown name, not one per call
}
