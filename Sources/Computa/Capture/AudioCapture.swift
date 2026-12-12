@preconcurrency import AVFoundation
import CoreAudio
import CaptureRing
import os

private let audioLog = Logger(subsystem: "dev.computa.app", category: "Audio")

// Pointer lifetime exceeds the sink callback; reset is only permitted while paused.
final class SampleQueue: @unchecked Sendable {
    let pointer: OpaquePointer
    init() { pointer = ring_create(192_000 * 30)! }
    deinit { ring_destroy(pointer) }
}

struct InputDeviceSnapshot: Equatable, Sendable {
    let deviceID: AudioDeviceID
    let sampleRate: Double
    let transport: UInt32
    let isAlive: Bool
    let name: String
    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}

private final class ListenerTokens: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.computa.audio.hal")
    private let lock = NSLock()
    private var systemListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var engineObserver: NSObjectProtocol?

    func installSystemListeners(handler: @escaping @Sendable (String) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard systemListeners.isEmpty else { return }
        let systemID = AudioObjectID(kAudioObjectSystemObject)
        let specs: [(AudioObjectPropertySelector, String)] = [
            (kAudioHardwarePropertyDefaultInputDevice, "default input changed"),
            (kAudioHardwarePropertyDevices, "devices changed"),
        ]
        for (selector, reason) in specs {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler(reason) }
            if AudioObjectAddPropertyListenerBlock(systemID, &addr, queue, block) == noErr {
                systemListeners.append((systemID, addr, block))
            }
        }
    }

    func setDeviceListeners(deviceID: AudioDeviceID, handler: @escaping @Sendable (String) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        removeDeviceListenersLocked()
        let specs: [(AudioObjectPropertySelector, AudioObjectPropertyScope, String)] = [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "sample rate changed"),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, "device alive changed"),
            (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput, "stream configuration changed"),
        ]
        for (selector, scope, reason) in specs {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectHasProperty(deviceID, &addr) else { continue }
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler(reason) }
            if AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block) == noErr {
                deviceListeners.append((deviceID, addr, block))
            }
        }
    }

    func removeDeviceListeners() {
        lock.lock()
        defer { lock.unlock() }
        removeDeviceListenersLocked()
    }

    private func removeDeviceListenersLocked() {
        for (objectID, var addr, block) in deviceListeners {
            AudioObjectRemovePropertyListenerBlock(objectID, &addr, queue, block)
        }
        deviceListeners.removeAll()
    }

    func setEngineObserver(engine: AVAudioEngine, handler: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        removeEngineObserverLocked()
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            handler()
        }
    }

    func removeEngineObserver() {
        lock.lock()
        defer { lock.unlock() }
        removeEngineObserverLocked()
    }

    private func removeEngineObserverLocked() {
        if let engineObserver {
            NotificationCenter.default.removeObserver(engineObserver)
            self.engineObserver = nil
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        removeEngineObserverLocked()
        removeDeviceListenersLocked()
        for (objectID, var addr, block) in systemListeners {
            AudioObjectRemovePropertyListenerBlock(objectID, &addr, queue, block)
        }
        systemListeners.removeAll()
    }
}

/// Converts native-rate mono Float32 to 16 kHz mono PCM16 off the real-time thread.
/// Streaming: call `convert` per chunk, then `flush` once at the end of a session.
final class Resampler {
    static let outputRate = 16_000.0
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter
    init?(inputRate: Double) {
        guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.outputRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        converter.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
        self.input = input; self.output = output; self.converter = converter
    }
    func reset() { converter.reset() }
    func convert(_ samples: [Float]) -> Data { samples.withUnsafeBufferPointer { convert($0) } }
    func convert(_ samples: UnsafeBufferPointer<Float>) -> Data { run(samples, end: false) }
    func flush() -> Data { run(UnsafeBufferPointer(start: nil, count: 0), end: true) }
    private func run(_ samples: UnsafeBufferPointer<Float>, end: Bool) -> Data {
        nonisolated(unsafe) var pending: AVAudioPCMBuffer?  // the input block runs synchronously inside convert()
        if let base = samples.baseAddress, !samples.isEmpty,
           let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)) {
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(from: base, count: samples.count)
            pending = buffer
        }
        let capacity = AVAudioFrameCount(Double(samples.count) * Self.outputRate / input.sampleRate) + 1024
        var result = Data()
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, state in
                if let buffer = pending { pending = nil; state.pointee = .haveData; return buffer }
                state.pointee = end ? .endOfStream : .noDataNow
                return nil
            }
            if out.frameLength > 0 { result.append(Data(bytes: out.int16ChannelData![0], count: Int(out.frameLength) * 2)) }
            if status != .haveData || error != nil { break }
        }
        return result
    }
}

