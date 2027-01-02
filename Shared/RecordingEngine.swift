import AVFoundation
import Foundation
import UIKit

/// 錄音、辨識、整理的流程。
/// 鍵盤擴充不能自己開麥克風，所以由主 App 維持 AVAudioSession + AVAudioEngine 常駐，鍵盤透過
/// Darwin notification 觸發開始/停止。待命時麥克風開著但音訊直接丟棄
/// （橘點常亮是這個架構的代價）。心跳讓鍵盤知道引擎還活著。
/// 鍵盤直接錄音時，同一套流程跑在鍵盤行程裡（role 是 keyboard），收音改由 WebMicrophone 提供。
final class RecordingEngine: NSObject, ObservableObject {
    enum Role { case app, keyboard }
    enum Source { case keyboard, app, action }

    /// 一次錄音怎麼結束的。每次錄音一份，下一句開始後，上一句的收尾仍用自己的。
    private final class Ending {
        enum Reason { case left, silence }
        let id: String
        var auto: Reason?          // nil 是使用者自己按的
        var left = false           // 按了結束，但結果出來前就離開輸入框
        var copies = false         // 動作按鈕：結果放進剪貼簿
        var finishing = false      // 已停止收音，結果還沒存好
        var release: () -> Void = {}
        init(id: String) { self.id = id }
    }
    private enum Outcome: Int { case saved, silent, failed }

    @Published var standbyOn = false
    @Published var isRecording = false
    @Published var state = DictationState()
    @Published private(set) var micPermission = AVAudioApplication.shared.recordPermission
    /// 0...1，不用 @Published：波形自己逐格讀，不必讓整個畫面重算。
    private(set) var level: Float = 0
    /// 動作按鈕模式：這次的結果已經自動放進剪貼簿。
    @Published private(set) var autoCopied = false
    /// 降噪有沒有真的開起來；失敗時退回一般收音，畫面要講清楚。
    @Published private(set) var noiseReductionOn = false
    @Published private(set) var noiseReductionFailed = false

    private let role: Role
    private lazy var engine = AVAudioEngine()   // 鍵盤行程不能用，也不會建立
    private var asr: QwenASRClient?
    /// 音訊執行緒與主執行緒共用的資料，只在 audioQueue 上存取。
    private let audioQueue = DispatchQueue(label: "voiceinput.audio")
    private var collecting = false     // 錄音中才留聲音；待命時丟棄
    private var sink: QwenASRClient?   // 斷線重連的空檔是 nil，聲音照樣留著
    private var pcmBuffer = Data()
    private var retainedPCM = Data()   // 完整錄音保留，串流失敗時重送

    private(set) var tapFormat: AVAudioFormat?
    private var lastPartialAt: TimeInterval = 0
    private var refineTask: Task<Void, Never>?
    private var heartbeatTimer: Timer?
    private var observers: [AnyObject] = []
    private(set) var sessionID = ""
    private var resumeAfterInterruption = false
    private var request = ASRRequest.fallback
    private var context: InputContext?
    private var reconnects = 0
    private var lastFailure = ""
    private var retrying = false       // 正在用保留的錄音重送，每次最快 10 倍速，15 秒沒有進展就放棄
    private var heardSoFar = ""        // 即時文字的原文，還沒轉繁體；手動改過的話，是改過之後新講的這一段
    private var spoken = SpokenText()  // 聆聽中手動改過、已經定下來的部分
    private var closing: [Int: (client: QwenASRClient?, sound: Data)] = [:]   // 標點前還在等正式結果的段落
    private var lastPart = 0
    private var afterClosing: (() -> Void)?
    private var cutBytes = 0           // 已經切走的段落有多長，算費用的秒數用
    private var hasVoice = false       // 這一段有沒有像說話的聲音
    private var asrDone = false        // 正式結果到了，或確定不會來
    private var restartAfterDictation = false

    @Published private(set) var source = Source.app
    private var ending = Ending(id: "")
    private var watchdog: Timer?
    private var startedAt: TimeInterval = 0    // 開機後秒數
    private var lastWordAt: TimeInterval = 0
    /// 這麼久沒有辨識到新的字就自動結束；測試會調短。
    var silenceLimit: TimeInterval = 60
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// 開關麥克風的實作；測試 App 會換成假的。回傳錯誤訊息，nil 是成功。
    lazy var openMicrophone: (_ noiseReduction: Bool) -> String? = { [unowned self] in
        self.startAudio(noiseReduction: $0)
    }
    lazy var closeMicrophone: () -> Void = { [unowned self] in
        self.engine.inputNode.removeTap(onBus: 0)
        self.engine.stop()
    }

