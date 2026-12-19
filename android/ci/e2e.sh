#!/usr/bin/env bash
# Запускается внутри android-emulator-runner, когда эмулятор загрузился.
set -uo pipefail
cd "$(dirname "$0")"
OUT="$PWD/out"; mkdir -p "$OUT"
APK=../app/build/outputs/apk/debug/app-debug.apk
PKG=pro.redlinefix.subtitry
adb install -r "$APK"
adb shell pm grant $PKG android.permission.CAMERA
adb shell pm grant $PKG android.permission.RECORD_AUDIO
adb reverse tcp:8791 tcp:8791
adb shell settings put system screen_off_timeout 1800000

# Первый запуск: комната вшита при сборке, приложение сразу открывает экран деда
# (адрес страницы подменяем на локальный: так проверяется код этой ветки).
adb shell am start -W -n $PKG/.MainActivity --es base http://localhost:8791/
sleep 8
adb exec-out screencap -p > "$OUT/01-ded-first-launch.png"
OUT="$OUT" node e2e.mjs
code=$?
adb logcat -d > "$OUT/logcat.txt" 2>/dev/null || true
exit $code
