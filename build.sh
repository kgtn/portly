#!/bin/bash
# Сборка Portly.app из одного файла. Нужны только Xcode Command Line Tools (xcode-select --install).
#   ./build.sh           — собрать в ./build/Portly.app
#   ./build.sh install   — собрать, положить в ~/Applications и запустить
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Portly.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Иконка: рисуется кодом (tools/make-icon.swift), чтобы перерисовать — удалите AppIcon.icns
if [[ ! -f AppIcon.icns ]]; then
  T="$(mktemp -d)"
  swift tools/make-icon.swift "$T/icon.png" >/dev/null
  mkdir "$T/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$T/AppIcon.iconset" -o AppIcon.icns
  rm -rf "$T"
fi
cp AppIcon.icns "$APP/Contents/Resources/"

swiftc -O -o "$APP/Contents/MacOS/Portly" main.swift -framework AppKit

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Portly</string>
  <key>CFBundleIdentifier</key><string>local.portly</string>
  <key>CFBundleExecutable</key><string>Portly</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Собрано: $APP ($(du -sh "$APP" | cut -f1))"

if [[ "${1:-}" == "install" ]]; then
  pkill -x Portly 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/Portly.app
  cp -R "$APP" ~/Applications/
  touch ~/Applications/Portly.app   # чтобы Finder и Launchpad подхватили новую иконку
  open ~/Applications/Portly.app
  echo "Установлено в ~/Applications/Portly.app и запущено — ищи иконку в строке меню."
fi
