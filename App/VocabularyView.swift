import SwiftUI

struct VocabularyView: View {
    @State private var words: [String] = SharedStore.vocabulary
    @State private var newWord = ""
    @FocusState private var focused: Bool

    private var trimmed: String { newWord.trimmingCharacters(in: .whitespaces) }
    private var isDuplicate: Bool { words.contains(trimmed) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("人名、產品名、專有名詞", text: $newWord)
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit(add)
                        Button("加入", action: add)
                            .fontWeight(.semibold)
                            .disabled(trimmed.isEmpty || isDuplicate)
                    }
                } footer: {
                    Text(isDuplicate ? "這個詞已經有了。" : "加進來的詞，聽寫時會優先用你的寫法。")
                }
                if !words.isEmpty {
                    Section("\(words.count) 個詞") {
                        ForEach(words, id: \.self) { Text($0) }
                            .onDelete { offsets in
                                words.remove(atOffsets: offsets)
                                SharedStore.vocabulary = words
                            }
                    }
                }
            }
            .navigationTitle("詞彙")
            .toolbar { if !words.isEmpty { EditButton() } }
        }
    }

    private func add() {
        guard !trimmed.isEmpty, !isDuplicate else { return }
        withAnimation { words.insert(trimmed, at: 0) }
        SharedStore.vocabulary = words
        newWord = ""
        focused = true
    }
}
