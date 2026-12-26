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

# 真的鍵盤控制器、輸入框與錄音引擎，加上假的辨識／整理伺服器
python3 -m venv build/venv && build/venv/bin/pip install -q aiohttp==3.13.2
build/venv/bin/python scripts/mock-server.py > captures/mock-server.log 2>&1 & SERVER=$!
trap 'kill $SERVER 2>/dev/null || true' EXIT
HARNESS=com.chechangche.voiceinput.harness
xcrun simctl install "$UDID" build/DerivedData/Build/Products/Debug-iphonesimulator/KeyboardHarness.app
xcrun simctl privacy "$UDID" grant microphone "$HARNESS"
xcrun simctl launch "$UDID" "$HARNESS" "${LANGUAGE[@]}" >/dev/null
RESULTS="$(xcrun simctl get_app_container "$UDID" "$HARNESS" data)/Documents/results.txt"
sleep 6; xcrun simctl io "$UDID" screenshot captures/harness.png
for _ in $(seq 600); do [ -f "$RESULTS" ] && break; sleep 1; done
cp "$RESULTS" captures/keyboard-results.txt || { echo "::error::鍵盤測試沒有跑完"; exit 1; }
cat captures/keyboard-results.txt
# 模擬器能不能真的開降噪只當參考，不影響結果
sleep 25; cp "${RESULTS%results.txt}microphone.txt" captures/ 2>/dev/null && cat captures/microphone.txt || echo "microphone: 沒有結果"

# 真的操作 App：換 App、鎖定、控制中心、分頁
ui_tests() {
  rm -rf "build/$1.xcresult"
  xcodebuild test-without-building -project VoiceInput.xcodeproj -scheme LifecycleUITests \
    -destination "id=$UDID" -derivedDataPath build/DerivedData -resultBundlePath "build/$1.xcresult" \
    -only-testing:"LifecycleUITests/$1" > "captures/$1.log" 2>&1 && local ok=0 || local ok=1
  xcrun xcresulttool export attachments --path "build/$1.xcresult" --output-path "captures/$1" || true
  grep -E "^LIFECYCLE|^KEYBOARD|error:|Test Case.*(passed|failed)" "captures/$1.log" | sort -u || true
  return $ok
}
LIFECYCLE=0; ui_tests LifecycleUITests || LIFECYCLE=1
ui_tests RealKeyboardUITests || LIFECYCLE=1
# 鍵盤用的（假）金鑰應該來自共用的 Keychain，不是明文備份
GROUP=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" groups | awk '{print $NF}' | head -1)
if plutil -p "$GROUP"/Library/Preferences/*.plist | grep -q asrKeyFallback; then echo "KEYCHAIN 有明文備份"; else echo "KEYCHAIN 沒有明文備份"; fi
grep -q "RESULT PASS" captures/keyboard-results.txt
[ $LIFECYCLE = 0 ]

open_screen app-first 8   # 第一次啟動較慢，先暖機
for style in light dark; do
  xcrun simctl ui "$UDID" appearance $style
  for name in kb-idle kb-opening kb-recording kb-standby kb-blocked kb-access kb-problem kb-notice kb-done \
              app-first app-result app-notice app-history app-vocabulary app-settings app-listening app-log app-guide \
              app-usage app-usage-models app-usage-rates app-usage-clear; do
    shot "$name" "$style-$name"
  done
  record kb-demo "$style-kb-demo"
done
xcrun simctl ui "$UDID" appearance light
record app-demo light-app-demo

xcrun simctl ui "$UDID" content_size accessibility-extra-large
for name in kb-idle kb-opening kb-blocked kb-access kb-notice app-first app-result app-notice app-settings app-listening app-log app-usage app-usage-details app-usage-models app-usage-rates app-usage-clear; do shot "$name" "large-$name"; done
xcrun simctl ui "$UDID" content_size large
