import AVFoundation
#if os(iOS)
import OSLog

extension AVAudioSessionPortDescription {
    var localizedPortName: String {
        switch portType {
        case .builtInMic: String(localized: "Built-in microphone")
        case .builtInSpeaker: String(localized: "Built-in speaker")
        case .builtInReceiver: String(localized: "Earpiece")
        default: portName
        }
    }
}
#endif

enum MicrophoneInputMode: String {
    case systemProcessing, standard
    #if os(macOS)
    static let key = "audio.macMicrophoneInputMode"
    #else
    static let key = "audio.iosMicrophoneInputMode"
    #endif

    static var saved: Self {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .systemProcessing
    }
}

enum VoiceProcessingSettings {
    static let automaticGainKey = "audio.systemVoiceAutomaticGain"

    enum Level: String, CaseIterable {
        case systemDefault, minimum, medium, maximum

        var systemValue: AVAudioVoiceProcessingOtherAudioDuckingConfiguration.Level {
            switch self {
            case .systemDefault: .default
            case .minimum: .min
            case .medium: .mid
            case .maximum: .max
            }
        }
    }

    static let levelKey = "audio.otherAppsDuckingLevel"
    static let adaptiveKey = "audio.otherAppsAdaptiveDucking"

    static var currentLevel: Level {
        if let stored = UserDefaults.standard.string(forKey: levelKey), let level = Level(rawValue: stored) {
            return level
        }
        #if os(macOS)
        let old = UserDefaults.standard.object(forKey: "audio.reduceOtherAppDucking") as? Bool
        return old == false ? .systemDefault : .minimum
        #else
        // Maintain the previous iOS behavior until the user chooses a level.
        return .systemDefault
        #endif
    }

    static func apply(to node: AVAudioInputNode) {
        guard node.isVoiceProcessingEnabled else { return }
        node.isVoiceProcessingAGCEnabled = UserDefaults.standard.object(forKey: automaticGainKey) as? Bool ?? true
        node.voiceProcessingOtherAudioDuckingConfiguration = .init(
            enableAdvancedDucking: ObjCBool(UserDefaults.standard.bool(forKey: adaptiveKey)),
            duckingLevel: currentLevel.systemValue
        )
    }
}

enum MicrophoneCapture {
    static var isAuthorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    #if os(iOS)
    static let preferredInputKey = "audio.iosPreferredInput"
    private static let routeLogger = Logger(subsystem: "org.opents.ios", category: "AudioRoute")

    static func applyPreferredInput(to session: AVAudioSession = .sharedInstance()) {
        let uid = UserDefaults.standard.string(forKey: preferredInputKey)
        let preferred = session.availableInputs?.first { $0.uid == uid }
        guard session.preferredInput?.uid != preferred?.uid else { return }
        do {
            try session.setPreferredInput(preferred)
        } catch {
            routeLogger.error("Could not set preferred audio input: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func activateSession(microphone: Bool, processing: Bool, alreadyActive: Bool = false,
                                defaultToSpeaker: Bool = true) throws {
        let session = AVAudioSession.sharedInstance()
        let category: AVAudioSession.Category = microphone ? .playAndRecord : .playback
        let mode: AVAudioSession.Mode = microphone && processing ? .voiceChat : .default
        var options: AVAudioSession.CategoryOptions = microphone ? [.allowBluetoothHFP] : []
        if microphone && defaultToSpeaker { options.insert(.defaultToSpeaker) }
        let configurationChanged = session.category != category || session.mode != mode || session.categoryOptions != options
        if configurationChanged {
            try session.setCategory(category, mode: mode, options: options)
        }
        if microphone && !session.allowHapticsAndSystemSoundsDuringRecording {
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        }
        if !alreadyActive || configurationChanged { try session.setActive(true) }
        if microphone { applyPreferredInput(to: session) }
    }
    #endif

    static func install(on engine: AVAudioEngine,
                        receive: @escaping @Sendable (AVAudioPCMBuffer, AVAudioConverter) -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: min(2, format.channelCount)),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw NSError(domain: "OpenTS", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Microphone format unavailable")])
        }
        #if os(macOS)
        if input.isVoiceProcessingEnabled, format.channelCount > 2 {
            // Voice Processing I/O can expose the aggregate device's channel count.
            // Keep the microphone pair instead of inferring a surround downmix.
            converter.channelMap = [0, 1]
        }
        #endif
        input.installTap(onBus: 0, bufferSize: 960, format: format) { buffer, _ in receive(buffer, converter) }
    }

    static func levelDBFS(_ frame: ArraySlice<Float>) -> Double {
        guard !frame.isEmpty else { return -90 }
        let power = frame.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(frame.count)
        guard power.isFinite else { return -90 }
        return min(0, 10 * log10(max(power, 1e-9)))
    }
}

/// The input tap may run concurrently with button and device changes.
final class CaptureGate: @unchecked Sendable {
    struct Preview: Sendable {
        let measure: @Sendable ([Float]) -> Void
        let conversionFailed: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var held = false
    // Only accessed under lock. The converter writes synchronously and no
    // pointer to this scratch buffer escapes consume().
    private var converted: AVAudioPCMBuffer?
    private var remainder: [Float] = []
    private var preview: Preview?

