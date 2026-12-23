import Foundation
import Testing
@testable import VitalsCore

@Test func formats() {
    let en = Locale(identifier: "en_US"), fr = Locale(identifier: "fr_FR")
    #expect(Format.bytes(1_288_490_189, locale: en) == "1.2 GB")
    #expect(Format.bytes(1_288_490_189, locale: fr) == "1,2 GB")
    #expect(Format.bytes(512, locale: en) == "512 B")
    #expect(Format.rate(1536, unit: .bytes, locale: en) == "1.5 KB/s")
    #expect(Format.rate(1536, unit: .bits, locale: en) == "12.3 Kb/s")
    #expect(Format.rate(0, unit: .bytes, locale: en) == "0 KB/s")
    #expect(Format.rate(2_500_000, unit: .bytes, locale: en) == "2.5 MB/s")
    #expect(Format.percent(0.4237) == "42%"); #expect(Format.percent(1.2) == "100%")
    #expect(Format.percentTenths(0.4237) == "42.4%"); #expect(Format.percentTenths(0.99949) == "99.9%")
    #expect(Format.percentTenths(0.99951) == "100%"); #expect(Format.percentTenths(.nan) == "0.0%")
    #expect(Format.temperatureTenths(61.27, unit: .celsius) == "61.3°")
    #expect(Format.temperature(41.6, unit: .celsius) == "42°")
    #expect(Format.temperature(41.6, unit: .fahrenheit) == "107°")
    #expect(Format.duration(93_780) == "1d 2h 3m"); #expect(Format.duration(180) == "3m")
    #expect(Format.duration(30) == "0m")
}

@Test func uptimeText() {
    #expect(Format.uptime(86_400 + 7 * 3600 + 120) == "1 day, 7 hours")
    #expect(Format.uptime(3 * 86_400 + 3600) == "3 days, 1 hour")
    #expect(Format.uptime(2 * 86_400) == "2 days")
    #expect(Format.uptime(3 * 3600 + 5 * 60) == "3 hours, 5 minutes")
    #expect(Format.uptime(3600 + 60) == "1 hour, 1 minute")
    #expect(Format.uptime(12 * 60 + 30) == "12 minutes")
    #expect(Format.uptime(20) == "0 minutes")
    #expect(Format.uptime(.nan) == "0 minutes")
}

@Test func roundingPicksTheUnitAfterRounding() {
    let en = Locale(identifier: "en_US")
    #expect(Format.rate(999_600, unit: .bytes, locale: en) == "1.0 MB/s")
    #expect(Format.rate(99_960, unit: .bytes, locale: en) == "100 KB/s")
    #expect(Format.rate(999_499, unit: .bytes, locale: en) == "999 KB/s")
    #expect(Format.rate(999_960_000_000, unit: .bytes, locale: en) == "1000 GB/s")
    #expect(Format.bytes(1_048_575, locale: en) == "1.0 MB")
    #expect(Format.bytes(10_199, locale: en) == "10 KB")
    #expect(Format.bytes(1023, locale: en) == "1023 B")
}

@Test func nonFiniteNeverTraps() {
    #expect(Format.temperature(.nan, unit: .celsius) == "--°")
    #expect(Format.temperature(.infinity, unit: .fahrenheit) == "--°")
    #expect(Format.temperature(1e300, unit: .celsius) == "--°")
    #expect(Format.duration(.nan) == "0m")
    #expect(Format.duration(.infinity) == "0m")
    #expect(Format.duration(1e300) == "0m")
    #expect(Format.uptime(1e300) == "0 minutes")
}