    /// App 是不是在背景、請系統晚點再暫停（回傳的 closure 是「可以了」）。App 和鍵盤擴充的做法不同。
    var isInBackground: () -> Bool = { false }
    var keepAwake: () -> () -> Void = { {} }

    init(role: Role) {
        self.role = role
        super.init()
        guard role == .app else { return }
        observers.append(DarwinNotify.observe(Shared.Notify.startDictation) { [weak self] in
            DispatchQueue.main.async { self?.beginDictation(context: SharedStore.takeContext(), source: .keyboard) }
        })
        observers.append(DarwinNotify.observe(Shared.Notify.stopDictation) { [weak self] in
            DispatchQueue.main.async { self?.endDictation() }
        })
        observers.append(DarwinNotify.observe(Shared.Notify.leaveDictation) { [weak self] in
            DispatchQueue.main.async { self?.keyboardLeft() }
        })
        observers.append(DarwinNotify.observe(Shared.Notify.editDictation) { [weak self] in
            DispatchQueue.main.async { self?.takeEdits() }
        })
        // 進背景才算離開 App：換 App、回主畫面、鎖定螢幕。
        // 控制中心和系統提示只會讓 App 暫時不活躍（willResignActive），不看那個
        NotificationCenter.default.addObserver(
            self, selector: #selector(enteredBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(interrupted(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(configurationChanged),
            name: .AVAudioEngineConfigurationChange, object: engine)
    }

    /// 接上或拔掉耳機時系統會停掉引擎，取樣率也可能變。重裝收音並接著錄，不讓鍵盤以為還能用。
    @objc private func configurationChanged() {
        DispatchQueue.main.async {
            guard self.standbyOn else { return }
            if self.engine.isRunning, self.engine.inputNode.outputFormat(forBus: 0) == self.tapFormat { return }
            self.restartEngine()
        }
    }

    private func restartEngine() {
        closeMicrophone()
        standbyOn = false
        startEngine()
        if !standbyOn { stopEngine() }
    }

    /// 設定改了降噪：待命中就重開收音；正在錄音就等這句講完，不打斷。
    func noiseReductionChanged() {
        guard standbyOn else { noiseReductionFailed = false; return }
        if isRecording { restartAfterDictation = true } else { restartEngine() }
    }

    // MARK: - 麥克風權限
    func refreshPermission() {
        micPermission = AVAudioApplication.shared.recordPermission
    }

