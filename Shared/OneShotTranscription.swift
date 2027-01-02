import Foundation

extension QwenASRClient {
    /// 把手機裡留著的整段錄音（16 kHz、單聲道、16-bit PCM）重新辨識一次。
    /// 有文字就回全文，沒人說話回空字串，失敗或逾時回 nil。completion 在主執行緒呼叫，只呼叫一次。
    static func transcribeOnce(pcm: Data, request: ASRRequest, completion: @escaping (String?) -> Void) {
        DispatchQueue.main.async {
            // 沒有聲音就不必連線，也不會產生費用
            guard !pcm.isEmpty else { completion(""); return }
            OneShotRun(pcm: pcm, client: QwenASRClient(request), completion: completion).begin()
        }
    }
}

/// 一次補送的進度，只在主執行緒上存取。
/// watch() 的計時會一直抓著這個物件，物件再抓著 client；有結果後計時停止，兩者就一起釋放。
private final class OneShotRun {
    /// 官方範例每包 100 ms，換算是 3200 bytes
    private static let packetBytes = 3200
    /// 官方範例模擬邊講邊送，所以每包隔 100 ms。這裡的聲音早就錄好了，照原速送等於要使用者再等一遍，
    /// 最快十倍速。上一包真的送出去才送下一包：網路慢時，整段錄音不會在連線裡又堆一份。
    private static let packetGap = 0.01
    private static let checkEvery = 0.5
    /// 這麼久送不出去、也沒有新文字，就當作連線卡住
    private static let quietLimit = 15.0

    private let pcm: Data
    private let totalLimit: Double
    private var client: QwenASRClient?
    private var completion: ((String?) -> Void)?
    private var position: Data.Index
    private var quiet = 0.0
    private var elapsed = 0.0

    init(pcm: Data, client: QwenASRClient, completion: @escaping (String?) -> Void) {
        self.pcm = pcm
        self.client = client
        self.completion = completion
        position = pcm.startIndex
        // 就算一直有新文字，也不能比把錄音重聽一遍還久
        totalLimit = OneShotRun.quietLimit + Double(pcm.count) / 32000
    }

    func begin() {
        client?.onPartial = { [weak self] _ in
            DispatchQueue.main.async { self?.quiet = 0 }
        }
        client?.onFinal = { [weak self] text in
            DispatchQueue.main.async { self?.end(text) }
        }
        client?.onError = { [weak self] _ in
            DispatchQueue.main.async { self?.end(nil) }
        }
        client?.start()
        sendNext()
        watch()
    }

    private func sendNext() {
        guard let client else { return }
        guard position < pcm.endIndex else {
            // 剩下的句子要等伺服器收到結束指令才會全部回來
            client.finish()
            return
        }
        let next = min(position + Self.packetBytes, pcm.endIndex)
        client.sendAudio(pcm.subdata(in: position..<next)) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.packetGap) {
                self?.quiet = 0
                self?.sendNext()
            }
        }
        position = next
    }

    /// 累加檢查次數而不比對時鐘：App 被系統暫停再醒來時，結果可能已經到了，不能一醒來就判定逾時。
    private func watch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.checkEvery) {
            guard self.completion != nil else { return }
            self.quiet += Self.checkEvery
            self.elapsed += Self.checkEvery
            if self.quiet >= Self.quietLimit || self.elapsed >= self.totalLimit {
                self.end(nil)
            } else {
                self.watch()
            }
        }
    }

    private func end(_ text: String?) {
        guard let completion else { return }
        self.completion = nil
        // 逾時的連線還開著，要主動關；用量由 client 自己記，已經記過的不會再記
        client?.cancel()
        client = nil
        completion(text)
    }
}
