import AVFoundation
import OSLog
import SwiftUI

/// A separate meter owns the input level and the last five seconds of each test.
final class LocalInputMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double?
    private var recent: [[Float]] = []
    // Each metered frame contains 20 ms. Quiet, nonzero input can also display −90 dBFS.
    private var consecutiveZeroFrames = 0
    var receivingOnlyZeros: Bool { lock.withLock { consecutiveZeroFrames >= 100 } }
    var level: Double? { lock.withLock { value } }

    func measure(_ frame: [Float]) {
        let db = MicrophoneCapture.levelDBFS(frame[...])
        lock.withLock {
            value = db
            consecutiveZeroFrames = db == -90 && frame.allSatisfy { $0 == 0 }
                ? min(100, consecutiveZeroFrames + 1) : 0
            if recent.count == 250 { recent.removeFirst() }
            recent.append(frame)
        }
    }

    func playbackData() -> Data? {
        let frames = lock.withLock { recent }
        guard let first = frames.first, first.count == 960 || first.count == 1920 else { return nil }
        let samples = frames.filter { $0.count == first.count }.flatMap { $0 }
        var data = VoiceWave.header(sampleCount: UInt32(samples.count), channels: UInt16(first.count / 960))
        data.append(VoiceWave.pcm(samples))
        return data
    }
}

enum MicrophoneTestInputEvent: Sendable { case configurationChanged, conversionFailed, interrupted }

@MainActor
protocol MicrophoneTestSource: AnyObject {
    var actualInputMode: MicrophoneInputMode? { get }
    func start(meter: LocalInputMeter, preferVoiceProcessing: Bool,
               onEvent: @escaping @MainActor (MicrophoneTestInputEvent) -> Void) throws -> String?
    func stop()
    func refreshVoiceProcessingSettings()
}

extension MicrophoneTestSource {
    var actualInputMode: MicrophoneInputMode? { nil }
    func refreshVoiceProcessingSettings() {}
}

@MainActor
final class MicrophoneTest: ObservableObject {
    enum State: Equatable { case idle, requesting, starting, running, failed(String) }
    @Published private(set) var state = State.idle
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackError: String?
    private(set) var inputName: String?
    var actualInputMode: MicrophoneInputMode? { source?.actualInputMode }
    private var meter: LocalInputMeter?
    private var source: MicrophoneTestSource?
    private var request: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playbackCompletion: Task<Void, Never>?
    var level: Double? { meter?.level }
    var receivingOnlyZeros: Bool { meter?.receivingOnlyZeros == true }

    func refreshVoiceProcessingSettings() { source?.refreshVoiceProcessingSettings() }

    private let permission: () async -> Bool
    private let makeSource: (() -> MicrophoneTestSource)?
    #if os(macOS)
    @Published private(set) var inputDevices: [MacAudioDevice] = []
    @Published private(set) var outputDevices: [MacAudioDevice] = []
    @Published private(set) var outputUID: String?
    @Published private(set) var inputUID: String?
    @Published private(set) var inputMode = MicrophoneInputMode.saved

    func refreshInputDevices() {
        let inventory = MacAudioHardware.inventory()
        inputDevices = inventory?.devices[.input] ?? []
        outputDevices = inventory?.devices[.output] ?? []
    }

    func selectInputDevice(_ uid: String?) {
        guard inputUID != uid else { return }
        inputUID = uid
        restartIfTesting()
    }

    func selectOutputDevice(_ uid: String?) {
        guard outputUID != uid else { return }
        outputUID = uid
        stopPlayback()
        if inputMode == .systemProcessing { restartIfTesting() }
    }

    func selectInputMode(_ mode: MicrophoneInputMode) {
        guard inputMode != mode else { return }
        inputMode = mode
        restartIfTesting()
    }

    private func restartIfTesting() {
        switch state {
        case .requesting, .starting, .running, .failed:
            stop()
            start()
        case .idle:
            break
        }
    }
    #endif

    init(permission: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
         makeSource: (@MainActor () -> MicrophoneTestSource)? = nil) {
        self.permission = permission
        self.makeSource = makeSource
    }

    func start() {
        guard meter == nil, player == nil else { return }
        let run = LocalInputMeter()
        meter = run
        state = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined ? .requesting : .starting
        request = Task { [weak self, permission] in
            guard !Task.isCancelled else { return }
            let allowed = await permission()
            guard let self, !Task.isCancelled, self.meter === run else { return }
            if allowed {
                self.state = .starting
                await Task.yield()
                guard !Task.isCancelled, self.meter === run else { return }
                self.request = nil
                self.open(run)
            } else {
                self.fail(String(localized: "Allow microphone access in Settings to test your input."))
            }
        }
    }

