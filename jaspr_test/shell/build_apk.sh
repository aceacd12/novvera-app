#!/bin/bash
# Build the jaspr web bundle into a WebView-shell APK (manual aapt2/javac/d8
# pipeline — no gradle). Output: jaspr-harness.apk (aligned + signed).
set -e
export LC_ALL=C.UTF-8 LANG=C.UTF-8
SDK=/home/compuli/Android/Sdk
BT=$SDK/build-tools/36.0.0
AJ=$SDK/platforms/android-35/android.jar
SHELL_DIR=$(dirname "$(readlink -f "$0")")
APP=$SHELL_DIR/../jaspr_app
WORK=$SHELL_DIR/build
KS=/home/compuli/项目/novvera-project/b/patch.keystore

rm -rf "$WORK"; mkdir -p "$WORK/classes" "$WORK/dex" "$WORK/assets"

[ -f "$APP/build/jaspr/index.html" ] || { echo 'ERROR: jaspr build/jaspr missing'; exit 1; }
cp -r "$APP/build/jaspr/." "$WORK/assets/web/"
cp -rT "$SHELL_DIR/app" "$WORK/src"
mkdir -p "$WORK/classes"

# 1) resources + manifest
"$BT/aapt2" compile --dir "$SHELL_DIR/res" -o "$WORK/res.zip" 2>/dev/null || \
  "$BT/aapt2" compile --dir "$SHELL_DIR/res" -o "$WORK/res.zip"
"$BT/aapt2" link -o "$WORK/base.apk" -I "$AJ" \
  --manifest "$SHELL_DIR/AndroidManifest.xml" \
  --min-sdk-version 24 --target-sdk-version 35 \
  -A "$WORK/assets" "$WORK/res.zip"

# 2) java -> dex
javac --release 11 -classpath "$AJ" -d "$WORK/classes" \
  "$WORK/src/app/jaspr/harness/MainActivity.java"
"$BT/d8" --release --lib "$AJ" --output "$WORK/dex" \
  $(find "$WORK/classes" -name '*.class')

# 3) pack dex into the apk
cd "$WORK" && zip -q -j base.apk dex/classes.dex

# 4) align + sign
"$BT/zipalign" -f -P 16 4 base.apk aligned.apk
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:wk8patch2026 \
  --key-pass pass:wk8patch2026 --out jaspr-harness.apk aligned.apk
"$BT/apksigner" verify jaspr-harness.apk && echo "OK: $WORK/jaspr-harness.apk"
