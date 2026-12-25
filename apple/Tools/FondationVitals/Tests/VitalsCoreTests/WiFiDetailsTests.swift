import Foundation
import Testing
@testable import VitalsCore

@Test func wifiBandFromChannelBand() {
    #expect(WiFiBand(channelBand: 0) == nil)
    #expect(WiFiBand(channelBand: 1) == .ghz2_4)
    #expect(WiFiBand(channelBand: 2) == .ghz5)
    #expect(WiFiBand(channelBand: 3) == .ghz6)
    #expect(WiFiBand(channelBand: 9) == nil)
    #expect(WiFiBand.ghz2_4.rawValue == "2.4 GHz" && WiFiBand.ghz6.rawValue == "6 GHz")
}

@Test func wifiChannelWidth() {
    #expect(WiFiInfo.widthMHz(channelWidth: 0) == nil)
    #expect([1, 2, 3, 4].map { WiFiInfo.widthMHz(channelWidth: $0) } == [20, 40, 80, 160])
    #expect(WiFiInfo.widthMHz(channelWidth: 5) == nil)
}

@Test func wifiPHYNames() {
    #expect(WiFiInfo.phyName(0) == nil)
    #expect(WiFiInfo.phyName(4) == "802.11n")
    #expect(WiFiInfo.phyName(5) == "802.11ac")
    #expect(WiFiInfo.phyName(6) == "802.11ax")
    #expect(WiFiInfo.phyName(7) == "802.11be")
    #expect(WiFiInfo.phyName(42) == nil)
}

@Test func wifiSNRIsRSSIMinusNoise() {
    #expect(WiFiInfo(ssid: nil, rssi: -54, noise: -95).snr == 41)
    #expect(WiFiInfo(ssid: nil, rssi: -70, noise: -70).snr == 0)
    #expect(WiFiInfo(ssid: nil, rssi: -54).snr == nil)
}

@Test func wifiDetailsAreOptionalInJSON() throws {
    let json = String(decoding: try JSONEncoder().encode(WiFiInfo(ssid: "x", rssi: -50, band: .ghz5)), as: UTF8.self)
    #expect(json.contains(#""band":"5 GHz""#) && !json.contains("noise"))
}