    private func withPermission(_ action: @escaping () -> Void) {
        refreshPermission()
        switch micPermission {
        case .granted:
            action()
        case .undetermined:
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    self?.refreshPermission()
                    if granted { action() }
                }
            }
        default:
            publishError("還沒允許使用麥克風")
        }
    }

    func requestPermission() { withPermission {} }

    /// 來電、Siri 會停掉引擎。立刻停止心跳，鍵盤才不會顯示可以說話；結束後自動恢復待命。
    @objc private func interrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        DispatchQueue.main.async {
            switch type {
            case .began:
                guard self.standbyOn else { return }
                self.endAutomatically(.left)
                self.stopEngine()
                self.resumeAfterInterruption = true
            case .ended:
                guard self.resumeAfterInterruption else { return }
                self.startEngine()
            @unknown default:
                break
            }
        }
    }

    // MARK: - 待命模式（鍵盤要用之前，先在主 App 開啟）
    func setStandby(_ on: Bool) {
        if on {
            guard !standbyOn else { return }
            withPermission { self.startEngine() }
        } else {
            stopEngine()
        }
    }

    private func startEngine() {
        resumeAfterInterruption = false
        let wanted = Settings.noiseReduction
        var problem = openMicrophone(wanted)
        noiseReductionOn = wanted && problem == nil
        noiseReductionFailed = wanted && problem != nil
        if noiseReductionFailed {
            closeMicrophone()
            problem = openMicrophone(false)
        }
        if let problem {
            publishError(problem)
            return
        }
        standbyOn = true
        startHeartbeat()
    }

    func startAudio(noiseReduction: Bool) -> String? {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: Self.sessionOptions)
            try session.setPreferredSampleRate(16000)
            try session.setActive(true)
        } catch {
            return "音訊 session 啟動失敗：\(error.localizedDescription)"
        }

        let input = engine.inputNode
        // 只能在引擎停止時切換，而且會改變收音格式，所以要在讀格式之前做
        if input.isVoiceProcessingEnabled != noiseReduction {
            do {
                try input.setVoiceProcessingEnabled(noiseReduction)
            } catch {
                return "降噪切換失敗：\(error.localizedDescription)"
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000, channels: 1,
                                               interleaved: true),
              // 降噪開啟後可能變成好幾個聲道，只取第一個（處理過的人聲）
              let sourceFormat = noiseReduction
                ? AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1) : inputFormat,
              !noiseReduction || (inputFormat.commonFormat == .pcmFormatFloat32 && !inputFormat.isInterleaved),
              let conv = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return "音訊格式轉換器建立失敗"
        }
        tapFormat = inputFormat
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let mono = noiseReduction ? Self.firstChannel(of: buffer) : buffer,
                  let audio = Self.convert(mono, with: conv) else { return }
            self.ingest(audio.bytes, loudness: audio.loudness)
        }
        engine.prepare()
        do {
            try engine.start()
            return nil
        } catch {
            return "錄音引擎啟動失敗：\(error.localizedDescription)"
        }
    }

    private func stopEngine() {
        restartAfterDictation = false
        if isRecording { endDictation() }
        closeMicrophone()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        standbyOn = false
        noiseReductionOn = false
        resumeAfterInterruption = false
        heartbeatTimer?.invalidate()
        SharedStore.stopBeat()
        updateLevel(0)
    }

    private static var sessionOptions: AVAudioSession.CategoryOptions {
        // Xcode 26 才有新名稱，舊版 Xcode 要用原本的
        #if compiler(>=6.2)
        [.defaultToSpeaker, .allowBluetoothHFP]
        #else
        [.defaultToSpeaker, .allowBluetooth]
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    func previewLevel(_ new: Float) { level = new }
    #endif

    private func updateLevel(_ new: Float) {
        level = new
        if role == .app { SharedStore.audioLevel = new }
    }

    /// 說話約在 -45 到 -12 dBFS 之間，換算成 0...1 給波形用。
    private static func level(of samples: UnsafePointer<Int16>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            let v = Float(samples[i]) / 32768
            sum += v * v
        }
        let db = 10 * log10(max(sum / Float(count), 1e-10))
        return min(max((db + 45) / 33, 0), 1)
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        SharedStore.beat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            SharedStore.beat()
        }
    }

    // MARK: - 音訊處理：轉 16kHz mono PCM16，約 100ms 一包送 ASR
    static func convert(_ buffer: AVAudioPCMBuffer,
                        with converter: AVAudioConverter) -> (bytes: Data, loudness: Float)? {
        let ratio = 16000.0 / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                         frameCapacity: capacity) else { return nil }
        var fed = false
        var convError: NSError?
        converter.convert(to: out, error: &convError) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard convError == nil, out.frameLength > 0,
              let channel = out.int16ChannelData else { return nil }
        return (Data(bytes: channel[0], count: Int(out.frameLength) * 2),
                level(of: channel[0], count: Int(out.frameLength)))
    }

    static func firstChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.format.channelCount > 1 else { return buffer }
        guard let source = buffer.floatChannelData,
              let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let target = mono.floatChannelData else { return nil }
        mono.frameLength = buffer.frameLength
        target[0].update(from: source[0], count: Int(buffer.frameLength))
        return mono
    }

    func ingest(_ bytes: Data, loudness: Float) {
        audioQueue.async {
            guard self.collecting else { return }  // 待命時丟棄
            self.retainedPCM.append(bytes)
            if let sink = self.sink {
                self.pcmBuffer.append(bytes)
                // 3200 bytes = 100ms @16kHz PCM16 mono
                while self.pcmBuffer.count >= 3200 {
                    sink.sendAudio(Data(self.pcmBuffer.prefix(3200)))
                    self.pcmBuffer.removeFirst(3200)
                }
            }
            DispatchQueue.main.async {
                guard self.isRecording else { return }
                if loudness > 0.03 { self.hasVoice = true }
                self.updateLevel(loudness)
            }
        }
    }

    // MARK: - 聽寫流程
    /// context 只有鍵盤開始的錄音才有；App 內和動作按鈕不帶，免得送出別的輸入框的文字。
    func beginDictation(context: InputContext? = nil, source: Source = .app) {
        guard !isRecording else { return }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            withPermission { self.beginDictation(context: context, source: source) }
            return
        }
        if !standbyOn { startEngine() }
        guard standbyOn else { return }
        startSession(context: context, source: source)
    }

    func startSession(context: InputContext? = nil, source: Source = .app) {
        // 上一句的正式結果還沒到就開始下一句：上一句改在背後收完，不丟掉
        if ending.finishing, !asrDone || !closing.isEmpty { finishInBackground() }
        self.source = source
        sessionID = UUID().uuidString
        ending = Ending(id: sessionID)
        ending.copies = source == .action
        startedAt = uptime
        lastWordAt = startedAt
        self.context = context
        request = ASRRequest(model: Settings.asrModel, context: context?.before ?? "")
        lastPartialAt = 0
        reconnects = 0
        lastFailure = ""
        retrying = false
        asrDone = false
        autoCopied = false
        heardSoFar = ""
        spoken = SpokenText()
        for part in closing.values { part.client?.cancel() }
        closing = [:]
        afterClosing = nil
        cutBytes = 0
        hasVoice = false
        refineTask = nil   // 上一句還在整理就讓它跑完，不取消
        var s = DictationState()
        s.phase = .recording
        s.sessionID = sessionID
        s.asrModel = request.model
        publish(s)

        isRecording = true
        audioQueue.sync {
            retainedPCM.removeAll()
            collecting = true
        }
        connect()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkStillWanted() }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    // MARK: - 聆聽中手動改字

    /// 待命時鍵盤在另一個行程，改了什麼寫在共用的地方。
    private func takeEdits() {
        guard role == .app, source == .keyboard, isRecording else { return }
        SharedStore.edits.forEach(edit)
    }

    /// 鍵盤改了輸入框裡的字。從這一刻起重新開一條辨識，所以不管之後怎麼更新、斷線或整段重送，
    /// 都只和改過之後的聲音有關：刪掉的字不會回來，之後講的也不會少。
    /// - 刪除：以輸入框為準，按下之前講、還沒出現的字不再補上。
    /// - 標點、換行：按下之前講、還沒出現的字照樣補上，補在標點前面。
    func edit(_ edit: SpokenEdit) {
        guard isRecording, edit.number > state.edits else { return }
        state.edits = edit.number
        lastWordAt = uptime
        if let before = edit.before { context?.before = before }
        let heard = Spelling.written(heardSoFar)
        if edit.mark.isEmpty {
            spoken.keep(edit.kept, raw: heardSoFar, text: heard)
            closing.values.forEach { $0.client?.cancel() }
            closing = [:]
            if edit.cuts {
                asr?.cancel()
                _ = cut()
                connect()
            }
        } else {
            lastPart += 1
            let id = lastPart, client = asr
            spoken.close(id, raw: heardSoFar, text: heard, mark: edit.mark)
            let sound = cut()
            closing[id] = (client, sound)
            connect()
            if client == nil {
                recognizeAgain(id)   // 正在斷線
            } else {
                client?.sendAudio(Data(count: 9600))
                client?.finish()
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak client] in
                    guard let client, self?.closing[id]?.client === client else { return }
                    self?.recognizeAgain(id)
                }
            }
        }
        publishPartial()
    }

    /// 之後的聲音算新的一段。回傳之前還沒定稿的聲音。
    private func cut() -> Data {
        let sound = audioQueue.sync { () -> Data in
            if !pcmBuffer.isEmpty { sink?.sendAudio(pcmBuffer) }
            pcmBuffer.removeAll()
            sink = nil
            let sound = retainedPCM
            retainedPCM = Data()
            return sound
        }
        cutBytes += sound.count
        heardSoFar = ""
        hasVoice = false
        reconnects = 0
        if let context, !request.basic {
            request = ASRRequest(model: request.model, context: context.before + spoken.line(raw: "", text: "").text)
        }
        return sound
    }

    /// 標點前的那一段斷線或等太久：用留著的聲音重送，再不行就留畫面上的字。
    private func recognizeAgain(_ id: Int) {
        guard let sound = closing[id]?.sound else { return }
        closing[id]?.client?.cancel()
        closing[id]?.client = nil
        QwenASRClient.transcribeOnce(pcm: sound, request: request) { [weak self] text in
            guard let self, self.closing[id] != nil else { return }
            if let text { return self.partDone(id, text) }
            QwenASRClient.transcribeOnce(pcm: sound, request: .fallback) { [weak self] in self?.partDone(id, $0 ?? "") }
        }
    }

    private func partDone(_ id: Int, _ heard: String) {
        guard closing.removeValue(forKey: id) != nil else { return }
        let raw = Self.trimmed(heard)
        spoken.update(id, raw: raw, text: Spelling.written(raw), done: true)
        if state.phase == .recording || state.phase == .finalizing { publishPartial() }
        guard closing.isEmpty, let next = afterClosing else { return }
        afterClosing = nil
        next()
    }

    private func publishPartial() {
        var s = state
        s.partialText = spoken.line(raw: heardSoFar, text: Spelling.written(heardSoFar)).text
        s.hasNew = !heardSoFar.isEmpty
        publish(s)
    }

    // MARK: - 自動結束

    func actionButtonPressed() {
        if isRecording {
            endDictation(copies: true)
        } else if source == .keyboard, ending.finishing, ending.auto == .left {
            // 鍵盤錄音時按：App 先跳到前景、鍵盤已經收起而停了，這一下是要結束，不是再錄一次
            ending.copies = true
        } else {
            beginDictation(source: .action)
        }
    }

    private func endAutomatically(_ reason: Ending.Reason) {
        guard isRecording else { return }
        ending.auto = reason
        state.left = reason == .left
        endDictation()
    }

    /// 離開 App 或切到別的分頁。鍵盤的錄音看的是鍵盤，不看 App 在不在前景。
    func leftApp() {
        guard source != .keyboard else { return }
        endAutomatically(.left)
    }

    @objc private func enteredBackground() { leftApp() }

    /// 鍵盤直接錄音時，收音中途被系統拿走（來電、別的 App 搶走）。和待命時來電一樣處理。
    func microphoneLost() { endAutomatically(.left) }

    func keyboardLeft() {
        guard source == .keyboard else { return }
        if isRecording { endAutomatically(.left) } else { ending.left = true }
    }

    /// 通知沒送到時的保險，錄音中每 0.5 秒看一次。
    private func checkStillWanted() {
        saveDraft()
        takeEdits()
        if role == .keyboard { RecordingLog.update(sessionID) { _ in } }   // 記下最多用了多少記憶體
        let now = uptime
        let gone: Bool
        if source == .keyboard {
            let beat = SharedStore.keyboardBeat
            gone = now - max(startedAt, beat > now ? 0 : beat) > RecordingLimit.keyboard
        } else {
            gone = isInBackground() && now - startedAt > RecordingLimit.keyboard
        }
        if gone {
            endAutomatically(.left)
        } else if now - lastWordAt > silenceLimit {
            endAutomatically(.silence)
        }
    }

    /// 結果存好或確定失敗。自動結束的留一句話，給下次看到的鍵盤或 App 顯示。
    private func close(_ ending: Ending, _ outcome: Outcome) {
        guard ending.finishing else { return }
        ending.finishing = false
        // 依序是存好了、沒聽到、失敗。大字體的鍵盤一行放得下 16 個字，超過會壓到左上角
        let texts: [String]
        switch ending.auto {
        case .left: texts = ["已自動結束，內容在歷史紀錄", "已自動結束，沒聽到內容", "已自動結束，沒辨識成功"]
        case .silence: texts = ["太久沒說話，已結束並存進歷史", "太久沒說話，已自動結束", "太久沒說話已結束，沒辨識成功"]
        case nil: texts = ending.left ? ["剛才錄的內容在歷史紀錄", "剛才沒聽到內容", "剛才錄的沒辨識成功"] : []
        }
        if !texts.isEmpty { SharedStore.saveNotice(texts[outcome.rawValue]) }
        if role == .keyboard { SharedStore.removeDraft(ending.id) }
        ending.release()
        ending.release = {}
    }

    /// 只給「上一句還沒收完就開始下一句」用：拿保留的錄音重新辨識、整理，存進歷史。
    private func finishInBackground() {
        refineTask?.cancel()
        let ending = ending, sid = sessionID, request = request, context = context
        let partial = heardSoFar
        let pcm = audioQueue.sync { retainedPCM }, seconds = Double(cutBytes + pcm.count) / 32000
        let edited = spoken, waiting = closing.sorted { $0.key < $1.key }
        Task { @MainActor in
            func recognize(_ pcm: Data) async -> String? {
                for request in request == .fallback ? [request] : [request, .fallback] {
                    let heard = await withCheckedContinuation { done in
                        QwenASRClient.transcribeOnce(pcm: pcm, request: request) { done.resume(returning: $0) }
                    }
                    if let heard { return heard }
                }
                return nil
            }
            var spoken = edited
            for (id, part) in waiting {
                let raw = Self.trimmed(await recognize(part.sound) ?? "")
                spoken.update(id, raw: raw, text: Spelling.written(raw), done: true)
            }
            let heard = await recognize(pcm)
            let heardText = Self.trimmed(heard ?? "")
            let last = heardText.isEmpty ? partial : heardText
            let line = spoken.line(raw: last, text: Spelling.written(last)), text = line.text
            guard !text.isEmpty else { return self.close(ending, heard == nil ? .failed : .silent) }
            UsageStore.shared.addSentence(id: sid, seconds: seconds, heard: true)
            var refined = ""
            if Settings.refineEnabled {
                refined = (try? await RefineClient.refine(transcript: line.raw, context: context,
                                                          vocabulary: SharedStore.vocabulary) { _ in }) ?? ""
                if !refined.isEmpty { refined = SpokenText.keepTyped(refined, from: line) }
            }
            SharedStore.appendHistory(id: sid, transcript: text, refined: refined.isEmpty ? text : refined)
            if !refined.isEmpty { SharedStore.addLateRefined(sessionID: sid, text: refined) }
            self.close(ending, .saved)
        }
    }

    /// 開一條辨識連線。錄到一半重連時，先把前面錄好的補送過去，再接著即時送。
    private func connect() {
        let client = QwenASRClient(request)
        client.onPartial = { [weak self, weak client] text in
            DispatchQueue.main.async {
                // 按結束之後還會收到最後幾個字，收尾期間也要繼續收
                guard let self, self.state.phase == .recording || self.state.phase == .finalizing else { return }
                let raw = Self.trimmed(text), old = self.state.partialText
                if let id = self.part(of: client) {
                    self.spoken.update(id, raw: raw, text: Spelling.written(raw), done: false)
                } else if self.asr === client {
                    self.lastPartialAt = Date().timeIntervalSince1970
                    self.heardSoFar = raw
                } else {
                    return
                }
                self.publishPartial()
                // 只是補標點不算新的字
                if self.state.partialText.filter({ $0.isLetter || $0.isNumber }) != old.filter({ $0.isLetter || $0.isNumber }) {
                    self.lastWordAt = self.uptime
                }
            }
        }
        client.onFinal = { [weak self, weak client] transcript in
            DispatchQueue.main.async {
                guard let self else { return }
                if let id = self.part(of: client) { return self.partDone(id, transcript) }
                guard self.asr === client else { return }
                self.handleFinal(transcript)
            }
        }
        client.onError = { [weak self, weak client] failure in
            DispatchQueue.main.async {
                guard let self else { return }
                if let id = self.part(of: client) { return self.recognizeAgain(id) }
                guard self.asr === client, !self.retrying else { return }
                self.handleFailure(failure)
            }
        }
        asr = client
        audioQueue.sync {
            var offset = 0
            while retainedPCM.count - offset >= 3200 {
                client.sendAudio(retainedPCM.subdata(in: offset..<offset + 3200))
                offset += 3200
            }
            pcmBuffer = retainedPCM.subdata(in: offset..<retainedPCM.count)
            sink = client
        }
        client.start()
    }

    private func part(of client: QwenASRClient?) -> Int? {
        client.flatMap { client in closing.first { $0.value.client === client }?.key }
    }

    private func handleFailure(_ failure: ASRFailure) {
        if state.phase == .refining, !asrDone {
            confirmTail()
            return
        }
        // 正式結果到了之後才斷線，不影響結果
        guard state.phase == .recording || state.phase == .finalizing else { return }
        lastFailure = failure.message
        if role == .keyboard { RecordingLog.failed(sessionID, .connection, "\(failure.kind)") }
        let refusedAgain = failure.kind == .rejected && request == .fallback
        if failure.kind == .rejected { useFallback() }
        guard state.phase == .recording else {
            resend()
            return
        }
        asr = nil
        audioQueue.sync { sink = nil }
        // 斷線時本來就不會有新的字，從這時重新算 60 秒；一直連不上，60 秒後照樣結束
        lastWordAt = uptime
        if failure.kind == .unauthorized {
            // 講再久也不會有結果，馬上說
            isRecording = false
            watchdog?.invalidate()
            audioQueue.sync { collecting = false }
            if role == .keyboard { closeMicrophone() }
            updateLevel(0)
            publishError(failure.message)
            return
        }
        // 使用者還在講，不打斷：聲音繼續留著，背後重連；連不上就等講完再整段重送
        guard !refusedAgain, reconnects < 3 else { return }
        let delay = failure.kind == .rejected ? 0 : 0.5 * Double(reconnects + 1)
        reconnects += 1
        let sid = sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.sessionID == sid, self.isRecording, self.asr == nil else { return }
            self.connect()
        }
    }

    private func useFallback() {
        request = .fallback
        var s = state
        s.asrModel = request.model
        s.usedFallback = true
        publish(s)
    }

    /// 用保留的完整錄音重送。原本的設定再試一次，還是不行就退回舊模型，不讓整句消失。
    private func resend() {
        retrying = true
        let pcm = audioQueue.sync { retainedPCM }
        guard !pcm.isEmpty else {
            if spoken.isEdited { return handleTranscript("") }
            publishError(lastFailure)
            return
        }
        let sid = sessionID
        QwenASRClient.transcribeOnce(pcm: pcm, request: request) { [weak self] text in
            // 重送期間原本的連線可能已經補上結果
            guard let self, self.sessionID == sid, self.state.phase == .finalizing else { return }
            if let text {
                self.asrDone = true
                self.handleTranscript(text)
            } else if self.request != .fallback {
                self.useFallback()
                self.resend()
            } else if !self.heardSoFar.isEmpty || self.spoken.isEdited {
                self.asrDone = true
                self.handleTranscript(self.heardSoFar)   // 至少留下已經聽到的
            } else {
                self.publishError(self.lastFailure)
            }
        }
    }

    /// 已經先拿即時文字去整理，正式結果卻一直沒來：可能只有前半句，用錄音重送確認一次。
    private func confirmTail() {
        guard !retrying else { return }
        retrying = true
        let pcm = audioQueue.sync { retainedPCM }
        let sid = sessionID
        QwenASRClient.transcribeOnce(pcm: pcm, request: request) { [weak self] text in
            guard let self, self.sessionID == sid, !self.asrDone else { return }
            if let text, !text.isEmpty { self.handleFinal(text) } else { self.asrDone = true }
        }
    }

    func endDictation(copies: Bool = false) {
        guard isRecording else { return }
        takeEdits()
        isRecording = false
        watchdog?.invalidate()
        let ending = ending
        if copies { ending.copies = true }
        ending.finishing = true
        // 來電等情況會同時關掉收音，App 可能馬上被系統暫停；要一點時間把結果存好
        ending.release = keepAwake()
        if role == .keyboard { closeMicrophone() }   // 待命才讓麥克風一直開著
        updateLevel(0)
        audioQueue.sync {
            if !pcmBuffer.isEmpty { sink?.sendAudio(pcmBuffer) }
            pcmBuffer.removeAll()
            sink = nil
            collecting = false
        }
        countSentence(heard: false)
        var s = state
        s.phase = .finalizing
        s.stopAt = Date().timeIntervalSince1970
        publish(s)
        if spoken.isEdited, heardSoFar.isEmpty, !hasVoice {
            // 改完字就按結束，之後沒再講話：不必等伺服器
            asr?.cancel()
            asr = nil
            asrDone = true
            handleTranscript("")
        } else if let asr {
            // 靜音尾巴 300ms 幫伺服器判定句子結束，final 回得更快
            asr.sendAudio(Data(count: 9600))
            asr.finish()
            settle(sessionID)
        } else {
            resend()   // 講到一半斷線，還沒連回來
        }
        if restartAfterDictation {
            restartAfterDictation = false
            restartEngine()
        }
    }

    /// 等最後幾個字：正式結果一到就用；太慢時，等即時文字停止變動再往下走。
    /// waited 用次數累計，不看時鐘：行程被系統暫停過的話，結果可能已經在路上，醒來不能馬上重送一次。
    private func settle(_ sid: String, waited: Double = 0) {
        guard sessionID == sid, !retrying, state.phase == .finalizing else { return }
        let now = Date().timeIntervalSince1970
        let quiet = now - max(state.stopAt, lastPartialAt)
        let heard = !heardSoFar.isEmpty
        if heard, Settings.refineEnabled, quiet >= 0.8 || waited > 4 {
            // 先送去整理省時間，正式結果到了再更正
            handleTranscript(heardSoFar)
        } else if waited > (heard ? 8 : 15) {
            // 真的沒說話時伺服器會回空的結果；等到這時候都沒消息是連線卡住，用錄音重送
            asr?.onError?(ASRFailure(kind: .connection, message: "網路太慢，再說一次"))
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.settle(sid, waited: waited + 0.1) }
        }
    }

    /// 費用統計的句數和錄音長度。同一句寫兩次只算一次，聽到內容才算一句。
    private func countSentence(heard: Bool) {
        let seconds = Double(cutBytes + audioQueue.sync { retainedPCM.count }) / 32000
        UsageStore.shared.addSentence(id: sessionID, seconds: seconds, heard: heard)
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// heard 一律是辨識服務回傳的原文。畫面、輸入框和歷史用轉好的繁體；交給 AI 整理的是原文，
    /// 先轉過的話，選錯的字它就看不出原本是什麼了。
    private func handleFinal(_ heard: String) {
        asrDone = true
        let raw = Self.trimmed(heard)
        let line = spoken.line(raw: raw, text: Spelling.written(raw))
        if state.phase == .refining, !raw.isEmpty, line.text != state.transcript {
            // 剛才先用即時文字去整理，正式結果比較完整，改用它重新整理
            var s = state
            s.transcript = line.text
            publish(s)
            refine(line)
        } else {
            handleTranscript(raw.isEmpty ? heardSoFar : raw)
        }
    }

    private func handleTranscript(_ heard: String) {
        guard state.phase == .finalizing || state.phase == .recording else { return }
        // 標點前還有一段沒等到正式結果；每一段都有時限，不會一直等
        guard closing.isEmpty else {
            afterClosing = { [weak self] in self?.handleTranscript(heard) }
            return
        }
        let raw = Self.trimmed(heard)
        let line = spoken.line(raw: raw, text: Spelling.written(raw)), text = line.text
        guard !text.isEmpty else {
            asr = nil
            publishError(Self.silentMessage, .silent)
            return
        }
        var s = state
        s.transcript = text
        s.transcriptAt = Date().timeIntervalSince1970
        s.phase = .transcript
        publish(s)
        countSentence(heard: true)
        if ending.copies { UIPasteboard.general.string = text }

        guard Settings.refineEnabled else {
            finishSession(transcript: text, refined: text)
            return
        }
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
            // 只剩手動加的標點或換行，沒有東西要整理
            s.refinedText = text
            s.phase = .refined
            publish(s)
            finishSession(transcript: text, refined: text)
            return
        }
        s.phase = .refining
        publish(s)
        refine(line)
    }

    static let silentMessage = "沒聽到內容，再說一次"

    private func refine(_ line: SpokenText.Line) {
        let sid = sessionID
        let transcript = state.transcript   // 整理失敗時留的是這份繁體
        let context = self.context
        let ending = self.ending
        let stopAt = state.stopAt
        refineTask?.cancel()
        refineTask = Task { @MainActor in
            var refined = ""
            var failure = ""
            do {
                refined = try await RefineClient.refine(
                    transcript: line.raw,
                    context: context,
                    vocabulary: SharedStore.vocabulary
                ) { _ in }
                if refined.isEmpty { failure = "整理結果是空的" } else { refined = SpokenText.keepTyped(refined, from: line) }
            } catch {
                failure = error.localizedDescription
                if self.role == .keyboard, !Task.isCancelled { RecordingLog.failed(sid, .connection, "refine") }
            }
            // 中途停頓過的話，剛才可能只先整理到前半段；正式結果還沒到就等一下再收尾，
            // 到了而且比較完整，handleFinal 會取消這次、整段重新整理
            var waited = Date().timeIntervalSince1970 - stopAt
            if waited > 8 { waited = 4 }   // 整理期間可能被暫停過，再給正式結果一點時間
            while !Task.isCancelled, !self.asrDone, self.sessionID == sid {
                waited += 0.05
                if waited > 8 { self.confirmTail() }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            guard self.sessionID == sid else {
                // 下一句已經開始錄：這句照樣進歷史，並通知鍵盤補換
                SharedStore.appendHistory(id: sid, transcript: transcript, refined: failure.isEmpty ? refined : transcript)
                if failure.isEmpty { SharedStore.addLateRefined(sessionID: sid, text: refined) }
                self.close(ending, .saved)
                return
            }
            var s = self.state
            if failure.isEmpty {
                s.refinedText = refined
                s.refinedAt = Date().timeIntervalSince1970
                s.phase = .refined
            } else {
                // 整理失敗不擋輸入：逐字稿已經插入了
                s.errorMessage = "整理失敗（已保留逐字稿）：\(failure)"
                s.phase = .transcript
            }
            self.publish(s)
            self.finishSession(transcript: transcript, refined: failure.isEmpty ? refined : transcript)
        }
    }

    private func finishSession(transcript: String, refined: String) {
        SharedStore.appendHistory(id: sessionID, transcript: transcript, refined: refined)
        if ending.copies {
            UIPasteboard.general.string = refined
            autoCopied = true
        }
        asr = nil
        close(ending, .saved)
    }

    private func publish(_ s: DictationState) {
        state = s
        // 鍵盤裡的引擎和鍵盤在同一個行程，直接讀 state 就好；共用的那份留給主 App 寫
        if role == .app { SharedStore.saveState(s) } else { saveDraft() }
    }

    /// 鍵盤隨時可能被系統關掉，已經辨識到的字先留一份，下次打開時救進歷史。
    private func saveDraft() {
        guard role == .keyboard, isRecording || ending.finishing else { return }
        SharedStore.saveDraft(id: sessionID, text: state.transcript.isEmpty ? state.partialText : state.transcript,
                              recording: isRecording)
    }

    private func publishError(_ msg: String, _ outcome: Outcome = .failed) {
        var s = state
        s.phase = .error
        s.errorMessage = msg
        publish(s)
        if role == .keyboard { SharedStore.removeDraft(sessionID) }
        close(ending, outcome)
    }
}
