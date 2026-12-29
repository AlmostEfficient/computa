import Foundation
import os

private let routerLog = Logger(subsystem: "dev.computa.app", category: "Router")

enum TranscriptionProvider: String, Codable, Sendable, CaseIterable {
    case geminiLive = "gemini-live"
    case endgame = "endgame"
    case geminiRest = "gemini-rest"
    case geminiReplay = "gemini-replay"

    var label: String {
        switch self {
        case .geminiLive: "Gemini Live"
        case .endgame: "Endgame GPU"
        case .geminiRest: "Gemini REST"
        case .geminiReplay: "Gemini Replay"
        }
    }
}

struct TranscriptionOutcome: Equatable, Sendable {
    let text: String
    let provider: TranscriptionProvider
    let hedged: Bool
    var fallback: Bool { provider != .geminiLive }
}

/// Circuit breaker + health tracker per transcription provider.
/// Two consecutive failures put a provider into a short cooldown so dictations immediately prefer
/// healthy backups instead of repeatedly stalling on a broken endpoint; cooldown auto-expires so
/// recovered endpoints self-heal.
struct ProviderHealthTracker: Sendable {
    struct Entry: Sendable {
        var consecutiveFailures = 0
        var cooldownUntil = Date.distantPast
        var emaLatencyMS: Double?
    }

    static let failureThreshold = 2
    static let cooldownSeconds: TimeInterval = 30.0
    static let endgameOfflineCooldownSeconds: TimeInterval = 300.0

    private(set) var entries: [TranscriptionProvider: Entry] = [:]

    func isHealthy(_ provider: TranscriptionProvider, now: Date = Date()) -> Bool {
        guard let entry = entries[provider] else { return true }
        return now >= entry.cooldownUntil
    }

    mutating func recordSuccess(_ provider: TranscriptionProvider, latencyMS: Double? = nil) {
        var entry = entries[provider] ?? Entry()
        entry.consecutiveFailures = 0
        entry.cooldownUntil = .distantPast
        if let latencyMS {
            entry.emaLatencyMS = entry.emaLatencyMS.map { $0 * 0.7 + latencyMS * 0.3 } ?? latencyMS
        }
        entries[provider] = entry
    }

    mutating func recordFailure(_ provider: TranscriptionProvider, now: Date = Date()) {
        var entry = entries[provider] ?? Entry()
        entry.consecutiveFailures += 1
        let threshold = provider == .endgame ? 1 : Self.failureThreshold
        if entry.consecutiveFailures >= threshold {
            let cooldown = provider == .endgame ? Self.endgameOfflineCooldownSeconds : Self.cooldownSeconds
            entry.cooldownUntil = now.addingTimeInterval(cooldown)
        }
        entries[provider] = entry
    }

    mutating func markUnavailable(_ provider: TranscriptionProvider, cooldown: TimeInterval, now: Date = Date()) {
        var entry = entries[provider] ?? Entry()
        entry.consecutiveFailures = max(entry.consecutiveFailures, Self.failureThreshold)
        entry.cooldownUntil = now.addingTimeInterval(cooldown)
        entries[provider] = entry
    }

    mutating func reset(_ provider: TranscriptionProvider) {
        entries[provider] = Entry()
    }
}