@MainActor final class AudioCapture {
    private var engine = AVAudioEngine()
    private let queue = SampleQueue()
    private let listeners = ListenerTokens()
    private var sink: AVAudioSinkNode?
    private var resampler: Resampler?
    private(set) var sampleRate = 0.0
    private(set) var boundDeviceID: AudioDeviceID = kAudioObjectUnknown
    private(set) var boundNominalRate = 0.0
    private(set) var boundDeviceName = ""
    private var needsRebuild = false
    private var isStarted = false
    var onConfigurationChanged: ((String) -> Void)?

    var firstHost: UInt64 { ring_first_host(queue.pointer) }
    var dropped: UInt64 { ring_dropped(queue.pointer) }
    var callbacks: UInt64 { ring_callbacks(queue.pointer) }
    var prepared: Bool { sink != nil }
    /// True only when capture was started and the underlying engine is actually running.
    var running: Bool { isStarted && engine.isRunning }

    deinit { listeners.removeAll() }

    nonisolated static func stalenessReason(
        boundDeviceID: AudioDeviceID,
        boundNominalRate: Double,
        boundEngineRate: Double,
        engineInputRate: Double,
        engineChannels: AVAudioChannelCount,
        needsRebuild: Bool,
        sinkPrepared: Bool,
        live: InputDeviceSnapshot?
    ) -> String? {
        if needsRebuild { return "configuration invalidated" }
        if !sinkPrepared { return "not prepared" }
        guard let live else { return "no default input device" }
        if !live.isAlive { return "input device offline" }
        if live.deviceID != boundDeviceID { return "default input changed" }
        if abs(live.sampleRate - boundNominalRate) > 0.5 { return "nominal sample rate changed" }
        if engineChannels == 0 || engineInputRate <= 0 { return "engine input format unavailable" }
        if boundEngineRate > 0 && abs(engineInputRate - boundEngineRate) > 0.5 { return "engine input rate mismatch" }
        return nil
    }

    static func defaultInputSnapshot() -> InputDeviceSnapshot? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else { return nil }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr else { return nil }

        var nominalRate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(deviceID, &rateAddr, 0, nil, &rateSize, &nominalRate) == noErr else { return nil }

        var alive: UInt32 = 1
        var aliveSize = UInt32(MemoryLayout<UInt32>.size)
        var aliveAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let isAlive: Bool
        if AudioObjectHasProperty(deviceID, &aliveAddr) {
            isAlive = AudioObjectGetPropertyData(deviceID, &aliveAddr, 0, nil, &aliveSize, &alive) == noErr && alive != 0
        } else {
            isAlive = true
        }

