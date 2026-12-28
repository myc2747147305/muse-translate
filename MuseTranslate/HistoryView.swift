import SwiftUI
import SwiftData

struct HistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \TranslationRecord.createdAt, order: .reverse) private var records: [TranslationRecord]
    @StateObject private var speaker = SpeakerService()
    @State private var search: String = ""

    private var filtered: [TranslationRecord] {
        guard !search.isEmpty else { return records }
        return records.filter { $0.chinese.contains(search) || $0.english.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered) { record in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(record.chinese).font(.title3)
                        Text(record.english).font(.title3.bold())
                        Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack(spacing: 16) {
                            Button {
                                speaker.speakEnglish(record.english)
                            } label: { Label("朗读", systemImage: "speaker.wave.2.fill") }
                            Button {
                                UIPasteboard.general.string = record.english
                            } label: { Label("复制英文", systemImage: "doc.on.doc") }
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 4)
                }
                .onDelete { offsets in
                    for index in offsets { modelContext.delete(filtered[index]) }
                }
            }
            .navigationTitle("翻译记录")
            .searchable(text: $search, prompt: "搜索中文或英文")
            .overlay {
                if records.isEmpty {
                    Text("还没有记录\n去「说话翻译」说第一句吧")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
