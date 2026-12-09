#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
if [ "$#" -gt 0 ]; then
    work="$1"
else
    work="$(mktemp -d -t paste-kori-ocr)"
fi
mkdir -p "$work/tessdata"
work="$(cd "$work" && pwd)"

download() {
    local url="$1" destination="$2" sha="$3"
    if [ ! -f "$destination" ]; then
        curl -fSL --retry 2 "$url" -o "$destination.part"
        mv "$destination.part" "$destination"
    fi
    printf '%s  %s\n' "$sha" "$destination" | LC_ALL=C shasum -a 256 -c -
}

download https://codeload.github.com/DanBloomberg/leptonica/tar.gz/refs/tags/1.85.0 "$work/leptonica.tgz" \
    c01376bce0379d4ea4bc2ec5d5cbddaa49e2f06f88242619ab8c059e21adf233
download https://codeload.github.com/tesseract-ocr/tesseract/tar.gz/refs/tags/5.5.1 "$work/tesseract.tgz" \
    a7a3f2a7420cb6a6a94d80c24163e183cf1d2f1bed2df3bbc397c81808a57237
download https://raw.githubusercontent.com/tesseract-ocr/tessdata_fast/4.1.0/ben.traineddata "$work/tessdata/ben.traineddata" \
    31163084c279aaebd376216f0c3d5c17ad4b5fee8db49dae79c20000b5de5964
download https://raw.githubusercontent.com/tesseract-ocr/tessdata_fast/4.1.0/eng.traineddata "$work/tessdata/eng.traineddata" \
    7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2
[ -d "$work/leptonica-1.85.0" ] || LC_ALL=C tar -xzf "$work/leptonica.tgz" -C "$work"
[ -d "$work/tesseract-5.5.1" ] || LC_ALL=C tar -xzf "$work/tesseract.tgz" -C "$work"

if command -v cmake >/dev/null; then
    cmake="$(command -v cmake)"
else
    cmake="$work/python/cmake/data/bin/cmake"
    if [ ! -x "$cmake" ]; then
        python3 -m pip install --target "$work/python" 'cmake==3.31.6'
    fi
fi

compile() {
    local arch="$1" prefix="$work/prefix-$1"
    local common=(-DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0
        -DCMAKE_SYSTEM_NAME=Darwin -DCMAKE_SYSTEM_PROCESSOR="$arch" -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_C_FLAGS_RELEASE="-O2 -DNDEBUG" -DCMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG" -DBUILD_SHARED_LIBS=OFF)
    "$cmake" -S "$work/leptonica-1.85.0" -B "$work/lept-$arch" "${common[@]}" \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DENABLE_ZLIB=OFF -DENABLE_PNG=OFF -DENABLE_WEBP=OFF \
        -DENABLE_OPENJPEG=OFF -DENABLE_GIF=OFF -DENABLE_JPEG=OFF -DENABLE_TIFF=OFF
    "$cmake" --build "$work/lept-$arch" --parallel "$jobs"
    "$cmake" --install "$work/lept-$arch"
    "$cmake" -S "$work/tesseract-5.5.1" -B "$work/tess-$arch" "${common[@]}" \
        -DCMAKE_PREFIX_PATH="$prefix" -DLEPT_TIFF_RESULT=1 -DENABLE_NATIVE=OFF -DDISABLE_TIFF=ON \
        -DDISABLE_ARCHIVE=ON -DDISABLE_CURL=ON -DBUILD_TRAINING_TOOLS=OFF -DGRAPHICS_DISABLED=ON \
        -DDISABLED_LEGACY_ENGINE=ON
    "$cmake" --build "$work/tess-$arch" --parallel "$jobs" --target tesseract
}

jobs=$(( $(sysctl -n hw.ncpu) / 2 ))
if [ "$jobs" -lt 1 ]; then jobs=1; fi
compile x86_64 >"$work/intel.log" 2>&1 &
intel=$!
compile arm64 >"$work/arm.log" 2>&1 &
silicon=$!
failed=0
wait "$intel" || { tail -45 "$work/intel.log"; failed=1; }
wait "$silicon" || { tail -45 "$work/arm.log"; failed=1; }
[ "$failed" -eq 0 ] || exit 1

vendor="$root/Vendor/OCR"
mkdir -p "$vendor/tessdata"
lipo -create "$work/tess-x86_64/bin/tesseract" "$work/tess-arm64/bin/tesseract" -output "$vendor/tesseract"
strip -x "$vendor/tesseract"
codesign --force --sign - "$vendor/tesseract"
cp "$work/tessdata/"*.traineddata "$vendor/tessdata/"
cp "$work/tesseract-5.5.1/LICENSE" "$vendor/Tesseract-and-models-LICENSE.txt"
cp "$work/leptonica-1.85.0/leptonica-license.txt" "$vendor/Leptonica-LICENSE.txt"
cat > "$vendor/NOTICE.txt" <<'NOTICE'
Tesseract OCR 5.5.1 and tessdata_fast English/Bengali models 4.1.0
Projects: https://github.com/tesseract-ocr/tesseract and https://github.com/tesseract-ocr/tessdata_fast
License: Apache License, Version 2.0 (see Tesseract-and-models-LICENSE.txt)

Leptonica 1.85.0 is linked statically. See Leptonica-LICENSE.txt.
Project: https://github.com/DanBloomberg/leptonica

The upstream OCR and image libraries are built without external image decoders.
Paste Kori supplies grayscale images decoded by macOS.
NOTICE
printf 'Built Bengali and English OCR resources in %s\n' "$vendor"
