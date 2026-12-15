#!/bin/bash
# Сборка Portly.app из одного файла. Нужны только Xcode Command Line Tools (xcode-select --install).
#   ./build.sh           — собрать в ./build/Portly.app
#   ./build.sh install   — собрать, положить в ~/Applications и запустить
#   ./build.sh release   — универсальная сборка (arm64 + x86_64) в dist/Portly-<версия>.zip
set -euo pipefail
cd "$(dirname "$0")"

VERSION="1.3.0"
MODE="${1:-}"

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

if [[ "$MODE" == "release" ]]; then
  for arch in arm64 x86_64; do
    swiftc -O -target "$arch-apple-macos13.0" -o "build/Portly-$arch" main.swift -framework AppKit
  done
  lipo -create build/Portly-arm64 build/Portly-x86_64 -output "$APP/Contents/MacOS/Portly"
  rm build/Portly-arm64 build/Portly-x86_64
else
  swiftc -O -target "$(uname -m)-apple-macos13.0" -o "$APP/Contents/MacOS/Portly" main.swift -framework AppKit
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Portly</string>
  <key>CFBundleIdentifier</key><string>local.portly</string>
  <key>CFBundleExecutable</key><string>Portly</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Собрано: $APP ($(du -sh "$APP" | cut -f1))"

if [[ "$MODE" == "release" ]]; then
  mkdir -p dist
  ZIP="dist/Portly-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Релиз: $ZIP ($(du -h "$ZIP" | cut -f1)), $(lipo -archs "$APP/Contents/MacOS/Portly")"
fi

if [[ "$MODE" == "install" ]]; then
  pkill -x Portly 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/Portly.app
  cp -R "$APP" ~/Applications/
  touch ~/Applications/Portly.app   # чтобы Finder и Launchpad подхватили новую иконку
  open ~/Applications/Portly.app
  echo "Установлено в ~/Applications/Portly.app и запущено — ищи иконку в строке меню."
fi