/// Smart failover & hedged-race orchestrator.
/// - Normally awaits Gemini Live streaming (~350–500 ms).
/// - If Gemini Live hasn't responded within `hedgeDelaySeconds` (default 1.0 s), launches the
///   permanent Endgame GPU backup IN PARALLEL and races both — first valid transcript wins.
/// - If Gemini Live fails early or is in circuit-breaker cooldown, routes immediately (0 ms delay)
///   to Endgame GPU, and cascades to Gemini REST + Gemini Live replay if Endgame is unavailable.
actor TranscriptionRouter {
    typealias BackendCall = @Sendable (Data, RecognitionOptions) async throws -> String

    private let endgameCall: BackendCall
    private let geminiRestCall: BackendCall
    private let geminiReplayCall: BackendCall
    private var health = ProviderHealthTracker()

    init(
        endgame: @escaping BackendCall = { audio, options in
            try await EndgameTranscriber().transcribe(pcm: audio, options: options)
        },
        geminiRest: @escaping BackendCall = { audio, options in
            try await GeminiRestTranscriber().transcribe(pcm: audio, options: options)
        },
        geminiReplay: @escaping BackendCall = { audio, options in
            let session = GeminiTranscriber(options: options, allowSilentEmpty: false)
            let policy = FinalizationPolicy.replay(audioBytes: audio.count)
            try await session.connect()
            try await session.begin()
            var offset = 0
            while offset < audio.count {
                let end = min(offset + 32_000, audio.count)
                try await session.send(pcm: audio.subdata(in: offset..<end))
                offset = end
            }
            return try await session.finish(policy: policy).text
        }
    ) {
        self.endgameCall = endgame
        self.geminiRestCall = geminiRest
        self.geminiReplayCall = geminiReplay
    }

    func markEndgameHealthy() { health.reset(.endgame) }
    func markEndgameUnavailable() {
        health.markUnavailable(.endgame, cooldown: ProviderHealthTracker.endgameOfflineCooldownSeconds)
    }
    func isHealthy(_ provider: TranscriptionProvider) -> Bool { health.isHealthy(provider) }

    /// Primary dictation path:
    /// - When Endgame GPU is available: runs Gemini Live and races Endgame in parallel if Gemini
    ///   exceeds `hedgeDelaySeconds` (1.0 s) or fails early.
    /// - When Endgame is shut down or disabled: runs cleanly on Gemini Live with zero Endgame traffic,
    ///   and races Gemini REST HTTPS if Gemini Live stalls past `cloudHedgeDelaySeconds` (2.5 s) or errors.
    func transcribe(
        audio: Data,
        options: RecognitionOptions,
        endgameEnabled: Bool = true,
        hedgeDelaySeconds: TimeInterval = 1.0,
        cloudHedgeDelaySeconds: TimeInterval = 2.5,
        primaryStreamHealthy: Bool = true,
        primaryLive: @escaping @Sendable () async throws -> String,
        onCancelPrimary: @escaping @Sendable () -> Void = {},
        onStatusChange: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> TranscriptionOutcome {
        let canUseEndgame = endgameEnabled && health.isHealthy(.endgame)
        let primaryTrusted = primaryStreamHealthy && health.isHealthy(.geminiLive)

        // Fast-fail when live stream already broke or Gemini Live is in cooldown.
        if !primaryTrusted {
            onCancelPrimary()
            if canUseEndgame {
                routerLog.notice("Primary unhealthy/cooldown; routing immediately to Endgame GPU")
                onStatusChange("Using backup…")
                if let outcome = await attempt(.endgame, audio: audio, options: options, hedged: false, call: endgameCall) {
                    return outcome
                }
            }
            onStatusChange("Retrying cloud…")
            return try await cloudFallbackCascade(audio: audio, options: options, skipRest: false)
        }

        // Choose the hedge racer: Endgame GPU when online (1.0 s hedge), otherwise Gemini REST HTTPS (2.5 s hedge).
        let backupProvider: TranscriptionProvider = canUseEndgame ? .endgame : .geminiRest
        let backupDelay = canUseEndgame ? hedgeDelaySeconds : cloudHedgeDelaySeconds
        let backupCall = canUseEndgame ? endgameCall : geminiRestCall

        let raceResult = await racePrimaryAndBackup(
            audio: audio,
            options: options,
            backupProvider: backupProvider,
            backupCall: backupCall,
            hedgeDelaySeconds: backupDelay,
            primaryLive: primaryLive,
            onCancelPrimary: onCancelPrimary,
            onStatusChange: onStatusChange
        )
        if let outcome = raceResult.outcome {
            return outcome
        }

        // If Gemini Live legitimately returned empty speech on a short utterance (<2.5s), don't
        // hallucinate by forcing backup retries.
        let audioSeconds = Double(audio.count) / 32_000.0
        if raceResult.primaryReturnedCleanEmpty && audioSeconds < 2.5 {
            return TranscriptionOutcome(text: "", provider: .geminiLive, hedged: raceResult.hedged)
        }

        // Cascade to any remaining cloud fallback not yet tried.
        onStatusChange("Retrying cloud…")
        return try await cloudFallbackCascade(audio: audio, options: options, skipRest: backupProvider == .geminiRest && raceResult.backupAttempted)
    }

    /// Recovery path for saved recordings (background self-healing & manual History retry):
    /// uses Endgame GPU first only if enabled and healthy; otherwise goes straight to cloud fallbacks.
    func transcribeSavedRecording(
        audio: Data,
        options: RecognitionOptions,
        endgameEnabled: Bool = true
    ) async throws -> TranscriptionOutcome {
        if endgameEnabled && health.isHealthy(.endgame) {
            if let outcome = await attempt(.endgame, audio: audio, options: options, hedged: false, call: endgameCall) {
                return outcome
            }
        }
        return try await cloudFallbackCascade(audio: audio, options: options, skipRest: false)
    }

    private struct RaceResult: Sendable {
        var outcome: TranscriptionOutcome?
        var primaryReturnedCleanEmpty = false
        var hedged = false
        var backupAttempted = false
    }

    private enum RacerEvent: Sendable {
        case finished(provider: TranscriptionProvider, result: Result<String, Error>, elapsedMS: Double)
        case hedgeTimerFired
    }

    private func racePrimaryAndBackup(
        audio: Data,
        options: RecognitionOptions,
        backupProvider: TranscriptionProvider,
        backupCall: @escaping BackendCall,
        hedgeDelaySeconds: TimeInterval,
        primaryLive: @escaping @Sendable () async throws -> String,
        onCancelPrimary: @escaping @Sendable () -> Void,
        onStatusChange: @escaping @Sendable (String) -> Void
    ) async -> RaceResult {
        let (events, continuation) = AsyncStream.makeStream(of: RacerEvent.self)

        let primaryTask = Task {
            let start = ContinuousClock.now
            do {
                let text = try await primaryLive()
                continuation.yield(.finished(provider: .geminiLive, result: .success(text), elapsedMS: Self.ms(since: start)))
            } catch {
                continuation.yield(.finished(provider: .geminiLive, result: .failure(error), elapsedMS: Self.ms(since: start)))
            }
        }
        let hedgeTask = Task {
            do {
                try await Task.sleep(for: .seconds(max(0, hedgeDelaySeconds)))
                continuation.yield(.hedgeTimerFired)
            } catch {}
        }

        var primaryDone = false
        var primaryCleanEmpty = false
        var backupStarted = false
        var backupDone = false
        var backupTask: Task<Void, Never>?
        var hedged = false

        func startBackup(reason: String) {
            guard !backupStarted else { return }
            backupStarted = true
            hedged = !primaryDone
            routerLog.notice("Starting \(backupProvider.rawValue, privacy: .public) (\(reason, privacy: .public), hedged=\(hedged))")
            onStatusChange(hedged ? "Racing backup…" : "Retrying…")
            backupTask = Task {
                let start = ContinuousClock.now
                do {
                    let text = try await backupCall(audio, options)
                    continuation.yield(.finished(provider: backupProvider, result: .success(text), elapsedMS: Self.ms(since: start)))
                } catch {
                    continuation.yield(.finished(provider: backupProvider, result: .failure(error), elapsedMS: Self.ms(since: start)))
                }
            }
        }

        defer {
            primaryTask.cancel()
            hedgeTask.cancel()
            backupTask?.cancel()
            continuation.finish()
        }

        for await event in events {
            switch event {
            case .hedgeTimerFired:
                if !primaryDone {
                    startBackup(reason: "primary exceeded \(String(format: "%.1f", hedgeDelaySeconds))s hedge")
                }

            case .finished(let provider, let result, let elapsedMS):
                if provider == .geminiLive { primaryDone = true }
                if provider == backupProvider { backupDone = true }

                switch result {
                case .success(let raw):
                    if let cleaned = Transcript.cleaned(raw), options.language.accepts(cleaned) {
                        health.recordSuccess(provider, latencyMS: elapsedMS)
                        if provider == backupProvider && !primaryDone {
                            onCancelPrimary()
                        }
                        if provider == .geminiLive {
                            hedgeTask.cancel()
                            backupTask?.cancel()
                        }
                        routerLog.notice("Winner: \(provider.rawValue, privacy: .public) in \(Int(elapsedMS)) ms (hedged=\(hedged))")
                        return RaceResult(
                            outcome: TranscriptionOutcome(text: cleaned, provider: provider, hedged: hedged),
                            primaryReturnedCleanEmpty: false,
                            hedged: hedged,
                            backupAttempted: backupStarted
                        )
                    } else if provider == .geminiLive {
                        if Transcript.cleaned(raw) == nil {
                            primaryCleanEmpty = true
                            health.recordSuccess(.geminiLive, latencyMS: elapsedMS)
                            if Double(audio.count) / 32_000.0 >= 2.5 {
                                startBackup(reason: "primary returned empty on long audio")
                            }
                        } else {
                            routerLog.notice("Gemini Live text rejected by language filter; checking backup")
                            if Double(audio.count) / 32_000.0 >= 1.0 {
                                startBackup(reason: "primary rejected by language filter")
                            }
                        }
                    } else {
                        routerLog.notice("\(provider.rawValue, privacy: .public) returned empty or rejected text")
                    }

                case .failure(let error):
                    if !(error is CancellationError) {
                        health.recordFailure(provider)
                        routerLog.error("\(provider.rawValue, privacy: .public) failed in \(Int(elapsedMS)) ms: \(String(describing: error), privacy: .public)")
                    }
                    if provider == .geminiLive {
                        onCancelPrimary()
                        hedgeTask.cancel()
                        startBackup(reason: "primary failed early")
                    }
                }

                if primaryDone && (!backupStarted || backupDone) {
                    return RaceResult(outcome: nil, primaryReturnedCleanEmpty: primaryCleanEmpty, hedged: hedged, backupAttempted: backupStarted)
                }
            }
        }
        return RaceResult(outcome: nil, primaryReturnedCleanEmpty: primaryCleanEmpty, hedged: hedged, backupAttempted: backupStarted)
    }

    private func cloudFallbackCascade(
        audio: Data,
        options: RecognitionOptions,
        skipRest: Bool
    ) async throws -> TranscriptionOutcome {
        var lastError: Error?

        if !skipRest {
            // Tier 3a: Gemini REST HTTPS (independent of Live WebSocket!)
            do {
                let start = ContinuousClock.now
                let raw = try await geminiRestCall(audio, options)
                let elapsed = Self.ms(since: start)
                if let cleaned = Transcript.cleaned(raw), options.language.accepts(cleaned) {
                    health.recordSuccess(.geminiRest, latencyMS: elapsed)
                    routerLog.notice("Winner: gemini-rest in \(Int(elapsed)) ms")
                    return TranscriptionOutcome(text: cleaned, provider: .geminiRest, hedged: false)
                }
            } catch {
                if error is CancellationError { throw error }
                health.recordFailure(.geminiRest)
                lastError = error
                routerLog.error("gemini-rest failed: \(String(describing: error), privacy: .public)")
            }
        }

        // Tier 3b: Fresh Gemini Live replay session
        do {
            let start = ContinuousClock.now
            let raw = try await geminiReplayCall(audio, options)
            let elapsed = Self.ms(since: start)
            if let cleaned = Transcript.cleaned(raw), options.language.accepts(cleaned) {
                health.recordSuccess(.geminiReplay, latencyMS: elapsed)
                routerLog.notice("Winner: gemini-replay in \(Int(elapsed)) ms")
                return TranscriptionOutcome(text: cleaned, provider: .geminiReplay, hedged: false)
            }
        } catch {
            if error is CancellationError { throw error }
            health.recordFailure(.geminiReplay)
            lastError = error
            routerLog.error("gemini-replay failed: \(String(describing: error), privacy: .public)")
        }

        throw lastError ?? BackupError.allProvidersFailed("All transcription backends unavailable")
    }

    private func attempt(
        _ provider: TranscriptionProvider,
        audio: Data,
        options: RecognitionOptions,
        hedged: Bool,
        call: BackendCall
    ) async -> TranscriptionOutcome? {
        let start = ContinuousClock.now
        do {
            let raw = try await call(audio, options)
            let elapsed = Self.ms(since: start)
            if let cleaned = Transcript.cleaned(raw), options.language.accepts(cleaned) {
                health.recordSuccess(provider, latencyMS: elapsed)
                routerLog.notice("Winner: \(provider.rawValue, privacy: .public) in \(Int(elapsed)) ms")
                return TranscriptionOutcome(text: cleaned, provider: provider, hedged: hedged)
            }
            return nil
        } catch {
            if !(error is CancellationError) {
                health.recordFailure(provider)
                routerLog.error("\(provider.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            return nil
        }
    }

    private static func ms(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now).components
        return Double(d.seconds) * 1000.0 + Double(d.attoseconds) / 1e15
    }
}
