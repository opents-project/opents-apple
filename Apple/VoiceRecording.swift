import Foundation

enum VoiceWave {
    static func header(sampleCount: UInt32, channels: UInt16, sampleRate: UInt32 = 48_000) -> Data {
        let bytes = sampleCount * 2
        let bytesPerFrame = channels * 2
        var data = Data("RIFF".utf8)
        append(bytes + 36, to: &data)
        data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16), to: &data)
        append(UInt16(1), to: &data)
        append(channels, to: &data)
        append(sampleRate, to: &data)
        append(UInt32(bytesPerFrame) * sampleRate, to: &data)
        append(bytesPerFrame, to: &data)
        append(UInt16(16), to: &data)
        data.append(Data("data".utf8))
        append(bytes, to: &data)
        return data
    }

    static func quantize(_ sample: Float) -> Int16 {
        Int16((sample.isFinite ? min(1, max(-1, sample)) : 0) * 32_767).littleEndian
    }

    static func pcm(_ samples: [Float]) -> Data {
        samples.map(quantize).withUnsafeBytes { Data($0) }
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}

final class VoiceRecordingFile: @unchecked Sendable {
    let url: URL
    private let directory: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OpenTS-Recording-\(UUID())", isDirectory: true)
        let name = Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("OpenTS-\(name).wav")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: url.path, contents: VoiceWave.header(sampleCount: 0, channels: 2),
                                             attributes: [.posixPermissions: 0o600]) else {
            try? FileManager.default.removeItem(at: directory)
            throw CocoaError(.fileWriteUnknown)
        }
        self.directory = directory
        self.url = url
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// Bound the input queue so a slow disk never stalls the microphone or playback callbacks.
final class VoiceRecording: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.opents.call-recording", qos: .utility)
    private let lock = NSLock()
    private var accepting = true
    private var queued = 0
    private var microphoneFrames: [[Float]] = []
    private let file: VoiceRecordingFile
    private let handle: FileHandle
    private let onStop: @Sendable (VoiceRecording) -> Void
    private var failure: Error?
    private var sampleCount: UInt32 = 0
    // Owned by the serial writer. FileHandle finishes each write before reuse.
    private var encoded = Data(count: 1920 * MemoryLayout<Int16>.stride)

    init(onStop: @escaping @Sendable (VoiceRecording) -> Void) throws {
        file = try VoiceRecordingFile()
        handle = try FileHandle(forUpdating: file.url)
        try handle.seekToEnd()
        self.onStop = onStop
    }

    func capture(_ samples: [Float]) {
        guard samples.count == 960 || samples.count == 1920 else { return }
        lock.withLock {
            guard accepting else { return }
            if microphoneFrames.count == 5 { microphoneFrames.removeFirst() }
            microphoneFrames.append(samples)
        }
    }

    func playback(_ pcm: Data) {
        lock.withLock {
            guard accepting else { return }
            if queued == 64 {
                accepting = false
                queue.async {
                    self.failure = CocoaError(.fileWriteUnknown)
                    self.onStop(self)
                }
                return
            }
            let mic = microphoneFrames.isEmpty ? nil : microphoneFrames.removeFirst()
            queued += 1
            queue.async {
                self.write(playback: pcm, microphone: mic)
                self.lock.withLock { self.queued -= 1 }
            }
        }
    }

    private func write(playback: Data, microphone: [Float]?) {
        guard failure == nil else { return }
        // Stop before exceeding the RIFF size field.
        guard sampleCount <= (UInt32.max - 36) / 2 - 1920 else {
            halt()
            return
        }
        // A silent remote frame still advances the clock and carries local
        // speech. The queue captures both inputs by value, never a player slot.
        let hasAudio = playback.count == 1920 * MemoryLayout<Float>.stride
        if !hasAudio && microphone == nil {
            encoded.resetBytes(in: 0..<encoded.count)
        } else {
            let divisor = microphone?.count == 960 ? 2 : 1
            playback.withUnsafeBytes { source in
                encoded.withUnsafeMutableBytes { destination in
                    for i in 0..<1920 {
                        var sample = hasAudio
                            ? source.loadUnaligned(fromByteOffset: i * MemoryLayout<Float>.stride, as: Float.self)
                            : 0
                        if let microphone { sample += microphone[i / divisor] }
                        destination.storeBytes(of: VoiceWave.quantize(sample),
                                               toByteOffset: i * MemoryLayout<Int16>.stride, as: Int16.self)
                    }
                }
            }
        }
        do {
            try handle.write(contentsOf: encoded)
            sampleCount += 1920
        } catch {
            failure = error
            halt()
        }
    }

    private func halt() {
        stopAcceptingAudio()
        onStop(self)
    }

    func stopAcceptingAudio() {
        lock.withLock {
            accepting = false
            microphoneFrames.removeAll()
        }
    }

    func finish() async throws -> VoiceRecordingFile? {
        stopAcceptingAudio()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    if let failure = self.failure { throw failure }
                    try self.handle.seek(toOffset: 0)
                    try self.handle.write(contentsOf: VoiceWave.header(sampleCount: self.sampleCount, channels: 2))
                    try self.handle.close()
                    continuation.resume(returning: self.sampleCount > 0 ? self.file : nil)
                } catch {
                    try? self.handle.close()
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

final class VoiceRecordingFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var recording: VoiceRecording?

    func set(_ recording: VoiceRecording?) { lock.withLock { self.recording = recording } }
    func capture(_ samples: [Float]) { lock.withLock { recording }?.capture(samples) }
    func playback(_ pcm: Data) { lock.withLock { recording }?.playback(pcm) }
}
