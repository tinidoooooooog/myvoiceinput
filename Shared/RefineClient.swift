import Foundation

/// LLM 整理：阿里雲百煉 OpenAI 相容 endpoint，串流輸出。
enum RefineClient {
    static let systemPrompt = """
    你是語音輸入的文字整理器。使用者口述的逐字稿會給你，你只做整理，不回答內容。
    規則：
    1. 去掉贅字與口頭禪：嗯、啊、呃、那個、就是說、然後然後、對對對之類無意義填充。
    2. 改口修正：說話者中途改口時，只保留最後的說法，刪掉被推翻的部分。
    3. 標點從簡：句尾不要加句點；逗號只在語意停頓明顯時用，不要用逗號切碎句子；問句保留問號，驚嘆保留驚嘆號；長內容用換行分段代替標點分隔。
    4. 輸出繁體中文、台灣用語（例：捷運、影片、網路、軟體、品質）。逐字稿若是簡體或大陸用語，轉成繁體台灣用語。
    5. 數字格式化：金額、日期、時間、電話、百分比用阿拉伯數字（例：三百五十元 → 350元；下午三點半 → 下午3:30）。
    6. 英文專有名詞、程式碼、產品名保持原樣，不要翻譯。
    7. 保留原意與語氣，不加內容、不刪實質資訊、不回答問題。
    8. 只輸出整理後的文字，不要任何解釋、前綴或引號。
    """

    /// 串流整理。onDelta 收到累積全文；完成回傳全文。
    static func refine(transcript: String,
                       context: InputContext?,
                       vocabulary: [String],
                       onDelta: @escaping (String) -> Void) async throws -> String {
        let key = Settings.llmKey
        guard !key.isEmpty else { throw NSError(domain: "Refine", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "還沒填整理用的 API Key"]) }
        guard let url = URL(string: Settings.region.llmBase + "/chat/completions") else {
            throw URLError(.badURL)
        }

        var userContent = ""
        if !vocabulary.isEmpty {
            userContent += "【專有名詞表，出現同音字時優先用這些寫法】\(vocabulary.joined(separator: "、"))\n"
        }
        if let context, !(context.before + context.after).isEmpty {
            userContent += "【輸入框上下文，僅供理解語意與專有名詞，不要輸出】…\(context.before)【游標在此】\(context.after)…\n"
        }
        userContent += "【逐字稿】\n\(transcript)"

        let model = Settings.llmModel
        let region = Settings.region
        let rules = Settings.systemPrompt.isEmpty ? systemPrompt : Settings.systemPrompt
        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "stream_options": ["include_usage": true],   // 不開就不會回傳用量
            "temperature": 0.1,
            "enable_thinking": false,
            // 整理版不會比逐字稿長多少；中文約一字一到兩個 token，留足空間
            "max_tokens": min(max(1024, transcript.count * 2 + 512), 8192),
            "messages": [
                ["role": "system", "content": rules],
                ["role": "user", "content": userContent],
            ],
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 30

        var full = ""
        var usage: ModelUsage?
        var reached = false   // 伺服器收下了才可能計費
        defer {
            if reached {
                UsageStore.shared.add(id: UUID().uuidString, kind: .refine, model: model, region: region,
                                      usage: usage ?? ModelUsage(input: ModelUsage.tokens(in: rules + userContent),
                                                                 output: ModelUsage.tokens(in: full), estimated: true))
            }
        }

        let bytes: URLSession.AsyncBytes, response: URLResponse
        do {
            (bytes, response) = try await URLSession.shared.bytes(for: req)
        } catch {
            // 送出後才取消或逾時，伺服器可能已經開始算；根本沒連上的不記
            let code = (error as? URLError)?.code
            reached = error is CancellationError || code == .cancelled || code == .timedOut
            throw error
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errText = ""
            for try await line in bytes.lines { errText += line }
            throw NSError(domain: "Refine", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "LLM HTTP \(http.statusCode)：\(errText.prefix(200))"])
        }

        reached = true

        var finishReason: String?
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            // 用量在最後一段，那一段的 choices 是空的
            if let u = obj["usage"] as? [String: Any], let input = u["prompt_tokens"] as? Int {
                let details = u["prompt_tokens_details"] as? [String: Any]
                usage = ModelUsage(input: input, cached: details?["cached_tokens"] as? Int ?? 0,
                                   output: u["completion_tokens"] as? Int ?? 0)
            }
            guard let choices = obj["choices"] as? [[String: Any]] else { continue }
            if let reason = choices.first?["finish_reason"] as? String { finishReason = reason }
            guard let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else { continue }
            full += content
            onDelta(full)
        }
        // 沒有正常結束就是被截斷，不能拿去蓋掉完整的逐字稿
        guard finishReason == "stop" else {
            throw NSError(domain: "Refine", code: 3, userInfo: [NSLocalizedDescriptionKey: "整理結果不完整"])
        }
        let refined = full.trimmingCharacters(in: .whitespacesAndNewlines)
        if repeatsContext(refined, transcript: transcript, before: context?.before ?? "") {
            throw NSError(domain: "Refine", code: 4, userInfo: [NSLocalizedDescriptionKey: "整理結果重複了前文"])
        }
        return refined
    }

    /// 整理版開頭是不是把游標前的文字又寫了一次（6 個字以上，而且這次沒講到）。
    static func repeatsContext(_ refined: String, transcript: String, before: String) -> Bool {
        func bare(_ s: String) -> String { s.filter { $0.isLetter || $0.isNumber } }
        let refined = bare(refined), spoken = bare(transcript), before = bare(before)
        let longest = min(refined.count, before.count)
        guard longest >= 6 else { return false }
        return (6...longest).contains { count in
            let head = String(refined.prefix(count))
            return before.hasSuffix(head) && !spoken.contains(head)
        }
    }
}
