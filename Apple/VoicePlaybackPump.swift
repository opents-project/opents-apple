import AVFoundation

/// One pump per engine. Only the serial queue pulls PCM or schedules buffers.
final class VoicePlaybackPump: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.opents.playback", qos: .userInitiated)
    private let player: AVAudioPlayerNode
    private let slots: [PlaybackSlot]
    private let meter: PlaybackQueueMeter
    private let frame: @Sendable () -> Data
    private var active = false

    init(player: AVAudioPlayerNode, format: AVAudioFormat, meter: PlaybackQueueMeter,
         frame: @escaping @Sendable () -> Data) {
        self.player = player
        self.slots = (0..<3).compactMap { _ in PlaybackSlot(format: format) }
        self.meter = meter
        self.frame = frame
    }

    func start() {
        queue.sync {
            active = true
            for index in slots.indices { schedule(index) }
            player.play()
        }
    }

    // Wait for any in-flight schedule before the owner stops or replaces its engine.
    func stop() { queue.sync { active = false } }

    private func schedule(_ index: Int, completion: UInt64? = nil) {
        guard active else { return }
        let slot = slots[index]
        slot.fill(frame())
        meter.scheduled(refilling: completion)
        // Only this slot becomes writable when its own PCM has been consumed.
        player.scheduleBuffer(slot.buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            let completed = self.meter.completed()
            self.queue.async { self.schedule(index, completion: completed) }
        }
    }
}

/// Queue-confined. UniFFI returns interleaved little-endian Float32 on Apple
/// hardware, or no bytes for a silent 20 ms quantum.
final class PlaybackSlot {
    let buffer: AVAudioPCMBuffer
    private var silent = false

    init?(format: AVAudioFormat) {
        guard format.channelCount == 2, !format.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960),
              buffer.floatChannelData != nil else { return nil }
        self.buffer = buffer
        buffer.frameLength = 960
    }

    func fill(_ pcm: Data) {
        let channels = buffer.floatChannelData!
        let left = channels[0], right = channels[1]
        guard pcm.count == 1920 * MemoryLayout<Float>.stride else {
            if !silent {
                left.update(repeating: 0, count: 960)
                right.update(repeating: 0, count: 960)
                silent = true
            }
            return
        }
        silent = false
        pcm.withUnsafeBytes { bytes in
            for i in 0..<960 {
                let offset = i * 2 * MemoryLayout<Float>.stride
                left[i] = bytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
                right[i] = bytes.loadUnaligned(fromByteOffset: offset + MemoryLayout<Float>.stride, as: Float.self)
            }
        }
    }
}

#if os(macOS)
/// One hardware clock for every tab. The lock protects only membership.
/// each pull uses a stable snapshot and records each server before mixing.
final class MacPlaybackMix: @unchecked Sendable {
    typealias Source = @Sendable () -> Data
    private let lock = NSLock()
    private var sources: [Source] = []

    func replace(_ inputs: [Source]) {
        lock.withLock { sources = inputs }
    }

    func next() -> Data {
        let inputs = lock.withLock { sources }
        var result = Data()
        var mixed = false
        for pull in inputs {
            let frame = pull()
            guard frame.count == 1920 * MemoryLayout<Float>.stride else { continue }
            if result.isEmpty {
                result = frame
                continue
            }
            mixed = true
            result.withUnsafeMutableBytes { destination in
                frame.withUnsafeBytes { source in
                    for offset in stride(from: 0, to: frame.count, by: MemoryLayout<Float>.stride) {
                        let sum = destination.loadUnaligned(fromByteOffset: offset, as: Float.self)
                            + source.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        destination.storeBytes(of: sum, toByteOffset: offset, as: Float.self)
                    }
                }
            }
        }
        if mixed {
            result.withUnsafeMutableBytes { bytes in
                for offset in stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.stride) {
                    let value = bytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
                    bytes.storeBytes(of: min(1, max(-1, value)), toByteOffset: offset, as: Float.self)
                }
            }
        }
        return result
    }
}
#endif
