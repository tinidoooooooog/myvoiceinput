import Foundation

/// 阿里雲百煉 Qwen ASR 即時辨識（WebSocket run-task 協議）。
/// 流程：連線（Bearer key）→ run-task → task-started → binary PCM 封包
///       → result-generated（partial / sentence_end）→ finish-task → task-finished
/// 所有內部狀態只在 queue 上存取；回呼也從 queue 發出，呼叫端自行切回主執行緒。
final class QwenASRClient: NSObject {
    var onPartial: ((String) -> Void)?          // 目前累積全文（含未定稿句）
    var onFinal: ((String) -> Void)?            // 全部定稿
    var onError: ((String) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var taskID = ""
    private var started = false
    private var finishing = false
    private var pendingAudio: [Data] = []       // task-started 前先緩衝
    private var finalSentences: [String] = []   // 已定稿句子
    private var currentPartial = ""
    private var completed = false               // 已收到結束或失敗，之後的斷線不算錯誤
    private let queue = DispatchQueue(label: "voiceinput.asr")

    deinit { session?.invalidateAndCancel() }

    func start() { queue.async { self.open() } }

    /// 送 PCM16 16kHz mono 音訊（建議約 100ms 一包 = 3200 bytes）
    func sendAudio(_ data: Data) { queue.async { self.send(data) } }

    func finish() { queue.async { self.sendFinish() } }

    func cancel() { queue.async { self.close() } }

    private func open() {
        let key = Settings.asrKey
        guard !key.isEmpty else { fail("還沒填 API Key"); return }
        guard let url = URL(string: Settings.region.asrEndpoint) else { return }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("enable", forHTTPHeaderField: "X-DashScope-DataInspection")
        let callbacks = OperationQueue()
        callbacks.underlyingQueue = queue
        session = URLSession(configuration: .default, delegate: nil, delegateQueue: callbacks)
        task = session?.webSocketTask(with: req)
        task?.resume()
        receiveLoop()
        sendRunTask()
    }

    private func sendRunTask() {
        taskID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var parameters: [String: Any] = [
            "format": "pcm",
            "sample_rate": 16000,
        ]
        let vocab = SharedStore.vocabulary
        if !vocab.isEmpty {
            // 熱詞物件：詞 -> 權重（1~5，越高越優先）
            parameters["vocabulary"] = Dictionary(uniqueKeysWithValues: vocab.map { ($0, 4) })
        }
        let msg: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": taskID,
                "streaming": "duplex",
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": Settings.asrModel,
                "parameters": parameters,
                "input": [String: Any](),
            ],
        ]
        sendJSON(msg)
    }

    private func send(_ data: Data) {
        guard started else { pendingAudio.append(data); return }
        task?.send(.data(data)) { [weak self] err in
            if let err { self?.fail("送音訊失敗：\(err.localizedDescription)") }
        }
    }

    private func sendFinish() {
        finishing = true
        let msg: [String: Any] = [
            "header": ["action": "finish-task", "task_id": taskID, "streaming": "duplex"],
            "payload": ["input": [String: Any]()],
        ]
        // 若 task 還沒 started，先等 started 後再送（receiveLoop 處理）
        if started { sendJSON(msg) }
    }

    private func close() {
        completed = true
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        task = nil
    }

    /// 一次連線只回報一次錯誤；斷線時每一包音訊都會失敗，不能重送好幾遍。
    private func fail(_ message: String) {
        guard !completed else { return }
        completed = true
        onError?(message)
    }

    // MARK: - 接收
    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                self.fail("ASR 連線中斷：\(err.localizedDescription)")
            case .success(let message):
                if case .string(let text) = message { self.handle(text) }
                self.receiveLoop()
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = obj["header"] as? [String: Any],
              let event = header["event"] as? String else { return }
        let payload = obj["payload"] as? [String: Any] ?? [:]

        switch event {
        case "task-started":
            started = true
            for chunk in pendingAudio { send(chunk) }
            pendingAudio.removeAll()
            if finishing { sendFinish() }

        case "result-generated":
            // payload.output.sentence: { text, sentence_end, ... }
            // 部分模型版本直接給 payload.output.text，兩種都處理。
            let output = payload["output"] as? [String: Any] ?? [:]
            if let sentence = output["sentence"] as? [String: Any],
               let sText = sentence["text"] as? String {
                let ended = sentence["sentence_end"] as? Bool ?? false
                if ended {
                    if !sText.isEmpty { finalSentences.append(sText) }
                    currentPartial = ""
                } else {
                    currentPartial = sText
                }
            } else if let sText = output["text"] as? String {
                currentPartial = sText
            }
            let accumulated = finalSentences.joined() + currentPartial
            if !accumulated.isEmpty { onPartial?(accumulated) }

        case "task-finished":
            var full = finalSentences.joined()
            if !currentPartial.isEmpty { full += currentPartial }
            completed = true
            onFinal?(full)
            close()

        case "task-failed":
            let msg = header["error_message"] as? String ?? "未知錯誤"
            fail("ASR 失敗：\(msg)")

        default:
            break
        }
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { [weak self] err in
            if let err { self?.fail("ASR 送訊息失敗：\(err.localizedDescription)") }
        }
    }
}

private var activeOneShots: [QwenASRClient] = []

extension QwenASRClient {
    /// 一次性辨識（保留錄音重送用）：整段 PCM 推完 → finish → 收全文。
    /// 音訊不按即時節奏送也能用（SayIt 實測），所以直接分幀推完。
    static func transcribeOnce(pcm: Data, completion: @escaping (String?) -> Void) {
        let client = QwenASRClient()
        var done = false
        let finishOnce: (String?) -> Void = { text in
            DispatchQueue.main.async {
                guard !done else { return }; done = true
                activeOneShots.removeAll { $0 === client }
                completion(text)
            }
        }
        activeOneShots.append(client)
        client.onFinal = { finishOnce($0.isEmpty ? nil : $0) }
        client.onError = { _ in finishOnce(nil) }
        client.start()
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + 3200, pcm.count)
            client.sendAudio(pcm.subdata(in: offset..<end))
            offset = end
        }
        client.finish()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { finishOnce(nil) }
    }
}
