#!/bin/bash
# Copyright (c) 2026 Ali Razavi. All rights reserved. Owned and controlled solely by Ali Razavi. Terms: see LICENSE.
# Builds DockBar on this Mac, puts it in your own Applications folder and sets it to start by itself
# whenever a second screen is connected (it quits by itself when the second screen goes).
cd "$(dirname "$0")" || exit 1
fail() { echo "STOP: $1" | tee install.log; [ -f build.log ] && cat build.log; read -r -p "Copy the text above. Press Enter to close. " _; exit 1; }
B=$(mktemp -d)/DockBar.app; D="$HOME/Applications/DockBar.app"; A="$HOME/Library/LaunchAgents/local.dockbar.plist"
mkdir -p "$B/Contents/MacOS" && cp Info.plist "$B/Contents/" || fail "could not prepare the app"
clang -fobjc-arc -Os -Wl,-dead_strip,-x -mmacosx-version-min=11.0 -o "$B/Contents/MacOS/DockBar" main.m \
  -framework Cocoa -framework QuartzCore -framework ApplicationServices 2>build.log || fail "build failed"
# Signing: with the owner's own local certificate macOS sees every rebuild as the same app and keeps its permission.
# Without that certificate it is signed ad hoc, and macOS may ask again after each rebuild.
SIGN="-"; security find-identity -p codesigning 2>/dev/null | grep -q "Ali Razavi Local Code Signing" && SIGN="Ali Razavi Local Code Signing"
codesign -s "$SIGN" --force "$B" 2>>build.log || fail "signing failed"
launchctl bootout "gui/$(id -u)" "$A" 2>/dev/null; pkill -x DockBar; sleep 1
mkdir -p "$HOME/Applications"; rm -rf "$D"; ditto "$B" "$D" || fail "could not copy the app"
# Starter: launchd runs DockBar at login and whenever macOS rewrites its display settings (a screen plugged in
# or out). With one screen DockBar quits at once, so nothing stays running.
W="<string>/Library/Preferences/com.apple.windowserver.displays.plist</string>"
for f in "$HOME"/Library/Preferences/ByHost/com.apple.windowserver.displays.*.plist "$HOME"/Library/Preferences/ByHost/com.apple.windowserver.*.plist; do
  [ -f "$f" ] && W="$W<string>$f</string>"
done
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$A" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.dockbar</string>
<key>ProgramArguments</key><array><string>$D/Contents/MacOS/DockBar</string></array>
<key>RunAtLoad</key><true/>
<key>WatchPaths</key><array>$W</array>
<key>KeepAlive</key><false/>
<key>ThrottleInterval</key><integer>5</integer>
<key>ProcessType</key><string>Interactive</string>
<key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$A" 2>>build.log || fail "could not set up the starter"
echo "OK 1.4.2 $(date)" > install.log
echo "DockBar is installed. With a second screen connected it shows there now; with one screen it stays off."
echo ""
echo "1. Allow DockBar in System Settings > Privacy & Security > Accessibility (it asks once). Needed for the Dock lock."
echo "   After a rebuild, macOS may forget it while the switch still looks on: remove DockBar from that list and add it again,"
echo "   or run: tccutil reset Accessibility local.dockbar"
echo "2. If the real Dock is on the wrong screen, push the pointer against the bottom of the main (left) screen once."
read -r -p "Press Enter to close. " _
