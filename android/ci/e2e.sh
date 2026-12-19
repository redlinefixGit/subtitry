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

# Первый запуск: комнаты ещё нет, должен открыться экран «Вставить ссылку».
adb shell am start -W -n $PKG/.MainActivity
sleep 6
adb exec-out screencap -p > "$OUT/01-ded-setup.png"

# Ссылка от внука (подменяем адрес страницы на локальный: так проверяется код этой ветки).
adb shell am start -W -a android.intent.action.VIEW -d "subtitry://room/$ROOM" --es base http://localhost:8791/ -n $PKG/.MainActivity
sleep 8
OUT="$OUT" node e2e.mjs
code=$?
adb logcat -d -t 400 | grep -iE "subtitry|chromium|webview|AndroidRuntime" | tail -150 > "$OUT/logcat.txt" || true
exit $code
