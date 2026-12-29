import Foundation
import os

enum TranscriptState: String, Codable, Equatable, Sendable {
    case pending
    case failed
}

struct Transcript: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let text: String
    /// Present while a write-ahead recording is transcribing or awaiting recovery.
    var audioFile: String?
    var durationSeconds: Double?
    var failureReason: String?
    var state: TranscriptState?

    var isPending: Bool { audioFile != nil && state == .pending }
    var isFailed: Bool { audioFile != nil && state != .pending }
    var hasSavedAudio: Bool { audioFile != nil }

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
        if hasSavedAudio {
            let duration = durationSeconds.map { Self.formatDuration($0) } ?? ""
            let label = isPending ? "Transcribing dictation" : "Failed dictation"
            return duration.isEmpty ? label : "\(label) (\(duration))"
        }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? line.prefix(limit).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        return "\(total / 60)m \(total % 60)s"
    }
}

/// Encodes and decodes 16 kHz mono 16-bit PCM WAV files for preserving failed dictations locally.
enum PCMWave {
    static let sampleRate: UInt32 = 16_000
    static let headerBytes = 44

    static func encode(pcm16: Data) -> Data {
        let dataSize = UInt32(clamping: pcm16.count)
        let riffSize = UInt32(clamping: 36 + pcm16.count)
        let byteRate: UInt32 = sampleRate * 2
        let blockAlign: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        var out = Data(capacity: headerBytes + pcm16.count)
        out.append(contentsOf: "RIFF".utf8)
        appendLE(&out, riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        appendLE(&out, UInt32(16))
        appendLE(&out, UInt16(1))            // PCM
        appendLE(&out, UInt16(1))            // mono
        appendLE(&out, sampleRate)
        appendLE(&out, byteRate)
        appendLE(&out, blockAlign)
        appendLE(&out, bitsPerSample)
        out.append(contentsOf: "data".utf8)
        appendLE(&out, dataSize)
        out.append(pcm16)
        return out
    }

    static func decodePCM16(from wav: Data) -> Data? {
        guard wav.count > headerBytes,
              let marker = wav.range(of: Data("data".utf8)),
              marker.upperBound + 4 <= wav.count else { return nil }
        let declared = wav.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: marker.upperBound, as: UInt32.self)) }
        let start = marker.upperBound + 4
        let end = min(wav.count, start + declared)
        guard end > start else { return nil }
        return wav.subdata(in: start..<end)
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Recent transcripts, newest first, stored one JSON object per line in a file only this user can read.
@MainActor @Observable final class TranscriptHistory {
    static let limit = 500
    private(set) var items: [Transcript] = []
    /// Set when the file could not be read or written; the list still works for this run.
    private(set) var storageProblem = false
    let url: URL
    var recordingsDirectory: URL { url.deletingLastPathComponent().appendingPathComponent("recordings", isDirectory: true) }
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
                .filter { $0.hasSavedAudio || Transcript.cleaned($0.text) != nil }
                .reversed()
        }
        trimIfNeeded()
    }

    /// Items with preserved audio on disk that still need transcription (interrupted or failed).
    var recoverableItems: [Transcript] { items.filter(\.hasSavedAudio) }

    /// Adds a transcript. Blank text is ignored.
    func add(_ raw: String, at date: Date = Date()) {
        guard let text = Transcript.cleaned(raw) else { return }
        let item = Transcript(id: UUID(), date: date, text: text)
        items.insert(item, at: 0)
        guard !trimIfNeeded() else { return }
        append(item)
    }

    /// Write-ahead journal: saves the raw 16 kHz PCM16 audio as a private WAV (0600) BEFORE
    /// network transcription begins so crashes, reboots, or provider outages never lose speech.
    @discardableResult
    func beginPending(audio: Data, durationSeconds: Double, at date: Date = Date()) -> Transcript? {
        guard !audio.isEmpty else { return nil }
        let id = UUID()
        let filename = "\(id.uuidString).wav"
        let fileURL = recordingsDirectory.appendingPathComponent(filename)
        var savedAudio = false
        attempt("save recording") {
            try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recordingsDirectory.path)
            let wav = PCMWave.encode(pcm16: audio)
            try wav.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            savedAudio = true
        }
        guard savedAudio else { return nil }
        let item = Transcript(id: id, date: date, text: "", audioFile: filename, durationSeconds: durationSeconds, failureReason: nil, state: .pending)
        items.insert(item, at: 0)
        if !trimIfNeeded() { append(item) }
        return item
    }

    /// Preserves a failed dictation's audio on disk (0600) and records a retryable entry in History.
    @discardableResult
    func addFailed(audio: Data, durationSeconds: Double, reason: String, at date: Date = Date()) -> Transcript? {
        guard let pending = beginPending(audio: audio, durationSeconds: durationSeconds, at: date) else { return nil }
        markFailed(pending.id, reason: reason)
        return items.first { $0.id == pending.id }
    }

    /// Transitions a write-ahead pending entry into a failed state with a reason while keeping its WAV.
    func markFailed(_ id: Transcript.ID, reason: String) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].hasSavedAudio else { return }
        items[index].state = .failed
        items[index].failureReason = reason
        rewrite()
    }

    /// Discards a write-ahead pending entry and deletes its WAV (used on explicit cancel or silent tap).
    func discardPending(_ id: Transcript.ID) {
        guard let item = items.first(where: { $0.id == id && $0.isPending }) else { return }
        removeAudioFile(for: item)
        items.removeAll { $0.id == id }
        rewrite()
    }

    func audioURL(for item: Transcript) -> URL? {
        guard let name = item.audioFile, !name.contains("/") else { return nil }
        return recordingsDirectory.appendingPathComponent(name)
    }

    func loadAudio(for item: Transcript) -> Data? {
        guard let fileURL = audioURL(for: item),
              let wav = try? Data(contentsOf: fileURL) else { return nil }
        return PCMWave.decodePCM16(from: wav)
    }

    /// Replaces a pending or failed history entry with its recovered transcript and deletes the temporary WAV.
    @discardableResult
    func resolveFailed(_ id: Transcript.ID, with rawText: String) -> Transcript? {
        guard let cleaned = Transcript.cleaned(rawText),
              let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let old = items[index]
        let resolved = Transcript(id: old.id, date: old.date, text: cleaned)
        items[index] = resolved
        removeAudioFile(for: old)
        rewrite()
        return resolved
    }

    func updateFailureReason(_ id: Transcript.ID, reason: String) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].hasSavedAudio else { return }
        items[index].state = .failed
        items[index].failureReason = reason
        rewrite()
    }

    private func append(_ item: Transcript) {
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
        let dropped = items.suffix(items.count - Self.limit)
        for item in dropped { removeAudioFile(for: item) }
        items.removeLast(items.count - Self.limit)
        rewrite()
        return true
    }

    func delete(_ id: Transcript.ID) {
        for item in items where item.id == id { removeAudioFile(for: item) }
        items.removeAll { $0.id == id }
        rewrite()
    }
    func clear() {
        for item in items { removeAudioFile(for: item) }
        items.removeAll()
        rewrite()
    }

    private func removeAudioFile(for item: Transcript) {
        guard let fileURL = audioURL(for: item) else { return }
        try? FileManager.default.removeItem(at: fileURL)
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
