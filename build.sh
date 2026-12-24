#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="声屿.app"
icons=.build/AppIcon.iconset
mkdir -p "$icons" "$app/Contents/MacOS" "$app/Contents/Resources"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        pixels=$((size * scale))
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        sips -z "$pixels" "$pixels" Assets/AppIcon.png --out "$icons/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
clang -O2 -fobjc-arc -Wno-nullability-completeness -c Sources/Audio.m -o .build/Audio.o
swiftc -O -import-objc-header Sources/Audio.h Sources/main.swift .build/Audio.o -framework CoreAudio -framework Cocoa -o .build/SoundIsle
cp .build/SoundIsle "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
