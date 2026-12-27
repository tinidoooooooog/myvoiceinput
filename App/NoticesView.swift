import SwiftUI

/// 直接顯示專案裡的 THIRD_PARTY_NOTICES.md，兩邊不會不一致。
struct NoticesView: View {
    private struct Part: Identifiable { let id: Int; let text: String; let isLicense: Bool }

    private static let parts: [Part] = {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
              let all = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        // ``` 之間是授權全文，照原樣顯示
        return all.components(separatedBy: "```").enumerated().map { index, text in
            Part(id: index, text: text.trimmingCharacters(in: .whitespacesAndNewlines), isLicense: index % 2 == 1)
        }.filter { !$0.text.isEmpty }
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Self.parts) { part in
                    if part.isLicense {
                        Text(part.text).font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(part.text.components(separatedBy: "\n\n").enumerated()), id: \.offset) { paragraph($0.element) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .textSelection(.enabled)
        .navigationTitle("第三方授權")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func paragraph(_ text: String) -> some View {
        if text.hasPrefix("## ") {
            Text(text.dropFirst(3)).font(.headline).accessibilityAddTraits(.isHeader)
        } else if !text.hasPrefix("# ") {
            Text((try? AttributedString(markdown: text)) ?? AttributedString(text)).font(.subheadline)
        }
    }
}
