#!/bin/bash
# 在模擬器依序打開 UIPreview 的畫面並截圖、錄影。需要先編譯出 Debug 模擬器版。
set -euo pipefail
BUNDLE=${BUNDLE:-com.chechangche.voiceinput}
APP=build/DerivedData/Build/Products/Debug-iphonesimulator/VoiceInput.app
mkdir -p captures

UDID=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [(runtime, d) for runtime, ds in json.load(sys.stdin)["devices"].items() if "iOS" in runtime for d in ds
         if d["name"].startswith("iPhone") and d["name"].split()[1].isdigit()]
runtime, device = sorted(found, key=lambda x: (x[0], x[1]["name"]))[-1]
print(device["name"], runtime, file=sys.stderr)
print(device["udid"])')
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b
xcrun simctl install "$UDID" "$APP"
xcrun simctl privacy "$UDID" grant microphone "$BUNDLE"
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100

LANGUAGE=(-AppleLanguages "(zh-Hant-TW)" -AppleLocale zh_TW)
open_screen() { xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE" "${LANGUAGE[@]}" -uiPreview "$1" >/dev/null; sleep "${2:-3}"; }
shot() { open_screen "$1" "${3:-3}"; xcrun simctl io "$UDID" screenshot "captures/$2.png"; }
record() {
  open_screen "$1" 1
  xcrun simctl io "$UDID" recordVideo --codec h264 --force "captures/$2.mp4" & local pid=$!
  sleep 20
  kill -INT $pid; wait $pid || true
}

open_screen app-first 8   # 第一次啟動較慢，先暖機
for style in light dark; do
  xcrun simctl ui "$UDID" appearance $style
  for name in kb-idle kb-recording kb-standby kb-access kb-problem kb-done \
              app-first app-result app-history app-vocabulary app-settings app-guide; do
    shot "$name" "$style-$name"
  done
  record kb-demo "$style-kb-demo"
done
xcrun simctl ui "$UDID" appearance light
record app-demo light-app-demo

xcrun simctl ui "$UDID" content_size accessibility-extra-large
for name in kb-idle kb-access app-first app-result app-settings; do shot "$name" "large-$name"; done
xcrun simctl ui "$UDID" content_size large

# 真正載入鍵盤擴充：把它設成唯一的鍵盤再開輸入框
xcrun simctl spawn "$UDID" defaults write .GlobalPreferences AppleKeyboards -array "$BUNDLE.keyboard" "en_US@sw=QWERTY;hw=Automatic"
KB=com.apple.keyboard.preferences
xcrun simctl spawn "$UDID" defaults write $KB DidShowContinuousPathIntroduction -bool true
xcrun simctl spawn "$UDID" defaults write $KB KeyboardLastUsed "$BUNDLE.keyboard"
xcrun simctl spawn "$UDID" defaults write $KB KeyboardLastChosen "$BUNDLE.keyboard"
xcrun simctl spawn "$UDID" defaults write $KB KeyboardsCurrentAndNext -array "$BUNDLE.keyboard" "en_US@sw=QWERTY;hw=Automatic"
xcrun simctl shutdown "$UDID"; xcrun simctl boot "$UDID"; xcrun simctl bootstatus "$UDID" -b
shot kb-real real-extension 10
# 設定不一定有效，實際有沒有載入以行程為準
if xcrun simctl spawn "$UDID" launchctl list | grep -q "$BUNDLE.keyboard"; then echo "鍵盤擴充已載入"; else echo "::warning::鍵盤擴充沒有載入，real-extension.png 不能當證據"; fi
if ls ~/Library/Logs/DiagnosticReports/VoiceInput* >/dev/null 2>&1; then
  cp ~/Library/Logs/DiagnosticReports/VoiceInput* captures/
  echo "::error::App 或鍵盤在模擬器當掉了"; exit 1
fi
