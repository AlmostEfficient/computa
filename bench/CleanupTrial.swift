import Foundation
import Darwin
import Security

/// Run from the project root with bench/cleanup-eval.ts. No microphone, clipboard or history.
struct CleanupTrial {
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(kr == KERN_SUCCESS)
        return info.phys_footprint
    }

    static func main() async {
        SecKeychainSetUserInteractionAllowed(false)
        let enabled = CommandLine.arguments[1] == "on"
        let options = RecognitionOptions(hints: ["wassup"], cleanup: enabled)
        let session = GeminiTranscriber(options: options)
        do {
            let wav = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
            guard let marker = wav.range(of: Data("data".utf8)) else { throw GeminiError.protocolFailure }
            let size = wav.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: marker.upperBound, as: UInt32.self)) }
            let pcm = wav.subdata(in: (marker.upperBound + 4)..<(marker.upperBound + 4 + size))
            let setup = ContinuousClock.now
            try await session.connect()
            let setupMS = ms(setup)
            var pingMS = [Int]()
            for _ in 0..<3 {
                let sent = ContinuousClock.now
                try await session.benchmarkPing()
                pingMS.append(ms(sent))
            }
            let before = footprint()
            try await session.begin()
            let start = ContinuousClock.now
            for offset in stride(from: 0, to: pcm.count, by: 3200) {
                let end = min(offset + 3200, pcm.count)
                try await Task.sleep(until: start + .microseconds(Int64(end) * 1000 / 32), clock: .continuous)
                try await session.send(pcm: pcm.subdata(in: offset..<end))
            }
            let atRelease = footprint()
            let release = ContinuousClock.now
            let text = try await session.finish().text
            let finishMS = ms(release)
            let after = footprint()
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            let result: [String: Any] = ["cleanup": enabled, "audioMS": pcm.count / 32,
                "pingMS": pingMS, "setupMS": setupMS, "finishMS": finishMS, "before": before, "after": after, "atRelease": atRelease,
                "peakRSS": usage.ru_maxrss, "text": text]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
        } catch {
            await session.cancel()
            let failure = (error as? GeminiError)?.localizedDescription ?? "Network or file error \((error as NSError).code)"
            FileHandle.standardError.write(Data((failure + "\n").utf8))
            exit(1)
        }
    }

    static func ms(_ start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now).components
        return Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }
}

// This file is compiled in the same source unit as the transcriber only for benchmarking.
extension GeminiTranscriber {
    func benchmarkPing() async throws {
        guard let socket else { throw GeminiError.closed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            socket.sendPing { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
}
await CleanupTrial.main()
