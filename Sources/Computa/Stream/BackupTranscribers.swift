import Foundation
import os

private let backupLog = Logger(subsystem: "dev.computa.app", category: "Backup")

/// Permanent GPU transcription backup running on endgame (Whisper large-v3-turbo over loopback SSH tunnel).
struct EndgameTranscriber: Sendable {
    static let defaultBaseURL = URL(string: "http://127.0.0.1:8788")!

    struct Health: Equatable, Sendable {
        let ready: Bool
        let model: String?
        let device: String?
        static let unavailable = Health(ready: false, model: nil, device: nil)
    }

    let baseURL: URL
    init(baseURL: URL = EndgameTranscriber.defaultBaseURL) {
        self.baseURL = baseURL
    }

    func checkHealth(timeout: TimeInterval = 1.2) async -> Health {
        let url = baseURL.appendingPathComponent("health")
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return .unavailable }
            struct Payload: Decodable {
                let ok: Bool?
                let ready: Bool?
                let model: String?
                let device: String?
            }
            let decoded = try JSONDecoder().decode(Payload.self, from: data)
            let isReady = (decoded.ready ?? decoded.ok ?? false)
            return Health(ready: isReady, model: decoded.model, device: decoded.device)
        } catch {
            return .unavailable
        }
    }

    func transcribe(pcm: Data, options: RecognitionOptions, timeout: TimeInterval? = nil) async throws -> String {
        guard !pcm.isEmpty else { return "" }
        var components = URLComponents(url: baseURL.appendingPathComponent("transcribe"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = []
        if options.language == .english {
            items.append(URLQueryItem(name: "lang", value: "en"))
        }
        if !options.hints.isEmpty {
            items.append(URLQueryItem(name: "hints", value: options.hints.prefix(40).joined(separator: ", ")))
        }
        if !items.isEmpty { components.queryItems = items }

        let audioSeconds = Double(pcm.count) / 32_000.0
        let requestTimeout = timeout ?? min(45.0, max(8.0, audioSeconds * 0.25 + 6.0))
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("audio/pcm", forHTTPHeaderField: "Content-Type")
        request.httpBody = pcm

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            backupLog.error("Endgame transcribe failed with HTTP \(status)")
            throw BackupError.httpStatus(provider: .endgame, status: status)
        }
        struct Payload: Decodable { let text: String }
        return try JSONDecoder().decode(Payload.self, from: data).text
    }
}

/// Independent HTTPS REST fallback to Gemini (`generateContent` with inline WAV) so a broken Live
/// WebSocket endpoint still succeeds even when endgame is unreachable.
struct GeminiRestTranscriber: Sendable {
    static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")!

    func transcribe(pcm: Data, options: RecognitionOptions, timeout: TimeInterval? = nil) async throws -> String {
        guard !pcm.isEmpty else { return "" }
        let key = try GeminiCredentials.key()
        let wav = PCMWave.encode(pcm16: pcm)
        let audioSeconds = Double(pcm.count) / 32_000.0
        let requestTimeout = timeout ?? min(45.0, max(12.0, audioSeconds * 0.5 + 10.0))

        var instruction = options.language == .english
            ? "Transcribe this English speech verbatim. Output only the transcribed text with normal punctuation, and nothing else. If there is no speech, output an empty string."
            : "Transcribe this speech verbatim in the spoken language. Output only the transcribed text with normal punctuation, and nothing else. If there is no speech, output an empty string."
        if options.cleanup {
            instruction += " Remove filler words (um, uh) and follow spoken self-corrections."
        }
        if !options.hints.isEmpty {
            instruction += " Preferred spellings when heard: \(options.hints.prefix(60).joined(separator: ", "))."
        }

        let body: [String: Any] = [
            "contents": [[
                "parts": [
                    ["text": instruction],
                    ["inline_data": ["mime_type": "audio/wav", "data": wav.base64EncodedString()]]
                ]
            ]],
            "generationConfig": [
                "temperature": 0,
                "thinkingConfig": ["thinkingBudget": 0]
            ]
        ]

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if status == 401 || status == 403 { GeminiCredentials.invalidateCache() }
            backupLog.error("Gemini REST fallback failed with HTTP \(status)")
            throw BackupError.httpStatus(provider: .geminiRest, status: status)
        }
        struct Response: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable { let text: String? }
                    let parts: [Part]?
                }
                let content: Content?
            }
            let candidates: [Candidate]?
        }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        let combined = decoded.candidates?.first?.content?.parts?.compactMap(\.text).joined() ?? ""
        return combined
    }
}

enum BackupError: LocalizedError, Equatable {
    case httpStatus(provider: TranscriptionProvider, status: Int)
    case allProvidersFailed(String)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let provider, let status):
            return "\(provider.label) failed (HTTP \(status))"
        case .allProvidersFailed(let detail):
            return detail
        }
    }
}