    private func open(_ run: LocalInputMeter, preferVoiceProcessing: Bool = true) {
        #if os(macOS)
        let input = makeSource?() ?? LocalMicrophoneInput(
            inputUID: inputMode == .systemProcessing ? nil : inputUID,
            outputUID: outputUID, mode: inputMode)
        #else
        let input = makeSource?() ?? LocalMicrophoneInput()
        #endif
        source = input
        do {
            let name = try input.start(meter: run, preferVoiceProcessing: preferVoiceProcessing) { [weak self, weak run] event in
                guard let self, let run, self.meter === run else { return }
                if event != .interrupted && preferVoiceProcessing {
                    let next = LocalInputMeter()
                    self.meter = next
                    self.source?.stop()
                    self.open(next, preferVoiceProcessing: false)
                } else {
                    self.fail(String(localized: "Audio input was interrupted. Start the test again."))
                }
            }
            guard meter === run else { return }
            inputName = name
            state = .running
        } catch {
            fail(String(localized: "Microphone unavailable: \(error.localizedDescription)"))
        }
    }

    func stop() {
        stopPlayback()
        playbackError = nil
        meter = nil
        request?.cancel()
        request = nil
        source?.stop()
        source = nil
        inputName = nil
        state = .idle
    }

    func stopPlayback() {
        playbackCompletion?.cancel()
        playbackCompletion = nil
        player?.stop()
        player = nil
        isPlaying = false
    }

    func playRecentAudio() {
        guard state == .running, !isPlaying, let data = meter?.playbackData() else { return }
        playbackError = nil
        do {
            let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
            #if os(macOS)
            if let outputUID {
                guard MacAudioHardware.inventory()?.devices[.output]?.contains(where: { $0.uid == outputUID }) == true else {
                    throw DeviceBindingFailure(side: .output)
                }
                player.currentDevice = outputUID
                guard player.currentDevice == outputUID else {
                    throw DeviceBindingFailure(side: .output)
                }
            }
            #endif
            guard player.play() else {
                throw CocoaError(.fileReadUnknown)
            }
            self.player = player
            isPlaying = true
            playbackCompletion = Task { [weak self] in
                while player.isPlaying {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                self?.stopPlayback()
            }
        } catch {
            playbackError = String(localized: "Playback unavailable: \(error.localizedDescription)")
        }
    }

    private func fail(_ message: String) {
        stop()
        state = .failed(message)
    }
}

#if os(iOS)
@MainActor
final class ConnectedMicrophoneTestSource: MicrophoneTestSource {
    private weak var audio: VoiceAudio?
    private var meter: LocalInputMeter?
    var actualInputMode: MicrophoneInputMode? { audio?.microphoneInputModeInUse }

    init(audio: VoiceAudio) { self.audio = audio }

    func start(meter: LocalInputMeter, preferVoiceProcessing: Bool,
               onEvent: @escaping @MainActor (MicrophoneTestInputEvent) -> Void) throws -> String? {
        guard let audio else {
            throw NSError(domain: "OpenTS", code: 1, userInfo: [NSLocalizedDescriptionKey:
                String(localized: "Audio interrupted.")])
        }
        let name = try audio.beginMicrophonePreview(meter: meter, onEvent: onEvent)
        self.meter = meter
        return name
    }

    func stop() {
        guard let meter else { return }
        self.meter = nil
        audio?.endMicrophonePreview(meter: meter)
    }
}
#endif

@MainActor
private final class LocalMicrophoneInput: MicrophoneTestSource {
    private static let logger = Logger(subsystem: "org.opents.macos", category: "MicrophoneTest")
    private var engine: AVAudioEngine?
    private var gate: CaptureGate?
    private var observers: [NSObjectProtocol] = []
    private(set) var actualInputMode: MicrophoneInputMode?
    #if os(macOS)
    private let inputUID: String?
    private let outputUID: String?
    private let mode: MicrophoneInputMode

    init(inputUID: String?, outputUID: String?, mode: MicrophoneInputMode) {
        self.inputUID = inputUID
        self.outputUID = outputUID
        self.mode = mode
    }
    #endif
    #if os(iOS)
    private var sessionActive = false
    #endif

