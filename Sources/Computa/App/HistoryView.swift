import SwiftUI

/// Recent transcripts, newest first. Click the copy button (or double-click a row) to copy it.
struct HistoryView: View {
    let model: AppModel
    @State private var search = ""
    @State private var copied: Transcript.ID?
    @State private var expanded = Set<Transcript.ID>()
    @State private var confirmingClear = false

    private var results: [Transcript] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? model.history.items : model.history.items.filter { $0.text.localizedStandardContains(query) }
    }

    var body: some View {
        let results = results
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search transcripts", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                    }
                }
                .padding(9).background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                Button("Clear All…") { confirmingClear = true }.disabled(model.history.items.isEmpty)
            }.padding(.horizontal, 24)
            HStack {
                Text("\(results.count) \(results.count == 1 ? "transcript" : "transcripts")")
                Spacer()
                Text("Latest \(TranscriptHistory.limit) kept on this Mac")
            }
            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.vertical, 14)
            if model.history.storageProblem {
                Text("Couldn't save history to disk. New transcripts may be lost when Computa quits.")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider()
            if results.isEmpty {
                if model.history.items.isEmpty {
                    ContentUnavailableView("No dictations yet", systemImage: "waveform",
                        description: Text(model.ready ? model.idleStatus : "Open Permissions to set up dictation."))
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { item in
                            row(item)
                            Divider().padding(.horizontal, 24)
                        }
                    }
                }
            }
        }
        .confirmationDialog("Delete all transcripts?", isPresented: $confirmingClear) {
            Button("Delete All", role: .destructive) { model.history.clear() }
        } message: { Text("This can't be undone.") }
    }

    private func row(_ item: Transcript) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.when(item.date)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(item.text).font(.system(size: 14)).lineSpacing(3)
                    .lineLimit(expanded.contains(item.id) || item.text.count <= 140 ? nil : 4)
                if item.text.count > 140 {
                    Button(expanded.contains(item.id) ? "Show less" : "Show more") {
                        if !expanded.insert(item.id).inserted { expanded.remove(item.id) }
                    }.buttonStyle(.link).font(.caption)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy(item) } label: {
                Image(systemName: copied == item.id ? "checkmark" : "doc.on.doc").frame(width: 30, height: 30)
                    .background(Color.teal.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.borderless).help("Copy").accessibilityLabel("Copy transcript")
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { copy(item) }
        .contextMenu {
            Button("Copy") { copy(item) }
            Button("Delete", role: .destructive) { model.history.delete(item.id) }
        }
    }

    private func copy(_ item: Transcript) {
        model.copy(item)
        copied = item.id
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if copied == item.id { copied = nil }
        }
    }

    private static func when(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "Today, \(time)" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday, \(time)" }
        return "\(date.formatted(date: .abbreviated, time: .omitted)), \(time)"
    }
}
