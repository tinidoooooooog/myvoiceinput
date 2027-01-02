# 免拍字

iPhone 語音輸入鍵盤：點一下說話 → 雲端即時辨識 → LLM 整理（去贅字、改口修正、繁體台灣用語）→ 直接插入游標處。先插入逐字稿、整理版回來再覆蓋，隨時可以復原。

程式碼公開、自己編譯、自己簽名。API key 在 App 內手動輸入存 Keychain，**絕不進 repo**。雲端只付阿里雲百煉用量，一天約台幣 1 元級。

## 架構

錄音有兩條路，每次按下只走其中一條，後面的辨識、整理、歷史和費用統計都是同一套（`Shared/RecordingEngine.swift`）：

- **鍵盤直接錄音（實驗，預設開）**：沒開待命時走這條。鍵盤裡放一個看不見的網頁，由 WebKit 收音，聲音交給鍵盤行程送去辨識。不用開主 App。
- **待命**：主 App 開著待命時走這條，和以前一樣。鍵盤開不了麥克風時，也會請你改用這條。

```
鍵盤擴充                                主 App（背景 audio session 待命）
  點一下麥克風 ──Darwin notification──▶  開始錄音 16kHz PCM16
  讀游標前後上下文 ──App Group──────▶  WebSocket 串流 → 阿里雲百煉 Qwen ASR
  partial 即時顯示 ◀──App Group─────  result-generated 事件
  再點一下 ────────Darwin notify───▶  finish-task 收尾
  插入逐字稿（先貼）◀──────────────  逐字稿完成
  刪舊文插入整理版（後換）◀────────  LLM 串流整理（qwen3.8-flash）
```

- ASR：阿里雲百煉 `qwen-audio-3.1-asr-flash-message`（官方推薦給聽寫用），開啟即時文字與近距離斷句，WebSocket run-task 協議，PCM 不壓縮串流（上傳量非瓶頸）。沒接通時自動退回 `qwen-audio-3.1-asr-flash-streaming`，用保留的錄音補送。
- 輸入框前文：用鍵盤說話時，游標前最近 200 字給辨識參考，前 500／後 200 字給整理參考。會送到阿里雲；手機裡用一次就刪，超過 5 秒不採用。在 App 內或動作按鈕錄音不帶。設定可關。
- 整理：百煉 OpenAI 相容 endpoint，`qwen3.8-flash`，串流輸出。拿到的是辨識服務回傳的原文（可能是簡體），依整句和前後文修正同音錯字；自訂整理規則時也會附上這一段（`RefineClient.corrections`）。結果和原文差太多（例如回答了問題）就不用，留逐字稿，門檻在 `Shared/RefineGuard.swift`。自訂規則可能就是要改寫，所以不做這項比對。
- 個人詞彙表：當 ASR 熱詞（使用者的寫法加簡體寫法，最多 2000 個），也給整理模型參考。邊講邊出的字和逐字稿轉繁體後，會換回詞彙表裡的寫法（`Shared/Spelling.swift`）。
- 歷史只存文字（本機），不存音檔。
- 用量與費用：設定 → 用量與費用。用阿里雲回傳的 token 乘上 `Shared/UsageStore.swift` 裡的單價，沒回傳才估算並標示；只存數字、模型名稱和時間。
- 動作按鈕入口：綁「語音輸入」捷徑，結果進剪貼簿。
- 離開就停：換輸入法、收鍵盤、換輸入框、換 App、鎖定螢幕或切分頁，都會停止收音和上傳；連續 60 秒沒有新的字也會停。已講的內容照常整理並存進歷史，離開後不會再插入文字。鍵盤行程被系統直接關掉時，主 App 3 秒沒收到鍵盤報到就停。待命開關不變。

### 鍵盤怎麼用

