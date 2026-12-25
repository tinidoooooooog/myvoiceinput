import AVFoundation
import Foundation
import UIKit

/// 背景錄音引擎（Wispr 式繞法核心）：
/// 主 App 維持 AVAudioSession + AVAudioEngine 常駐，鍵盤擴充透過
/// Darwin notification 觸發開始/停止。待命時麥克風開著但音訊直接丟棄
/// （橘點常亮是這個架構的代價）。心跳讓鍵盤知道引擎還活著。
final class RecordingEngine: NSObject, ObservableObject {
    static let shared = RecordingEngine()

    @Published var standbyOn = false
    @Published var isRecording = false
    @Published var state = DictationState()
    @Published private(set) var micPermission = AVAudioApplication.shared.recordPermission
    /// 0...1，不用 @Published：波形自己逐格讀，不必讓整個畫面重算。
    private(set) var level: Float = 0
    /// 動作按鈕模式：這次的結果已經自動放進剪貼簿。
    @Published private(set) var autoCopied = false

    private let engine = AVAudioEngine()
    private var asr: QwenASRClient?
    /// 音訊執行緒與主執行緒共用的資料，只在 audioQueue 上存取。
    private let audioQueue = DispatchQueue(label: "voiceinput.audio")
    private var sink: QwenASRClient?   // 非 nil 才收音；待命時丟棄
    private var pcmBuffer = Data()
    private var retainedPCM = Data()   // 完整錄音保留，串流失敗時重送

    private var tapFormat: AVAudioFormat?
    private var lastPartialAt: TimeInterval = 0
    private var refineTask: Task<Void, Never>?
    private var heartbeatTimer: Timer?
    private var observers: [AnyObject] = []
    private var sessionID = ""
    private var resumeAfterInterruption = false
    private var retrying = false       // 正在用保留的錄音重送，最長 20 秒

