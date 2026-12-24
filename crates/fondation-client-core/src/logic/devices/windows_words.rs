//! The sentences of the device panel on a PC. Those of the Mac speak of Xcode and of simulators; a PC
//! has Android emulators and devices, through adb.

/// What the setup and the panel say, and what a PC says in its place.
const SENTENCES: [(&str, &str); 14] = [
    ("Looking for simulators…", "Looking for devices…"),
    (
        "The Fondation server on this Mac did not answer. Check that it is running, then refresh.",
        "The Fondation server on this PC did not answer. Check that it is running, then refresh.",
    ),
    ("No simulators on this Mac", "No Android devices on this PC"),
    (
        "Install Xcode and an iOS runtime (Xcode > Settings > Components), then refresh.",
        "Install Android Studio and create an emulator (or plug in a device with USB debugging), then refresh.",
    ),
    (
        "Can't reach the Fondation server on this Mac. Check that it is running, then try again.",
        "Can't reach the Fondation server on this PC. Check that it is running, then try again.",
    ),
    (
        "Xcode's command line tools are missing. Install Xcode to use simulators.",
        "adb is missing. Install the Android platform tools.",
    ),
    (
        "This simulator's iOS runtime is not installed. Install it from Xcode > Settings > Components.",
        "The system image of this emulator is not installed. Install it from the SDK Manager of Android Studio.",
    ),
    ("Simulators", "Android devices"),
    ("Check simulator support", "Check Android support"),
    (
        "Checks that simctl answers and lists the iOS simulators on This machine. No simulator is started.",
        "Checks that adb answers and lists the Android emulators and devices on This machine. No emulator is started.",
    ),
    (
        "Agents can open apps, tap and take screenshots on running simulators.",
        "Agents can open apps, tap and take screenshots on running emulators.",
    ),
    ("Bundle ID to launch", "Package name to launch"),
    ("Simulator", "Device"),
    ("iOS Simulators", "Android Devices"),
];

/// `text` as a PC says it; a sentence it does not know stays.
#[uniffi::export]
pub fn device_text_on_windows(text: String) -> String {
    if let Some((_, own)) = SENTENCES.iter().find(|(mac, _)| *mac == text) {
        return (*own).into();
    }
    let machine = text
        .strip_prefix("Xcode and iOS Simulator are available on ")
        .and_then(|rest| rest.strip_suffix('.'));
    if let Some(machine) = machine {
        return format!("Android platform tools are available on {machine}.");
    }
    let count = |word: &str| text.strip_suffix(word)?.parse::<u32>().ok();
    match (count(" simulator found."), count(" simulators found.")) {
        (Some(n), _) => format!("{n} device found."),
        (_, Some(n)) => format!("{n} devices found."),
        _ => text,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::devices::setup::{DeviceCheck, setup_view};
    use crate::logic::devices::wall::device_error_text;

    /// Nothing the core writes for the panel speaks of the Mac's tools on a PC.
    #[test]
    fn no_sentence_of_the_mac_is_left() {
        let checks = [DeviceCheck::Idle, DeviceCheck::Ready, DeviceCheck::Failed];
        let mut texts = vec![];
        for step in 0..3 {
            for check in checks {
                for n in 1..3 {
                    let v = setup_view(step, check, check, "DESK", n);
                    texts.extend(v.steps.into_iter().chain(v.notes).chain(v.button));
                    texts.push(v.text);
                }
            }
        }
        let raw = [
            "connection refused",
            "xcrun: error",
            "runtime not available",
        ];
        texts.extend(raw.map(|e| device_error_text(e.into())));
        for t in texts {
            let t = device_text_on_windows(t);
            let mac = ["Xcode", "simctl", "imulator", "iOS", "Mac"];
            assert!(!mac.iter().any(|w| t.contains(w)), "{t}");
        }
        assert_eq!(
            device_text_on_windows("2 simulators found.".into()),
            "2 devices found."
        );
        assert_eq!(device_text_on_windows("Retry".into()), "Retry");
    }
}