- 黃色整塊是說話鍵。按下變黑、出現跟著音量起伏的聲波，再點一下上方的黑色區域就結束；字寫好後縮回麥克風。
- 聆聽中下排按鍵留在原位：刪除、按住連刪、標點、換行都能用，不會中斷錄音。換行鍵是「傳送」「搜尋」這類動作時，聆聽中不能按；復原也要等講完。
- 聆聽中改過的字以畫面為準，之後講的接在游標後面。按刪除時，按下之前講、還沒出現的字不再補上；按標點或換行時，會補在標點前面。按下之後講的都會留著。做法是從那一刻重新開一條辨識（`RecordingEngine.edit`），所以更新、斷線重送和整理都不會把刪掉的字帶回來。
- 停頓不會加標點：伺服器因為停頓補的「。」「，」「、」會拿掉，接著講就直接接下去，整段最後也不加；兩邊都是英文或數字時空一格。「？」「！」、同一句中間的標點和自己按的標點保留（`Shared/SpokenText.swift` 的 `Pauses`）。沒有送 `max_sentence_silence`：調長之後停頓會落在同一句裡，反而分不出哪個標點是停頓造成的。
- 刪除：點幾下刪幾個字。按住會連續刪，約一秒後改成一次一小段，放開就停；只刪游標前面的字。
- 復原：一步步退回講進去的整句、按住刪掉的那一段、刪字、標點、換行。拿掉整句後，右上角可以「放回逐字稿」。
- 復原前會先核對游標前的文字還是自己改完的樣子（`Keyboard/FieldEditor.swift`）。文字改過、換了輸入框或對話就不能復原。按住時只刪鍵盤確實讀到的字，不確定前面還有什麼就先停，再按一次可以繼續。
- 句尾已經是，。？時再按標點會直接換掉。

### 鍵盤直接錄音

