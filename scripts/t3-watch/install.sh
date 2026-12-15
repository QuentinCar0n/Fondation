#!/bin/bash
# Installe (ou retire avec --uninstall) la veille T3 hebdomadaire : LaunchAgent utilisateur
# com.ultra.fondation.t3watch, chaque lundi à 9 h. Un passage manqué (Mac éteint ou en veille)
# est rattrapé au réveil par launchd.
#   scripts/t3-watch/install.sh            installe et lance un premier passage
#   scripts/t3-watch/install.sh --uninstall
set -euo pipefail
LABEL=com.ultra.fondation.t3watch
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SCRIPT="$(cd "$(dirname "$0")" && pwd)/t3watch.py"
LOG="$HOME/Library/Logs/fondation-t3watch.log"
# macOS (TCC) refuse l'accès au Bureau aux tâches launchd : le script passe par une petite app
# « Fondation T3 Watch » qui reçoit, une seule fois, l'autorisation d'accès au dossier Bureau.
APP="$HOME/Applications/Fondation T3 Watch.app"
SIGN_ID="${SIGN_ID:-B71D1843F7566A21BEF6D9E9F74FB63D9127A63D}"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [ "${1:-}" = "--uninstall" ]; then
  rm -f "$PLIST"; rm -rf "$APP"; echo "Veille T3 retirée."; exit 0
fi

mkdir -p "$HOME/Applications"
rm -rf "$APP"
osacompile -o "$APP" -e "do shell script \"/usr/bin/python3 -I \" & quoted form of \"$SCRIPT\" & \" >> \" & quoted form of \"$LOG\" & \" 2>&1; exit 0\""
/usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.ultra.fondation.t3watch" "$APP/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.ultra.fondation.t3watch" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NSDesktopFolderUsageDescription string 'Lire le repo Fondation pour la veille T3.'" "$APP/Contents/Info.plist"
if security find-identity -v -p codesigning | grep -q "$SIGN_ID"; then
  codesign --force --sign "$SIGN_ID" "$APP" >/dev/null 2>&1
else
  codesign --force --sign - "$APP" >/dev/null 2>&1
fi

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$APP/Contents/MacOS/applet</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin</string></dict>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Veille T3 installée : chaque lundi 9 h. Log : $LOG"
echo "Passage manuel : launchctl kickstart gui/$(id -u)/$LABEL"