    func start(meter: LocalInputMeter, preferVoiceProcessing: Bool,
               onEvent: @escaping @MainActor (MicrophoneTestInputEvent) -> Void) throws -> String? {
        func attempt(bind: (AVAudioEngine) throws -> Void, name: (AVAudioEngine) throws -> String?) throws -> String? {
            // Match the call's voice-processing preference and plain-input fallback.
            #if os(macOS)
            let systemProcessingRequested = mode == .systemProcessing
            #else
            let systemProcessingRequested = MicrophoneInputMode.saved == .systemProcessing
            #endif
            for processing in preferVoiceProcessing && systemProcessingRequested ? [true, false] : [false] {
                do {
                    #if os(iOS)
                    guard !VoiceAudio.hasActiveAudioSession else {
                        throw NSError(domain: "OpenTS", code: 1, userInfo: [NSLocalizedDescriptionKey:
                            String(localized: "The microphone test is unavailable while audio is busy.")])
                    }
                    try MicrophoneCapture.activateSession(microphone: true, processing: processing)
                    sessionActive = true
                    #endif
                    let engine = AVAudioEngine()
                    self.engine = engine
                    if processing {
                        try engine.inputNode.setVoiceProcessingEnabled(true)
                        #if os(macOS)
                        VoiceProcessingSettings.apply(to: engine.inputNode)
                        #endif
                    }
                    try bind(engine)
                    let gate = CaptureGate()
                    let inputFormat = engine.inputNode.outputFormat(forBus: 0)
                    let notify: @Sendable (MicrophoneTestInputEvent) -> Void = { [weak self, weak engine] event in
                        Task { @MainActor in
                            guard let self, let engine, self.engine === engine else { return }
                            if event == .configurationChanged, engine.isRunning,
                               engine.inputNode.outputFormat(forBus: 0) == inputFormat { return }
                            onEvent(event)
                        }
                    }
                    try MicrophoneCapture.install(on: engine) { buffer, converter in
                        if !gate.consume(buffer, converter: converter, send: meter.measure) { notify(.conversionFailed) }
                    }
                    self.gate = gate
                    #if os(macOS)
                    if processing { MacAudioHardware.alignVoiceProcessingSampleRates(in: engine) }
                    #endif
                    try engine.start()
                    #if os(iOS)
                    if processing { VoiceProcessingSettings.apply(to: engine.inputNode) }
                    #endif
                    let actual = try name(engine)
                    actualInputMode = processing ? .systemProcessing : .standard
                    observe(engine, notify: notify)
                    gate.configure(held: true, threshold: nil)
                    return actual
                } catch {
                    if processing {
                        Self.logger.error("Voice processing fallback: \(String(reflecting: error), privacy: .public)")
                    }
                    stop()
                    if !processing { throw error }
                }
            }
            return nil
        }
        #if os(macOS)
        let inventory = MacAudioHardware.inventory()
        let available = inventory?.devices[.input] ?? []
        let expected: MacAudioDevice?
        if let inputUID {
            guard let chosen = available.first(where: { $0.uid == inputUID }) else {
                throw DeviceBindingFailure(side: .input)
            }
            expected = chosen
        } else {
            expected = available.first { $0.id == inventory?.defaults[.input] }
        }
        var processingBindings: [DeviceSide: UInt32] = [:]
        return try attempt(bind: { engine in
            var bindings: [DeviceSide: UInt32] = [:]
            let processing = engine.inputNode.isVoiceProcessingEnabled
            if (!processing || inputUID != nil), let expected { bindings[.input] = expected.id }
            if processing, let outputUID {
                guard let output = inventory?.devices[.output]?.first(where: { $0.uid == outputUID }) else {
                    throw DeviceBindingFailure(side: .output)
                }
                bindings[.output] = output.id
            }
            if processing { processingBindings = bindings }
            try MacAudioHardware.bind(bindings, to: engine)
        }, name: { engine in
            let id = MacAudioHardware.inputDeviceID(engine, bindings: processingBindings, defaults: inventory?.defaults ?? [:])
            if engine.inputNode.isVoiceProcessingEnabled {
                let ducking = engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration
                Self.logger.notice("Voice processing readback: input=\(id), expected=\(expected?.id ?? 0), output=\(engine.outputNode.auAudioUnit.deviceID), ducking=\(ducking.duckingLevel.rawValue), adaptive=\(ducking.enableAdvancedDucking.boolValue), muted=\(engine.inputNode.isVoiceProcessingInputMuted)")
            }
            if let expected, id != expected.id { throw DeviceBindingFailure(side: .input) }
            if inventory != nil, !available.contains(where: { $0.id == id }) {
                throw DeviceBindingFailure(side: .input)
            }
            if engine.inputNode.isVoiceProcessingEnabled, let outputUID {
                let outputID = engine.outputNode.auAudioUnit.deviceID
                guard MacAudioHardware.device(outputID)?.uid == outputUID else {
                    throw DeviceBindingFailure(side: .output)
                }
            }
            return MacAudioHardware.device(id)?.name
        })
        #else
        return try attempt(bind: { _ in }, name: { _ in AVAudioSession.sharedInstance().currentRoute.inputs.first?.localizedPortName })
        #endif
    }

    private func observe(_ engine: AVAudioEngine, notify: @escaping @Sendable (MicrophoneTestInputEvent) -> Void) {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            notify(.configurationChanged)
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                notify(.interrupted)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            notify(.interrupted)
        })
        #endif
    }

    func refreshVoiceProcessingSettings() {
        guard let engine, actualInputMode == .systemProcessing else { return }
        VoiceProcessingSettings.apply(to: engine.inputNode)
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let gate {
            gate.configure(held: false, threshold: nil)
            engine?.inputNode.removeTap(onBus: 0)
        }
        gate = nil
        engine?.stop()
        engine = nil
        actualInputMode = nil
        #if os(iOS)
        if sessionActive, !VoiceAudio.hasActiveAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        sessionActive = false
        #endif
    }
}
