#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

app="build/Paste Kori.app"
vendor="Vendor/OCR"
if [ ! -x "$vendor/tesseract" ]; then
    ./Scripts/build-ocr.sh
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources/OCR"

if [ "${1:-}" = "--universal" ]; then
    work="$(mktemp -d -t paste-kori-universal)"
    swiftc -parse-as-library -swift-version 5 -O -target x86_64-apple-macosx13.0 Sources/*.swift -o "$work/intel" &
    intel=$!
    swiftc -parse-as-library -swift-version 5 -O -target arm64-apple-macosx13.0 Sources/*.swift -o "$work/arm" &
    silicon=$!
    wait "$intel"
    wait "$silicon"
    lipo -create "$work/intel" "$work/arm" -output "$app/Contents/MacOS/PasteKori"
else
    swiftc -parse-as-library -swift-version 5 -O Sources/*.swift -o "$app/Contents/MacOS/PasteKori"
fi
cp Info.plist "$app/Contents/Info.plist"
cp "$vendor/tesseract" "$app/Contents/Helpers/tesseract"
ditto "$vendor/tessdata" "$app/Contents/Resources/OCR/tessdata"
cp "$vendor/"*.txt "$app/Contents/Resources/OCR/"
codesign --force --sign - "$app/Contents/Helpers/tesseract"
codesign --force --sign - "$app"
printf 'Built %s\n' "$app"