- iOS 沒有讓鍵盤直接使用麥克風的正式做法。這裡用的是 `WKWebView` 加 `getUserMedia`，Raycast 在 2026-11 先採用。做法參考 [stephancill/ios-keyboard-dictation](https://github.com/stephancill/ios-keyboard-dictation)（MIT），授權全文在 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。**系統更新後可能失效**，封閉模式（Lockdown Mode）下也不能用。
- 需要「允許完整取用」，而且主 App 要先取得過麥克風權限。不需要新的 App ID 能力或描述檔。
- 網頁是寫在 `Keyboard/WebMicrophone.swift` 裡的固定內容，不連任何網站，也拿不到 API Key。Key 由鍵盤行程從共用的 Keychain 讀取，只放在連線的標頭裡。
- 只有錄音時才開麥克風。結束或離開就關；1 秒後還沒關掉就把整頁拿掉；鍵盤 3 秒沒有回應，頁面也會自己關。
- 5 秒內開不了麥克風，鍵盤會改請你開待命；下次打開鍵盤再試一次。
- 鍵盤被系統直接關掉時，已經辨識出來的字會在下次打開鍵盤或 App 時存進歷史；還沒辨識的聲音救不回來。
- 設定 → 鍵盤錄音紀錄：看得出是權限、收音、連線還是記憶體的問題。只存在手機，沒有說話內容。

## 檢查

`UI check` 每次推到 PR 都會在模擬器跑：真的鍵盤、真的錄音引擎、假的辨識伺服器，再拍下所有畫面。PR 貼上 `quick-check` 標籤時只跑鍵盤編輯、轉場和畫面；拿掉標籤會自動跑完整檢查。**上傳 TestFlight 前要以完整檢查為準。**

## 一、建 repo 推程式碼

1. GitHub 建一個 **public** repo（public 的 macOS runner 免費無上限）。
2. 把本專案全部檔案推上去：
   ```bash
   git init && git add . && git commit -m "voice input app"
   git remote add origin https://github.com/<你的帳號>/<repo>.git
   git push -u origin main
   ```

## 二、GitHub Actions 編譯 IPA

1. repo 頁面 → **Actions** → **Build unsigned IPA** → **Run workflow**。
2. 等 macOS runner 跑完（編譯約 5–10 分鐘，尖峰可能排隊）。
3. 進該次 run 下載 artifact **VoiceInput-unsigned-ipa**，解壓得到 `VoiceInput-unsigned.ipa`。

## 三、SideStore 簽名安裝

1. iPhone 裝好 SideStore（首次需電腦配對，之後 Wi-Fi 重簽）。
2. 把 IPA 傳到 iPhone（AirDrop / 檔案 App），用 SideStore 開啟安裝，免費 Apple ID 簽名。
3. **7 天要重簽一次**（SideStore 內按 refresh，建議開自動刷新）。免費簽名同時最多 3 個 App，本 App 含鍵盤擴充算 1 個。

## 四、阿里雲百煉開通與取 key

1. 到 [阿里雲百煉（Model Studio）](https://bailian.console.aliyun.com/) 開通服務。台灣建議選**新加坡區域**（延遲較低），注意 key 與區域綁定，App 設定頁區域要選對應的。
2. 主控台 → API-KEY → 建立 key，複製 `sk-...`。
3. 確認已開通模型：`qwen-audio-3.1-asr-flash-message`（語音辨識）、`qwen-audio-3.1-asr-flash-streaming`（備用的語音辨識）與 `qwen3.8-flash`（文字生成）。新加坡區新帳號通常有免費額度。
4. 打開本 App → 設定 → 貼上 key（ASR 與 LLM 可共用同一把）→ 儲存。

## 五、啟用鍵盤

1. iPhone **設定 → 一般 → 鍵盤 → 鍵盤 → 新增鍵盤** → 選「免拍字鍵盤」。
2. 點進「免拍字鍵盤」→ 開啟 **允許完整取用權限**（收音、讀上下文、跟主 App 溝通都需要）。
3. 打開主 App → 說話頁 → 允許使用麥克風。
4. 到任何輸入框切換到免拍字鍵盤，點一下麥克風開始講話，再點一下結束。

先在主 App 說話頁講幾句，確認 key 通、看延遲數字，再用鍵盤。

## 費用估計

- ASR：百煉 3.1 系列按 token 計費（音訊約每秒 12 個），輸入框前文估計也會算進輸入；整理 LLM：qwen3.8-flash 每百萬 token 輸入約 US$0.15 / 輸出 US$0.47（國際區，2026-12 查證，實際以官網為準）。
- 一般用量（每天講 100 句、每句 10 秒）合計約 **每天台幣 1 元上下**。

## 已知限制

- **7 天重簽**：免費 Apple ID 簽名的宿命，SideStore 自動刷新可緩解。
- **橘點常亮**：只有待命模式會這樣。待命時麥克風 session 常駐，系統橘色指示燈會亮，Siri 可能被佔用。不用時在主 App 關掉待命。
- **session 被系統回收**：iOS 記憶體壓力下主 App 可能被殺，鍵盤會顯示「開啟待命」，點一下就會打開主 App 並自動開啟，再回到原本的 App 即可。
- **銀行類 App**：禁用第三方鍵盤的欄位（密碼欄位也會自動切回系統鍵盤），無解，用動作按鈕+剪貼簿繞。
- **Keychain sharing**：免費簽名重簽時 keychain access group 可能被剝除，這時 key 會改存在 App Group 容器（明文、沙盒隔離）。Keychain 能用時不留明文。自用可接受；介意請改付費開發者帳號簽名並移除 fallback。
- **App Group**：同理，免費簽名下 App Group entitlement 由 SideStore 重寫，一般可用；若鍵盤與主 App 溝通異常，先檢查這裡。
- 噪音環境：預設只靠辨識模型本身的抗噪，沒有開 iOS 的降噪。設定裡的「降噪（實驗）」會開啟系統語音處理，可能壓低其他聲音、較耗電。兩者都不會認聲音，旁邊有人說話或唱歌還是可能被辨識進去。
