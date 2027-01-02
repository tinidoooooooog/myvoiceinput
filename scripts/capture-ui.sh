#!/bin/bash
# 在模擬器依序打開 UIPreview 的畫面並截圖、錄影。需要先編譯出 Debug 模擬器版。
set -euo pipefail
BUNDLE=${BUNDLE:-com.chechangche.voiceinput}
APP=build/DerivedData/Build/Products/Debug-iphonesimulator/VoiceInput.app
SCOPE=${SCOPE:-full}   # quick 只跑鍵盤的刪除、復原、轉場和畫面；上傳前一定要跑過 full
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
HARNESS_ARGS=(); [ "$SCOPE" = quick ] && HARNESS_ARGS=(-quick)
xcrun simctl launch "$UDID" "$HARNESS" "${LANGUAGE[@]}" ${HARNESS_ARGS[@]+"${HARNESS_ARGS[@]}"} >/dev/null
RESULTS="$(xcrun simctl get_app_container "$UDID" "$HARNESS" data)/Documents/results.txt"
sleep 6; xcrun simctl io "$UDID" screenshot captures/harness.png
for _ in $(seq 900); do [ -f "$RESULTS" ] && break; sleep 1; done
cp "$RESULTS" captures/keyboard-results.txt || { echo "::error::鍵盤測試沒有跑完"; exit 1; }
cat captures/keyboard-results.txt
# 模擬器能不能真的開降噪只當參考，不影響結果
[ "$SCOPE" = quick ] || sleep 25; cp "${RESULTS%results.txt}microphone.txt" captures/ 2>/dev/null && cat captures/microphone.txt || echo "microphone: 沒有結果"

# 真的操作 App：換 App、鎖定、控制中心、分頁
ui_tests() {
  local name=${1##*/}
  rm -rf "build/$name.xcresult"
  xcodebuild test-without-building -project VoiceInput.xcodeproj -scheme LifecycleUITests \
    -destination "id=$UDID" -derivedDataPath build/DerivedData -resultBundlePath "build/$name.xcresult" \
    -only-testing:"LifecycleUITests/$1" > "captures/$name.log" 2>&1 && local ok=0 || local ok=1
  xcrun xcresulttool export attachments --path "build/$name.xcresult" --output-path "captures/$name" || true
  grep -E "^LIFECYCLE|^KEYBOARD|error:|Test Case.*(passed|failed)" "captures/$name.log" | sort -u || true
  return $ok
}
LIFECYCLE=0
if [ "$SCOPE" = quick ]; then
  ui_tests RealKeyboardUITests/testEditing || LIFECYCLE=1
else
  ui_tests LifecycleUITests || LIFECYCLE=1
  ui_tests RealKeyboardUITests || LIFECYCLE=1
fi
# 鍵盤用的（假）金鑰應該來自共用的 Keychain，不是明文備份
GROUP=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" groups | awk '{print $NF}' | head -1)
if plutil -p "$GROUP"/Library/Preferences/*.plist | grep -q asrKeyFallback; then echo "KEYCHAIN 有明文備份"; else echo "KEYCHAIN 沒有明文備份"; fi
RESULT=0
grep -q "RESULT PASS" captures/keyboard-results.txt || RESULT=1
[ $LIFECYCLE = 0 ] || RESULT=1
[ "$SCOPE" = quick ] || [ $RESULT = 0 ] || exit 1

KEYBOARD_SCREENS="kb-idle kb-recording kb-listen-send kb-listen-globe kb-compact-recording kb-quiet kb-opening kb-processing kb-blocked kb-access kb-problem kb-notice kb-done kb-putback kb-send kb-globe"
open_screen app-first 8   # 第一次啟動較慢，先暖機
for style in light dark; do
  xcrun simctl ui "$UDID" appearance $style
  for name in $KEYBOARD_SCREENS app-first app-result app-recording app-settings; do shot "$name" "$style-$name"; done
  if [ "$SCOPE" = full ]; then
    for name in app-notice app-history app-vocabulary app-listening app-log app-guide app-notices \
                app-usage app-usage-models app-usage-rates app-usage-clear; do shot "$name" "$style-$name"; done
  fi
  record kb-demo "$style-kb-demo"
done
xcrun simctl ui "$UDID" appearance light
xcrun simctl terminate "$UDID" "$BUNDLE" || true; xcrun simctl launch "$UDID" com.apple.springboard >/dev/null 2>&1 || true
sleep 2; xcrun simctl io "$UDID" screenshot captures/home.png
record app-demo light-app-demo

xcrun simctl ui "$UDID" content_size accessibility-extra-large
for name in $KEYBOARD_SCREENS app-first app-result; do shot "$name" "large-$name"; done
if [ "$SCOPE" = full ]; then
  for name in app-notice app-settings app-listening app-log app-notices app-usage app-usage-details app-usage-models app-usage-rates app-usage-clear; do shot "$name" "large-$name"; done
fi
xcrun simctl ui "$UDID" content_size large

# 減少動態：黑色改成淡入淡出
xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility ReduceMotionEnabled -int 1
record kb-demo reduced-kb-demo
xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility ReduceMotionEnabled -int 0
xcrun simctl shutdown "$UDID"

# 小尺寸 iPhone
for type in "iPhone SE (3rd generation)" "iPhone 13 mini" "iPhone 12 mini"; do
  UDID=$(xcrun simctl create small "$type" 2>/dev/null) && break || UDID=""
done
if [ -n "$UDID" ]; then
  echo "小尺寸：$type"
  xcrun simctl boot "$UDID"; xcrun simctl bootstatus "$UDID" -b >/dev/null
  xcrun simctl install "$UDID" "$APP"
  xcrun simctl privacy "$UDID" grant microphone "$BUNDLE"
  open_screen app-first 8
  for style in light dark; do
    xcrun simctl ui "$UDID" appearance $style
    for name in kb-idle kb-recording kb-listen-send kb-listen-globe kb-quiet kb-blocked kb-access kb-notice kb-putback kb-globe app-first app-result app-recording; do shot "$name" "small-$style-$name"; done
    xcrun simctl ui "$UDID" content_size accessibility-extra-large
    for name in kb-recording kb-quiet kb-listen-send; do shot "$name" "small-$style-large-$name"; done
    xcrun simctl ui "$UDID" content_size large
  done
fi
exit $RESULT
