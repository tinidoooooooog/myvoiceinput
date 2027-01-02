import AVFoundation
import WebKit

/// 鍵盤擴充不能直接開麥克風，但鍵盤裡的網頁可以：WebKit 在它自己的行程收音，再把聲音交回來。
/// 這不是 Apple 正式開放的做法，系統更新後可能失效，所以開不了一定要能退回待命。
/// 做法參考 https://github.com/stephancill/ios-keyboard-dictation（MIT），授權全文在 THIRD_PARTY_NOTICES.md。
///
/// 頁面是寫在這裡的固定內容，不連任何網站，也拿不到 API Key。
/// 只有 open 到 close 之間會開麥克風；鍵盤 3 秒沒有回應，頁面也會自己關掉。
@MainActor
final class WebMicrophone: NSObject {
    /// 16 kHz mono PCM16 和 0...1 的音量
    var onAudio: (Data, Float) -> Void = { _, _ in }
    /// 收音中途斷掉，帶錯誤代號
    var onLost: (String) -> Void = { _ in }

    static let openLimit: TimeInterval = 5
    private static let origin = "keyboard.invalid"   // .invalid 保證不會連到任何地方

    private(set) var webView: WKWebView?
    private var loaded = false
    private var opening: ((String?) -> Void)?
    private var processing = false
    private var session = 0            // 每次開啟換一個號碼，上一次遲到的訊息不理會
    private var converter: AVAudioConverter?
    private var lastAudioAt: TimeInterval = 0
    private var watchdog: Timer?

    /// WebKit 回報的實際狀態，不是我們自己記的
    var isCapturing: Bool { webView.map { $0.microphoneCaptureState != .none } ?? false }

    /// 先把頁面載好，按下時才不用等。這時不碰麥克風。
    func prepare(in view: UIView) {
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.addScriptMessageHandler(Relay(self), contentWorld: .page, name: "mic")
        // 要留在畫面上：移出去或隱藏，WebKit 會停掉收音
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        web.alpha = 0.01
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        web.uiDelegate = self
        web.navigationDelegate = self
        view.insertSubview(web, at: 0)
        web.loadHTMLString(Self.page, baseURL: URL(string: "https://\(Self.origin)/"))
        webView = web
    }

