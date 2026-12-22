#!/bin/bash
# Turns Reduce Motion and Reduce Transparency on or off in the bench simulator (E2E_SIM), for C2A.
set -euo pipefail
SIM="${E2E_SIM:-iPhone}"
v=$([ "${1:-on}" = "on" ] && echo 1 || echo 0)
xcrun simctl spawn "$SIM" defaults write com.apple.Accessibility ReduceMotionEnabled -int "$v"
xcrun simctl spawn "$SIM" defaults write com.apple.Accessibility EnhancedBackgroundContrastEnabled -int "$v"
xcrun simctl spawn "$SIM" notifyutil -p com.apple.accessibility.cache.reduce.motion || true
