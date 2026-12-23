#!/bin/bash
# Builds PhoneDrop's Android sender and installs it over adb. No Gradle: just the SDK's own tools.
set -euo pipefail
cd "$(dirname "$0")"
SDK="$HOME/Library/Android/sdk"
BT="$SDK/build-tools/36.0.0"
JAR="$SDK/platforms/android-35/android.jar"
export JAVA_HOME=/opt/homebrew/opt/openjdk@17
export PATH="$JAVA_HOME/bin:$PATH"
STORE="$HOME/Library/Application Support/PhoneDrop"
mkdir -p "$STORE"
# The shared key and signing key stay on this Mac, outside git.
[ -f "$STORE/key" ] || (umask 077; openssl rand -hex 32 > "$STORE/key")
[ -f "$STORE/signing.jks" ] || keytool -genkeypair -keystore "$STORE/signing.jks" -storepass phonedrop \
    -keypass phonedrop -alias p -keyalg RSA -keysize 2048 -validity 10000 -dname CN=PhoneDrop >/dev/null 2>&1
OUT=build; rm -rf $OUT; mkdir -p $OUT/assets $OUT/classes $OUT/gen
cp "$STORE/key" $OUT/assets/key
"$BT/aapt2" compile --dir res -o $OUT/res.zip
"$BT/aapt2" link -o $OUT/base.apk -I "$JAR" --manifest AndroidManifest.xml -A $OUT/assets --java $OUT/gen $OUT/res.zip
javac -nowarn --release 17 -cp "$JAR" -d $OUT/classes $(find src $OUT/gen -name '*.java')
"$BT/d8" --release --min-api 34 --lib "$JAR" --output $OUT $(find $OUT/classes -name '*.class')
(cd $OUT && zip -qj base.apk classes.dex)
"$BT/zipalign" -f 4 $OUT/base.apk $OUT/aligned.apk
"$BT/apksigner" sign --ks "$STORE/signing.jks" --ks-pass pass:phonedrop --out $OUT/PhoneDrop.apk $OUT/aligned.apk
rm -rf $OUT/assets
adb install -r $OUT/PhoneDrop.apk
P=local.phonedrop.send
for perm in READ_MEDIA_IMAGES READ_MEDIA_VIDEO POST_NOTIFICATIONS ACCESS_LOCAL_NETWORK; do
    adb shell pm grant $P android.permission.$perm
done