    /// 完成時帶錯誤代號，nil 是開始收音了。
    func open(in view: UIView, noiseReduction: Bool, completion: @escaping (String?) -> Void) {
        prepare(in: view)
        session += 1
        processing = noiseReduction
        opening = completion
        if loaded { start() }
        let session = session
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.openLimit) { [weak self] in
            guard let self, self.session == session, self.opening != nil else { return }
            self.unload()   // 整頁關掉，才不會晚一點又自己打開
            self.fail("timeout")
        }
    }

    private func start() {
        webView?.evaluateJavaScript("openMic(\(session), \(processing)); 0") { [weak self, session] _, error in
            guard error != nil, let self, self.session == session else { return }
            self.fail("script")
        }
    }

    func close() {
        session += 1
        opening = nil
        watchdog?.invalidate()
        converter = nil
        guard let webView else { return }
        webView.evaluateJavaScript("closeMic()", completionHandler: nil)
        webView.setMicrophoneCaptureState(.none, completionHandler: nil)
        let session = session
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            // 還沒放開就整頁關掉，不讓麥克風留著
            guard let self, self.session == session, self.isCapturing else { return }
            self.unload()
        }
    }

    /// 鍵盤收起來就整頁拿掉，記憶體也一起還。
    func unload() {
        watchdog?.invalidate()
        loaded = false
        guard let web = webView else { return }
        webView = nil
        web.evaluateJavaScript("closeMic()", completionHandler: nil)
        web.setMicrophoneCaptureState(.none, completionHandler: nil)
        web.stopLoading()
        web.configuration.userContentController.removeAllScriptMessageHandlers()
        web.removeFromSuperview()
    }

    private func fail(_ code: String) {
        let opening = opening
        let wasLive = converter != nil
        close()
        if let opening { opening(code) } else if wasLive { onLost(code) }
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any], message["session"] as? Int == session else { return }
        if let rate = message["live"] as? Double {
            guard let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true),
                  let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
                  let new = AVAudioConverter(from: source, to: target) else { return fail("format") }
            converter = new
            lastAudioAt = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, ProcessInfo.processInfo.systemUptime - self.lastAudioAt > 3 else { return }
                    self.fail("no-audio")
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            watchdog = timer
            let opened = opening
            opening = nil
            opened?(nil)
        } else if let text = message["pcm"] as? String {
            lastAudioAt = ProcessInfo.processInfo.systemUptime
            guard let converter, let data = Data(base64Encoded: text), let buffer = Self.buffer(data, converter.inputFormat),
                  let audio = RecordingEngine.convert(buffer, with: converter) else { return }
            onAudio(audio.bytes, audio.loudness)
        } else if let code = message["end"] as? String {
            fail(code)
        }
    }

    private static func buffer(_ data: Data, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(data.count / 2)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.int16ChannelData else { return nil }
        buffer.frameLength = frames
        _ = data.copyBytes(to: UnsafeMutableBufferPointer(start: samples[0], count: Int(frames)))
        return buffer
    }

    /// 取樣率轉換交給 AVAudioConverter，和待命時同一套；頁面只負責收音。
    private static let page = """
    <!doctype html><meta charset="utf-8"><script>
    const native = webkit.messageHandlers.mic;
    let mic = null;
    const release = m => {
      clearInterval(m.timer);
      if (m.tap) m.tap.onaudioprocess = null;
      m.stream?.getTracks().forEach(track => { track.onended = track.onmute = null; track.stop(); });
      m.context?.close().catch(() => {});
      if (navigator.audioSession) { navigator.audioSession.onstatechange = null; navigator.audioSession.type = 'auto'; }
    };
    const end = (m, code) => {
      if (mic !== m) return;
      mic = null;
      release(m);
      native.postMessage({ session: m.session, end: code });
    };
    function closeMic() { const m = mic; mic = null; if (m) release(m); }
    async function openMic(session, processing) {
      closeMic();
      const m = mic = { session, answered: performance.now() };
      try {
        if (navigator.audioSession) navigator.audioSession.type = 'play-and-record';
        const stream = await navigator.mediaDevices.getUserMedia({ audio: {
          echoCancellation: processing, noiseSuppression: processing, autoGainControl: processing } });
        if (mic !== m) return stream.getTracks().forEach(track => track.stop());
        m.stream = stream;
        const track = stream.getAudioTracks()[0];
        track.onended = () => end(m, 'ended');
        // 來電等中斷時 WebKit 是先靜音；接耳機也可能靜音一下，所以等一秒再看
        track.onmute = () => setTimeout(() => track.muted && end(m, 'muted'), 1000);
        m.context = new AudioContext();
        await m.context.resume();
        if (mic !== m) return release(m);
        if (navigator.audioSession) navigator.audioSession.onstatechange = () =>
          navigator.audioSession.state === 'interrupted' && end(m, 'interrupted');
        native.postMessage({ session, live: m.context.sampleRate });
        m.tap = m.context.createScriptProcessor(2048, 1, 1);
        m.tap.onaudioprocess = event => {
          m.heard = true;
          const input = event.inputBuffer.getChannelData(0), pcm = new Int16Array(input.length);
          for (let i = 0; i < input.length; i++) pcm[i] = Math.max(-1, Math.min(1, input[i])) * 32767;
          native.postMessage({ session, pcm: btoa(String.fromCharCode(...new Uint8Array(pcm.buffer))) })
            .then(() => { m.answered = performance.now(); }, () => {});
        };
        // 節點要有人往下拉才會跑。接到喇叭輸出的話，系統會當成在播音樂、佔用動態島，所以先接分析器；
        // 半秒內真的沒聲音才改接輸出（我們不寫輸出，播出來是無聲）
        m.sink = m.context.createAnalyser();
        m.context.createMediaStreamSource(stream).connect(m.tap).connect(m.sink);
        setTimeout(() => { if (mic === m && !m.heard) { m.usesOutput = true; m.tap.connect(m.context.destination); } }, 500);
        // 鍵盤被暫停或關掉就不會再回覆
        m.timer = setInterval(() => performance.now() - m.answered > 3000 && end(m, 'keyboard-gone'), 500);
      } catch (error) {
        end(m, error.name);
      }
    }
    </script>
    """
}

extension WebMicrophone: WKUIDelegate, WKNavigationDelegate {
    /// 系統的麥克風權限照樣要有；這裡只是不再多問一次，而且只給自己這一頁、只給麥克風。
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        origin.host == Self.origin && type == .microphone ? .grant : .deny
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        loaded = true
        if opening != nil { start() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        unload()
        fail("web-process")
    }
}

/// WebKit 會一直抓著訊息處理器，隔一層才不會互相抓著放不掉。
private final class Relay: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: WebMicrophone?
    init(_ target: WebMicrophone) { self.target = target }

    /// 每一包都回覆，頁面靠這個知道鍵盤還在。
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        target?.receive(message.body)
        replyHandler(nil, nil)
    }
}

extension RecordingEngine {
    /// 鍵盤行程自己的引擎。整個行程共用一份：鍵盤收起來之後，還要留著把剛才那句存好。
    static let keyboard: RecordingEngine = {
        let engine = RecordingEngine(role: .keyboard)
        engine.keepAwake = {
            let done = DispatchSemaphore(value: 0)
            ProcessInfo.processInfo.performExpiringActivity(withReason: "把剛才說的話存好") { expired in
                if expired { done.signal() } else { done.wait() }
            }
            return { done.signal() }
        }
        return engine
    }()
}
