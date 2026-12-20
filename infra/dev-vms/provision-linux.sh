#!/usr/bin/env bash
# provision-linux: Rust, Android SDK 36, NDK 28, cargo-ndk, KVM emulator on fondev-linux.
# Idempotent: every step tests the state before acting. Runs as root (az vm run-command);
# the user-level part runs as the admin user fondev.
set -euo pipefail

DEV_USER=fondev
cd /
export DEBIAN_FRONTEND=noninteractive

# Wait for first-boot cloud-init (Tailscale install holds the apt lock).
cloud-init status --wait >/dev/null 2>&1 || true

# --- System packages (root) ---
PKGS="build-essential pkg-config libssl-dev qemu-system-x86 cpu-checker openjdk-21-jdk unzip git gh curl"
missing=""
for p in $PKGS; do
  dpkg -s "$p" >/dev/null 2>&1 || missing="$missing $p"
done
if [ -n "$missing" ]; then
  apt-get update -y
  # shellcheck disable=SC2086
  apt-get install -y $missing
fi
id -nG "$DEV_USER" | tr ' ' '\n' | grep -qx kvm || usermod -aG kvm "$DEV_USER"

# Environment for login shells (SSH sessions, bash -l).
cat > /etc/profile.d/fondev-android.sh <<'ENVEOF'
export ANDROID_HOME="$HOME/Android/Sdk"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
export PATH="$PATH:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator"
ENVEOF

# --- User-level part ---
USER_SCRIPT=$(mktemp /tmp/fondev-user-XXXXXX.sh)
cat > "$USER_SCRIPT" <<'USEREOF'
set -euo pipefail
cd "$HOME"
. /etc/profile.d/fondev-android.sh
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"

# Rust
if ! command -v rustup >/dev/null 2>&1; then
  curl -fsSL https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
  . "$HOME/.cargo/env"
fi
installed_targets=$(rustup target list --installed)
for t in aarch64-linux-android x86_64-linux-android armv7-linux-androideabi; do
  echo "$installed_targets" | grep -qx "$t" || rustup target add "$t"
done
command -v cargo-ndk >/dev/null 2>&1 || cargo install cargo-ndk --locked

# Android command-line tools
if [ ! -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]; then
  mkdir -p "$ANDROID_HOME/cmdline-tools"
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/cmdline-tools.zip" https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip
  unzip -q "$tmp/cmdline-tools.zip" -d "$tmp"
  rm -rf "$ANDROID_HOME/cmdline-tools/latest"
  mv "$tmp/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
  rm -rf "$tmp"
fi

# SDK packages (skipped when all are present)
SYSIMG="system-images;android-36;google_apis;x86_64"
if [ ! -d "$ANDROID_HOME/platform-tools" ] \
  || [ ! -d "$ANDROID_HOME/platforms/android-36" ] \
  || [ ! -d "$ANDROID_HOME/build-tools/36.0.0" ] \
  || [ ! -d "$ANDROID_HOME/ndk/28.2.13676358" ] \
  || [ ! -d "$ANDROID_HOME/emulator" ] \
  || [ ! -d "$ANDROID_HOME/system-images/android-36/google_apis/x86_64" ]; then
  set +o pipefail
  yes | sdkmanager --licenses >/dev/null 2>&1
  set -o pipefail
  sdkmanager "platform-tools" "platforms;android-36" "build-tools;36.0.0" "ndk;28.2.13676358" "emulator" "$SYSIMG"
fi

# AVD
if ! avdmanager list avd -c | grep -qx fondev-api36; then
  echo no | avdmanager create avd -n fondev-api36 -k "$SYSIMG" --device pixel_6
fi
USEREOF
chmod 644 "$USER_SCRIPT"
sudo -u "$DEV_USER" -H bash -l "$USER_SCRIPT"
rm -f "$USER_SCRIPT"

echo "provision-linux: ok"