    private override init() {
        super.init()
        observers.append(DarwinNotify.observe(Shared.Notify.startDictation) { [weak self] in
            DispatchQueue.main.async { self?.beginDictation() }
        })
        observers.append(DarwinNotify.observe(Shared.Notify.stopDictation) { [weak self] in
            DispatchQueue.main.async { self?.endDictation() }
        })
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
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            self.standbyOn = false
            self.startEngine()
            guard !self.standbyOn else { return }
            self.stopEngine()
        }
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
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: Self.sessionOptions)
            try session.setPreferredSampleRate(16000)
            try session.setActive(true)
        } catch {
            publishError("音訊 session 啟動失敗：\(error.localizedDescription)")
            return
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000, channels: 1,
                                               interleaved: true),
              let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            publishError("音訊格式轉換器建立失敗")
            return
        }
        tapFormat = inputFormat
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handleBuffer(buffer, converter: conv)
        }
        engine.prepare()
        do {
            try engine.start()
            standbyOn = true
            startHeartbeat()
        } catch {
            publishError("錄音引擎啟動失敗：\(error.localizedDescription)")
        }
    }

    private func stopEngine() {
        if isRecording { endDictation() }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        standbyOn = false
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
        SharedStore.audioLevel = new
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
    private func handleBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let ratio = 16000.0 / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                         frameCapacity: capacity) else { return }
        var fed = false
        var convError: NSError?
        converter.convert(to: out, error: &convError) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard convError == nil, out.frameLength > 0,
              let channel = out.int16ChannelData else { return }
        let bytes = Data(bytes: channel[0], count: Int(out.frameLength) * 2)
        let loudness = Self.level(of: channel[0], count: Int(out.frameLength))
        ingest(bytes, loudness: loudness)
    }

    func ingest(_ bytes: Data, loudness: Float) {
        audioQueue.async {
            guard let sink = self.sink else { return }  // 待命時丟棄
            self.pcmBuffer.append(bytes)
            self.retainedPCM.append(bytes)
            // 3200 bytes = 100ms @16kHz PCM16 mono
            while self.pcmBuffer.count >= 3200 {
                sink.sendAudio(Data(self.pcmBuffer.prefix(3200)))
                self.pcmBuffer.removeFirst(3200)
            }
            DispatchQueue.main.async {
                if self.isRecording { self.updateLevel(loudness) }
            }
        }
    }

    // MARK: - 聽寫流程
    func beginDictation() {
        guard !isRecording else { return }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            withPermission { self.beginDictation() }
            return
        }
        if !standbyOn { startEngine() }
        guard standbyOn else { return }
        startSession()
    }

    func startSession() {
        sessionID = UUID().uuidString
        lastPartialAt = 0
        retrying = false
        autoCopied = false
        refineTask = nil   // 上一句還在整理就讓它跑完，不取消
        var s = DictationState()
        s.phase = .recording
        s.sessionID = sessionID
        publish(s)

        let client = QwenASRClient()
        client.onPartial = { [weak self, weak client] text in
            DispatchQueue.main.async {
                // 按結束之後還會收到最後幾個字，收尾期間也要繼續收
                guard let self, self.asr === client,
                      self.state.phase == .recording || self.state.phase == .finalizing else { return }
                self.lastPartialAt = Date().timeIntervalSince1970
                var st = self.state
                st.partialText = text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
                self.publish(st)
            }
        }
        client.onFinal = { [weak self, weak client] transcript in
            DispatchQueue.main.async {
                guard let self, self.asr === client else { return }
                self.handleFinal(transcript)
            }
        }
        client.onError = { [weak self, weak client] msg in
            DispatchQueue.main.async {
                // 已經拿到逐字稿之後才斷線，不影響結果
                guard let self, self.asr === client, !self.retrying,
                      self.state.phase == .recording || self.state.phase == .finalizing else { return }
                let pcm = self.audioQueue.sync { () -> Data in
                    self.sink = nil
                    return self.retainedPCM
                }
                // 串流失敗：用保留的完整錄音重送一次，不讓文字消失
                if !pcm.isEmpty {
                    self.isRecording = false
                    var st = self.state; st.phase = .finalizing
                    if st.stopAt == 0 { st.stopAt = Date().timeIntervalSince1970 }
                    self.publish(st)
                    self.updateLevel(0)
                    self.retrying = true
                    let sid = self.sessionID
                    QwenASRClient.transcribeOnce(pcm: pcm) { [weak self] text in
                        // 重送期間原本的連線可能已經補上結果
                        guard let self, self.sessionID == sid, self.state.phase == .finalizing else { return }
                        if let text, !text.isEmpty { self.handleTranscript(text) } else { self.publishError(msg) }
                    }
                } else {
                    self.isRecording = false
                    self.publishError(msg)
                }
            }
        }
        asr = client
        isRecording = true
        audioQueue.sync {
            pcmBuffer.removeAll()
            retainedPCM.removeAll()
            sink = client
        }
        client.start()
    }

    func endDictation() {
        guard isRecording else { return }
        isRecording = false
        updateLevel(0)
        audioQueue.sync {
            if !pcmBuffer.isEmpty { sink?.sendAudio(pcmBuffer) }
            pcmBuffer.removeAll()
            sink = nil
        }
        var s = state
        s.phase = .finalizing
        s.stopAt = Date().timeIntervalSince1970
        publish(s)
        // 靜音尾巴 300ms 幫伺服器判定句子結束，final 回得更快
        asr?.sendAudio(Data(count: 9600))
        asr?.finish()
        settle(sessionID)
    }

    /// 等最後幾個字：正式結果一到就用；太慢時，等即時文字停止變動再往下走。
    private func settle(_ sid: String) {
        guard sessionID == sid, !retrying, state.phase == .finalizing else { return }
        let now = Date().timeIntervalSince1970
        let quiet = now - max(state.stopAt, lastPartialAt)
        // 有整理的話，先送去整理，正式結果晚到再更正；不整理就沒有更正的機會，多等一下
        let enough = Settings.refineEnabled ? 0.8 : 3
        if state.partialText.isEmpty, now - state.stopAt > 15 {
            // 真的沒說話時伺服器會回空的結果；等到這時候都沒消息是連線卡住，用錄音重送
            asr?.onError?("網路太慢，再說一次")
        } else if !state.partialText.isEmpty, quiet >= enough || now - state.stopAt > 4 {
            handleTranscript(state.partialText)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.settle(sid) }
        }
    }

    /// 逐字稿預設繁體：簡轉繁（不改用語，用語交給整理模型）
    private static func normalized(_ text: String) -> String {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? raw
    }

    private func handleFinal(_ transcript: String) {
        let text = Self.normalized(transcript)
        if state.phase == .refining, !text.isEmpty, text != state.transcript {
            // 剛才先用即時文字去整理，正式結果比較完整，改用它重新整理
            var s = state
            s.transcript = text
            publish(s)
            refine(text)
        } else {
            handleTranscript(text.isEmpty ? state.partialText : text)
        }
    }

    private func handleTranscript(_ transcript: String) {
        guard state.phase == .finalizing || state.phase == .recording else { return }
        let text = Self.normalized(transcript)
        guard !text.isEmpty else {
            asr = nil
            publishError("沒聽到內容，再說一次")
            return
        }
        var s = state
        s.transcript = text
        s.transcriptAt = Date().timeIntervalSince1970
        s.phase = .transcript
        publish(s)
        if Shared.defaults.bool(forKey: Shared.Key.clipboardMode) { UIPasteboard.general.string = text }

        guard Settings.refineEnabled else {
            finishSession(transcript: text, refined: text)
            return
        }
        s.phase = .refining
        publish(s)
        refine(text)
    }

    private func refine(_ transcript: String) {
        let sid = sessionID
        refineTask?.cancel()
        refineTask = Task { @MainActor in
            var refined = ""
            var failure = ""
            do {
                refined = try await RefineClient.refine(
                    transcript: transcript,
                    contextBefore: SharedStore.contextBefore,
                    contextAfter: SharedStore.contextAfter,
                    vocabulary: SharedStore.vocabulary
                ) { _ in }
                if refined.isEmpty { failure = "整理結果是空的" }
            } catch {
                failure = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            guard self.sessionID == sid else {
                // 下一句已經開始錄：這句照樣進歷史，並通知鍵盤補換
                SharedStore.appendHistory(transcript: transcript, refined: failure.isEmpty ? refined : transcript)
                if failure.isEmpty { SharedStore.addLateRefined(sessionID: sid, text: refined) }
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
        SharedStore.appendHistory(transcript: transcript, refined: refined)
        if Shared.defaults.bool(forKey: Shared.Key.clipboardMode) {
            UIPasteboard.general.string = refined
            autoCopied = true
            Shared.defaults.set(false, forKey: Shared.Key.clipboardMode)
        }
        asr = nil
    }

    private func publish(_ s: DictationState) {
        state = s
        SharedStore.saveState(s)
    }

    private func publishError(_ msg: String) {
        var s = state
        s.phase = .error
        s.errorMessage = msg
        Shared.defaults.set(false, forKey: Shared.Key.clipboardMode)
        publish(s)
    }
}
