use std::process::Command;

use fondation_protocol::DeviceInfo;
use serde_json::Value;

/// Discovers available iOS Simulators on macOS via `xcrun simctl list devices available -j`.
pub fn list_devices() -> Vec<DeviceInfo> {
    let mut devices = Vec::new();
    #[cfg(target_os = "macos")]
    {
        if let Ok(out) = Command::new("xcrun")
            .args(["simctl", "list", "devices", "available", "-j"])
            .output()
        {
            if out.status.success() {
                if let Ok(val) = serde_json::from_slice::<Value>(&out.stdout) {
                    if let Some(map) = val.get("devices").and_then(Value::as_object) {
                        for (runtime, arr) in map {
                            let clean_rt = runtime
                                .trim_start_matches("com.apple.CoreSimulator.SimRuntime.")
                                .replace('-', " ");
                            if let Some(list) = arr.as_array() {
                                for d in list {
                                    let is_avail = d
                                        .get("isAvailable")
                                        .and_then(Value::as_bool)
                                        .unwrap_or(true);
                                    if !is_avail {
                                        continue;
                                    }
                                    devices.push(DeviceInfo {
                                        id: d
                                            .get("udid")
                                            .and_then(Value::as_str)
                                            .unwrap_or_default()
                                            .into(),
                                        name: d
                                            .get("name")
                                            .and_then(Value::as_str)
                                            .unwrap_or("Simulator")
                                            .into(),
                                        platform: "ios".into(),
                                        runtime: clean_rt.clone(),
                                        state: d
                                            .get("state")
                                            .and_then(Value::as_str)
                                            .unwrap_or("Shutdown")
                                            .into(),
                                        is_available: is_avail,
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    // Sort Booted devices first
    devices.sort_by(|a, b| {
        let ab = a.state == "Booted";
        let bb = b.state == "Booted";
        bb.cmp(&ab).then_with(|| a.name.cmp(&b.name))
    });
    devices
}

pub fn boot_device(device_id: &str) -> Result<(), String> {
    let out = Command::new("xcrun")
        .args(["simctl", "boot", device_id])
        .output()
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        if !err.contains("Booted") {
            return Err(err.trim().to_string());
        }
    }
    let _ = Command::new("open").args(["-a", "Simulator"]).status();
    Ok(())
}

pub fn shutdown_device(device_id: &str) -> Result<(), String> {
    let out = Command::new("xcrun")
        .args(["simctl", "shutdown", device_id])
        .output()
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }
    Ok(())
}

pub fn screenshot_device_png(device_id: &str) -> Result<Vec<u8>, String> {
    let tmp = std::env::temp_dir().join(format!("fondation_sim_{device_id}.png"));
    let out = Command::new("xcrun")
        .args(["simctl", "io", device_id, "screenshot", "--type=png"])
        .arg(&tmp)
        .output()
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }
    let bytes = std::fs::read(&tmp).map_err(|e| e.to_string())?;
    let _ = std::fs::remove_file(&tmp);
    Ok(bytes)
}
