# Code copied from Vitals

`Sources/VitalsCore`, `Sources/VitalsSMC`, `Tests/VitalsCoreTests` and `Tests/VitalsSMCTests` are
copies of the same folders of Vitals, https://github.com/QuentinCar0n/vitals, version 1.3.1, commit
`6b48c4e736eed08b9cf52da8f13e7ff94def6bce`, MIT License (`LICENSE-Vitals`).

The copied sources are not modified. In the copied tests, the ones of two left out types are removed:
`isValidIPAddress` (`NetworkTests.swift`) and `BatteryHistory` (`BatteryTests.swift`). To fix a measure, change Vitals, then copy the files again and
write the new commit here.

Left out: `Cleaner/`, `Alerts`, `Config`, `ConfigStore`, `Edition`, `Battery/BatteryHistory`,
`CPU/FrequencySampler`, `CPU/LiveFrequencyReader`, `Network/Latency`, `Network/PublicIP`, and their
tests. The extension does not show them.

`Sources/fondation-vitals/Readers.swift` wraps the readers to skip what the screen does not show:
Wi-Fi details, IP addresses, the SSD's SMART page and the batteries of accessories.
