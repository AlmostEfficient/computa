import Foundation
import os

struct Transcript: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let text: String

    /// Trimmed text, or nil when there is nothing visible in it (spaces, newlines, zero-width characters).
    /// Everything that inserts, copies or stores a transcript goes through this.
    static func cleaned(_ raw: String) -> String? {
        let visible = raw.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
        return visible ? raw.trimmingCharacters(in: edges) : nil
    }
    private static let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200B}\u{2060}\u{FEFF}"))

    /// One line, shortened, for menu items.
    func preview(_ limit: Int = 44) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? line.prefix(limit).trimmingCharacters(in: .whitespaces) + "…" : line
    }
}

/// Recent transcripts, newest first, stored one JSON object per line in a file only this user can read.
@MainActor @Observable final class TranscriptHistory {
    static let limit = 500
    private(set) var items: [Transcript] = []
    /// Set when the file could not be read or written; the list still works for this run.
    private(set) var storageProblem = false
    let url: URL
    private let log = Logger(subsystem: "dev.computa.app", category: "History")

    /// `-historyFile path` keeps test builds away from the real history.
    static var defaultURL: URL {
        if let path = UserDefaults.standard.string(forKey: "historyFile") { return URL(fileURLWithPath: path) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Computa/transcripts.jsonl")
    }

    init(url: URL = TranscriptHistory.defaultURL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        attempt("read") {
            let decoder = JSONDecoder()
            items = try Data(contentsOf: url).split(separator: 10)
                .compactMap { try? decoder.decode(Transcript.self, from: $0) }
                .filter { Transcript.cleaned($0.text) != nil }
                .reversed()
        }
        trimIfNeeded()
    }

    /// Adds a transcript. Blank text is ignored.
    func add(_ raw: String, at date: Date = Date()) {
        guard let text = Transcript.cleaned(raw) else { return }
        let item = Transcript(id: UUID(), date: date, text: text)
        items.insert(item, at: 0)
        guard !trimIfNeeded() else { return }
        attempt("append") {
            // The leading newline keeps this entry intact if an earlier write was cut short.
            let line = try Data([10]) + JSONEncoder().encode(item) + Data([10])
            if !FileManager.default.fileExists(atPath: url.path) { try write(Data()) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: line)
        }
    }

    /// A rewrite includes the new entry, so the caller can skip appending it.
    @discardableResult
    private func trimIfNeeded() -> Bool {
        guard items.count > Self.limit else { return false }
        items.removeLast(items.count - Self.limit)
        rewrite()
        return true
    }

    func delete(_ id: Transcript.ID) {
        items.removeAll { $0.id == id }
        rewrite()
    }
    func clear() {
        items.removeAll()
        rewrite()
    }

    private func rewrite() {
        attempt("rewrite") {
            let encoder = JSONEncoder()
            var data = Data()
            for item in items.reversed() { data.append(try encoder.encode(item)); data.append(10) }
            try write(data)
        }
    }
    private func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func attempt(_ what: String, _ work: () throws -> Void) {
        do { try work(); storageProblem = false } catch {
            storageProblem = true
            log.error("History \(what, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }
}