        var cfName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let name: String
        if AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &cfName) == noErr, let cfName {
            name = cfName.takeRetainedValue() as String
        } else {
            name = "Device \(deviceID)"
        }

        return InputDeviceSnapshot(deviceID: deviceID, sampleRate: nominalRate, transport: transport, isAlive: isAlive, name: name)
    }

    func isConfigurationStale() -> String? {
        let inputFormat = engine.inputNode.inputFormat(forBus: 0)
        return Self.stalenessReason(
            boundDeviceID: boundDeviceID,
            boundNominalRate: boundNominalRate,
            boundEngineRate: sampleRate,
            engineInputRate: inputFormat.sampleRate,
            engineChannels: inputFormat.channelCount,
            needsRebuild: needsRebuild,
            sinkPrepared: sink != nil,
            live: Self.defaultInputSnapshot()
        )
    }

    private func ensureSystemListeners() {
        listeners.installSystemListeners { [weak self] reason in
            Task { @MainActor [weak self] in self?.handleExternalChange(reason: reason) }
        }
    }

    func teardown(reason: String) {
        audioLog.notice("Tearing down audio capture (\(reason, privacy: .public))")
        listeners.removeEngineObserver()
        listeners.removeDeviceListeners()
        if engine.isRunning { engine.stop() }
        engine.reset()
        sink = nil
        resampler = nil
        isStarted = false
        sampleRate = 0
        boundNominalRate = 0
        boundDeviceID = kAudioObjectUnknown
        boundDeviceName = ""
        preRoll = []
        prefix = []
        needsRebuild = false
        engine = AVAudioEngine()
    }

    func invalidate(reason: String) {
        teardown(reason: reason)
        needsRebuild = true
    }

    func prepare() throws {
        ensureSystemListeners()
        if sink != nil {
            if let reason = isConfigurationStale() {
                teardown(reason: reason)
            } else {
                return
            }
        }
        guard let snapshot = Self.defaultInputSnapshot(), snapshot.isAlive else { throw CaptureError.noInputDevice }
        guard !snapshot.isBluetooth else { throw CaptureError.bluetoothInput }

        let input = engine.inputNode
        let hwFormat = input.inputFormat(forBus: 0)
        let outFormat = input.outputFormat(forBus: 0)
        let format = (hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 && hwFormat.commonFormat == .pcmFormatFloat32 && !hwFormat.isInterleaved) ? hwFormat : outFormat
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw CaptureError.unsupportedFormat
        }
        guard let resampler = Resampler(inputRate: format.sampleRate) else { throw CaptureError.unsupportedFormat }

        let node = Self.makeSink(queue)
        engine.attach(node)
        engine.connect(input, to: node, format: format)
        engine.prepare()

        listeners.setEngineObserver(engine: engine) { [weak self] in
            Task { @MainActor [weak self] in self?.handleExternalChange(reason: "AVAudioEngineConfigurationChange") }
        }
        listeners.setDeviceListeners(deviceID: snapshot.deviceID) { [weak self] reason in
            Task { @MainActor [weak self] in self?.handleExternalChange(reason: reason) }
        }

        self.resampler = resampler
        self.sink = node
        self.sampleRate = format.sampleRate
        self.boundNominalRate = snapshot.sampleRate
        self.boundDeviceID = snapshot.deviceID
        self.boundDeviceName = snapshot.name
        self.needsRebuild = false
        audioLog.notice("Prepared audio capture: device=\(snapshot.name, privacy: .public) id=\(snapshot.deviceID) nominalRate=\(snapshot.sampleRate) formatRate=\(format.sampleRate) channels=\(format.channelCount)")
    }

    private func handleExternalChange(reason: String) {
        if reason == "devices changed", isConfigurationStale() == nil { return }
        needsRebuild = true
        audioLog.notice("Audio configuration change detected: \(reason, privacy: .public)")
        onConfigurationChanged?(reason)
    }

    /// Must stay nonisolated: a closure formed inside a @MainActor method inherits main-actor
    /// isolation, and Swift 6 traps when CoreAudio invokes it on the real-time I/O thread.
    private nonisolated static func makeSink(_ queue: SampleQueue) -> AVAudioSinkNode {
        AVAudioSinkNode { timestamp, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers))
            if let data = list.first?.mData {
                _ = ring_write(queue.pointer, data.assumingMemoryBound(to: Float.self), Int(frames), timestamp.pointee.mHostTime)
            }
            return noErr
        }
    }

    /// Recent audio kept while running between dictations, so a new one can start with it.
    private var preRoll: [Float] = []
    /// Audio to convert ahead of the ring's contents at the start of a dictation.
    private var prefix: [Float] = []
    private var scratch = [Float](repeating: 0, count: 8192)
    static let preRollSeconds = 0.5

    func start() throws {
        if let reason = isConfigurationStale() {
            audioLog.notice("Audio graph stale before start (\(reason, privacy: .public)); rebuilding")
            teardown(reason: reason)
            try prepare()
        } else if isStarted && !engine.isRunning {
            audioLog.notice("Audio engine stopped externally; rebuilding")
            teardown(reason: "engine stopped externally")
            try prepare()
        }
        guard !running else { return }
        ring_reset(queue.pointer); preRoll = []
        do {
            try engine.start()
        } catch {
            audioLog.error("engine.start() failed (\(String(describing: error), privacy: .public)); rebuilding once")
            teardown(reason: "start failed")
            try prepare()
            ring_reset(queue.pointer)
            try engine.start()
        }
        isStarted = true
    }

    func rebuildAndRestart(reason: String) throws {
        audioLog.notice("Rebuilding and restarting audio engine (\(reason, privacy: .public))")
        teardown(reason: reason)
        try prepare()
        ring_reset(queue.pointer)
        try engine.start()
        isStarted = true
        level = 0
    }

    func pause() {
        if engine.isRunning { engine.pause() }
        isStarted = false; preRoll = []; prefix = []
    }

    func resetLevel() { level = 0 }

    /// While running without a dictation: drop everything but the last `preRollSeconds` of audio.
    func trimIdle() {
        guard running else { return }
        absorbRing()
    }
    /// Starts a dictation on the running engine. With `keepPreRoll`, the last half second captured
    /// before this call becomes the start of the dictation (warm mic or modifier arming).
    func beginDictation(keepPreRoll: Bool) {
        resampler?.reset(); level = 0
        if keepPreRoll { absorbRing(); prefix = preRoll } else { prefix = [] }
        preRoll = []
    }
    nonisolated static func peakLevel(of samples: [Float], sampleRate: Double) -> Float {
        guard !samples.isEmpty else { return 0 }
        let window = max(1, Int(((sampleRate > 0 ? sampleRate : 48_000) * 0.02).rounded()))
        var peak: Float = 0
        var offset = 0
        while offset < samples.count {
            let end = min(offset + window, samples.count)
            var energy: Float = 0
            for i in offset..<end { energy += samples[i] * samples[i] }
            let db = 20 * log10(max(sqrt(energy / Float(end - offset)), 1e-6))
            peak = max(peak, min(max((db + 55) / 45, 0), 1))
            offset = end
        }
        return peak
    }

    private func absorbRing() {
        let capacity = scratch.count
        while true {
            let count = ring_read(queue.pointer, &scratch, capacity)
            if count == 0 { break }
            preRoll.append(contentsOf: scratch[0..<count])
        }
        let keep = Int(sampleRate * Self.preRollSeconds)
        if preRoll.count > keep { preRoll.removeFirst(preRoll.count - keep) }
    }
    /// Drains everything captured so far as 16 kHz PCM16. `final` flushes the converter's tail.
    /// Input level of the most recent drain, 0…1 (−55 dBFS → 0, −10 dBFS → 1). For the on-screen meter.
    private(set) var level: Float = 0
    func drainPCM16(final: Bool = false) -> Data {
        var out = Data()
        var energy: Float = 0, total = 0
        var drainLevel: Float = 0
        var hadSamples = false
        if !prefix.isEmpty {
            drainLevel = max(drainLevel, Self.peakLevel(of: prefix, sampleRate: sampleRate > 0 ? sampleRate : 48_000))
            hadSamples = true
            out.append(resampler?.convert(prefix) ?? Data())
            prefix = []
        }
        let capacity = scratch.count
        while true {
            let count = ring_read(queue.pointer, &scratch, capacity)
            if count == 0 { break }
            for i in 0..<count { energy += scratch[i] * scratch[i] }
            total += count
            if let resampler {
                let converted = scratch.withUnsafeBufferPointer { buf in
                    resampler.convert(UnsafeBufferPointer(rebasing: buf[0..<count]))
                }
                out.append(converted)
            }
        }
        if total > 0 {
            let db = 20 * log10(max(sqrt(energy / Float(total)), 1e-6))
            drainLevel = max(drainLevel, min(max((db + 55) / 45, 0), 1))
            hadSamples = true
        }
        if hadSamples { level = drainLevel }
        if final { out.append(resampler?.flush() ?? Data()) }
        return out
    }
    enum CaptureError: LocalizedError {
        case unsupportedFormat, bluetoothInput, noInputDevice
        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "Unsupported microphone audio format."
            case .bluetoothInput: "Bluetooth microphones are disabled; pick a built-in or USB mic."
            case .noInputDevice: "No active input microphone found."
            }
        }
    }
}
