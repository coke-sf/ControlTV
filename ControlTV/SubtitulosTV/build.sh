#!/bin/zsh
# Compila Subtítulos TV (sin Gradle) y lo instala en la TV con permiso para dibujar encima.
set -e
cd "$(dirname "$0")"
export JAVA_HOME=${JAVA_HOME:-$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home}
SDK=$HOME/Library/Android/sdk
BT=$SDK/build-tools/34.0.0
JAR=$SDK/platforms/android-34/android.jar
rm -rf out && mkdir -p out/classes out/dex

$JAVA_HOME/bin/javac -source 8 -target 8 -encoding UTF-8 -Xlint:-options \
  -classpath "$JAR" -d out/classes src/local/subtv/*.java
$BT/d8 --release --min-api 26 --lib "$JAR" --output out/dex $(find out/classes -name '*.class')
$BT/aapt2 link --manifest AndroidManifest.xml -I "$JAR" -o out/base.apk
(cd out/dex && zip -q ../base.apk classes.dex)
$BT/zipalign -f 4 out/base.apk out/aligned.apk

KS=$HOME/.android/subtv-debug.keystore
[ -f $KS ] || { mkdir -p ~/.android; $JAVA_HOME/bin/keytool -genkeypair -keystore $KS -storepass android \
  -keypass android -alias subtv -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=SubtitulosTV" >/dev/null; }
$BT/apksigner sign --ks $KS --ks-pass pass:android --ks-key-alias subtv --out SubtitulosTV.apk out/aligned.apk
echo "APK: $PWD/SubtitulosTV.apk"

if [ "$1" = "install" ]; then
  adb install -r SubtitulosTV.apk
  adb shell appops set local.subtv SYSTEM_ALERT_WINDOW allow
  adb shell appops set local.subtv GET_USAGE_STATS allow
  echo "Instalado en la TV"
fi