    private var threshold: Double?
    private var calibration: [Double]?
    private var tailFrames = 0
    private var level = -90.0

    var reading: (level: Double, active: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (level, held || tailFrames > 0)
    }

    func configure(held value: Bool, threshold newThreshold: Double?) {
        lock.lock()
        defer { lock.unlock() }
        if (threshold == nil) != (newThreshold == nil) || (!value && newThreshold == nil) {
            remainder.removeAll(keepingCapacity: true)
            tailFrames = 0
            level = -90
        }
        held = value
        threshold = newThreshold
    }

    func setPreview(_ preview: Preview?) {
        lock.withLock {
            self.preview = preview
            // Discard partial samples and reset the converter across the preview boundary.
            epoch = 0
            remainder.removeAll(keepingCapacity: true)
            tailFrames = 0
            level = -90
        }
    }

    func startCalibration() {
        lock.withLock {
            calibration = []
            remainder.removeAll(keepingCapacity: true)
            tailFrames = 0
        }
    }

    func endCalibration() -> Double? {
        lock.withLock {
            let samples = calibration
            calibration = nil
            remainder.removeAll(keepingCapacity: true)
            tailFrames = 0
            guard let samples else { return nil }
            return Self.recommendedThreshold(samples)
        }
    }

    static func recommendedThreshold(_ samples: [Double]) -> Double? {
        guard samples.count >= 50 else { return nil }
        let sorted = samples.sorted()
        let noise = sorted[(sorted.count - 1) * 9 / 10]
        guard noise < -22 else { return nil }
        return max(-70, (noise + 12).rounded(.up))
    }

    @discardableResult
    func consume(_ input: AVAudioPCMBuffer, converter: AVAudioConverter, epoch newEpoch: UInt64 = 1, send: ([Float]) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let newEpoch = preview == nil ? newEpoch : 1
        if epoch != newEpoch {
            converter.reset()
            remainder.removeAll(keepingCapacity: true)
            tailFrames = 0
            level = -90
            epoch = newEpoch
        }
        guard epoch != 0, preview != nil || held || threshold != nil || calibration != nil else { return true }
        let format = converter.outputFormat
        let capacity = ceil(Double(input.frameLength) * format.sampleRate / input.format.sampleRate) + 32
        if converted?.format != format {
            converted = nil
            remainder.removeAll(keepingCapacity: true)
        }
        if (converted?.frameCapacity ?? 0) < UInt32(capacity) {
            converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(capacity))
        }
        guard let output = converted else {
            preview?.conversionFailed()
            return false
        }
        output.frameLength = 0
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, result in
            if supplied { result.pointee = .noDataNow; return nil }
            supplied = true
            result.pointee = .haveData
            return input
        }
        guard status != .error, let channels = output.floatChannelData else {
            preview?.conversionFailed()
            return false
        }
        let count = Int(output.frameLength)
        let width = Int(format.channelCount)
        let samplesPerPacket = 960 * width
        remainder.reserveCapacity(samplesPerPacket)
        var cursor = 0
        while cursor < count {
            let end = min(count, cursor + (samplesPerPacket - remainder.count) / width)
            if width == 1 {
                remainder.append(contentsOf: UnsafeBufferPointer(start: channels[0] + cursor, count: end - cursor))
            } else {
                for i in cursor..<end {
                    remainder.append(channels[0][i])
                    remainder.append(channels[1][i])
                }
            }
            cursor = end
            guard remainder.count == samplesPerPacket else { break }
            // The packet is a value. Swift keeps its storage when a preview,
            // recording or asynchronous sender retains that packet.
            if let preview {
                preview.measure(remainder)
            } else if calibration != nil {
                level = MicrophoneCapture.levelDBFS(remainder[...])
                if calibration.map({ $0.count < 150 }) == true { calibration?.append(level) }
            } else if let threshold {
                level = MicrophoneCapture.levelDBFS(remainder[...])
                if level >= threshold { tailFrames = 13 }
                if tailFrames > 0 {
                    send(remainder)
                    tailFrames -= 1
                }
            } else {
                send(remainder)
            }
            remainder.removeAll(keepingCapacity: true)
        }
        return true
    }
}
