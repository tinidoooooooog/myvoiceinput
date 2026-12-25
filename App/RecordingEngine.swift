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
    private var converter: AVAudioConverter?
    private var asr: QwenASRClient?
    private var pcmBuffer = Data()
    private var retainedPCM = Data()   // 完整錄音保留，串流失敗時重送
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
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000, channels: 1,
                                               interleaved: true),
              let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            publishError("音訊格式轉換器建立失敗")
            return
        }
        converter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handleBuffer(buffer)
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
    private func handleBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isRecording, let converter else { return }  // 待命時丟棄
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
        pcmBuffer.append(bytes)
        retainedPCM.append(bytes)
        let loudness = Self.level(of: channel[0], count: Int(out.frameLength))
        DispatchQueue.main.async {
            if self.isRecording { self.updateLevel(loudness) }
        }
        // 3200 bytes = 100ms @16kHz PCM16 mono
        while pcmBuffer.count >= 3200 {
            let chunk = pcmBuffer.prefix(3200)
            asr?.sendAudio(Data(chunk))
            pcmBuffer.removeFirst(3200)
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

        sessionID = UUID().uuidString
        retrying = false
        autoCopied = false
        pcmBuffer.removeAll()
        retainedPCM.removeAll()
        var s = DictationState()
        s.phase = .recording
        s.sessionID = sessionID
        publish(s)

        let client = QwenASRClient()
        client.onPartial = { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.isRecording else { return }
                var st = self.state
                st.partialText = text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
                self.publish(st)
            }
        }
        client.onFinal = { [weak self] transcript in
            DispatchQueue.main.async { self?.handleTranscript(transcript) }
        }
        client.onError = { [weak self] msg in
            DispatchQueue.main.async {
                guard let self else { return }
                // 串流失敗：用保留的完整錄音重送一次，不讓文字消失
                if !self.retainedPCM.isEmpty, self.state.phase == .recording || self.state.phase == .finalizing {
                    self.isRecording = false
                    var st = self.state; st.phase = .finalizing
                    if st.stopAt == 0 { st.stopAt = Date().timeIntervalSince1970 }
                    self.publish(st)
                    self.updateLevel(0)
                    self.retrying = true
                    let pcm = self.retainedPCM
                    QwenASRClient.transcribeOnce(pcm: pcm) { [weak self] text in
                        DispatchQueue.main.async {
                            if let text, !text.isEmpty { self?.handleTranscript(text) }
                            else { self?.publishError(msg) }
                        }
                    }
                } else {
                    self.isRecording = false
                    self.publishError(msg)
                }
            }
        }
        asr = client
        isRecording = true
        client.start()
    }

    func endDictation() {
        guard isRecording else { return }
        isRecording = false
        updateLevel(0)
        if !pcmBuffer.isEmpty {
            asr?.sendAudio(pcmBuffer)
            pcmBuffer.removeAll()
        }
        var s = state
        s.phase = .finalizing
        s.stopAt = Date().timeIntervalSince1970
        publish(s)
        // 靜音尾巴 300ms 幫伺服器判定句子結束，final 回得更快
        asr?.sendAudio(Data(count: 9600))
        asr?.finish()
        // 速度優先：ASR final 常慢 2 秒以上，600ms 沒回就用 partial 當逐字稿先走整理
        let sid = sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.sessionID == sid, self.state.phase == .finalizing,
                  !self.state.partialText.isEmpty else { return }
            self.handleTranscript(self.state.partialText)
        }
        // 一個字都還沒收到就多等一下，短句才不會被當成沒說話
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.sessionID == sid, !self.retrying,
                  self.state.phase == .finalizing else { return }
            self.handleTranscript(self.state.partialText)
        }
    }

    private func handleTranscript(_ transcript: String) {
        guard state.phase == .finalizing || state.phase == .recording else { return }
        let raw = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        // 逐字稿預設繁體：簡轉繁（不改用語，用語交給整理模型）
        let trimmed = raw.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? raw
        guard !trimmed.isEmpty else {
            asr = nil
            publishError("沒聽到內容，再說一次")
            return
        }
        var s = state
        s.transcript = trimmed
        s.transcriptAt = Date().timeIntervalSince1970
        s.phase = .transcript
        publish(s)

        let clipboardMode = Shared.defaults.bool(forKey: Shared.Key.clipboardMode)
        if clipboardMode { UIPasteboard.general.string = trimmed }

        guard Settings.refineEnabled else {
            finishSession(refined: trimmed, clipboardMode: clipboardMode)
            return
        }
        s.phase = .refining
        publish(s)
        let sid = sessionID
        Task { @MainActor in
            do {
                let refined = try await RefineClient.refine(
                    transcript: trimmed,
                    contextBefore: SharedStore.contextBefore,
                    contextAfter: SharedStore.contextAfter,
                    vocabulary: SharedStore.vocabulary
                ) { _ in }
                guard self.sessionID == sid else { return }
                guard !refined.isEmpty else {
                    throw NSError(domain: "Refine", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "整理結果是空的"])
                }
                var st = self.state
                st.refinedText = refined
                st.refinedAt = Date().timeIntervalSince1970
                st.phase = .refined
                self.publish(st)
                if clipboardMode { UIPasteboard.general.string = refined }
                self.finishSession(refined: refined, clipboardMode: clipboardMode, keepPhase: true)
            } catch {
                guard self.sessionID == sid else { return }
                // 整理失敗不擋輸入：逐字稿已經插入了
                var st = self.state
                st.errorMessage = "整理失敗（已保留逐字稿）：\(error.localizedDescription)"
                st.phase = .transcript
                self.publish(st)
                self.finishSession(refined: trimmed, clipboardMode: clipboardMode, keepPhase: true)
            }
        }
    }

    private func finishSession(refined: String, clipboardMode: Bool, keepPhase: Bool = false) {
        if !state.transcript.isEmpty {
            SharedStore.appendHistory(transcript: state.transcript, refined: refined)
        }
        if clipboardMode {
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
