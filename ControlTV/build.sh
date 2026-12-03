#!/bin/zsh
# Compila Control TV, lo instala en ~/Applications y lo deja arrancando al iniciar sesión.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/Control TV.app"
LABEL="local.controltv"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p build "$APP/Contents/MacOS"
swiftc -swift-version 5 -O -o build/ControlTV main.swift AutoSync.swift -framework AppKit -framework AVFoundation
cp build/ControlTV "$APP/Contents/MacOS/ControlTV"
# App de subtítulos para la TV (se instala sola al soltar el primer .srt).
mkdir -p "$APP/Contents/Resources"
[ -f SubtitulosTV/SubtitulosTV.apk ] && cp SubtitulosTV/SubtitulosTV.apk "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>Control TV</string>
  <key>CFBundleExecutable</key><string>ControlTV</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSMicrophoneUsageDescription</key><string>Para escuchar la película y calzar los subtítulos automáticamente.</string>
</dict></plist>
EOF
codesign --force -s - "$APP"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/ControlTV</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# Espera a que la versión anterior termine de cerrarse antes de cargar la nueva.
for i in {1..20}; do launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break; sleep 0.5; done
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Instalado: $APP"
