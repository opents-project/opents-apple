import AVFoundation
import Combine
import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
final class VoiceAudio: ObservableObject {
    @Published private(set) var microphone = false
    @Published private(set) var output = false
    @Published private(set) var talking = false
    @Published private(set) var message: String?

    @Published private(set) var captureMode = VoiceCaptureMode.pushToTalk
    var voiceActivated: Bool { captureMode == .voiceActivation }
    static let thresholdRange = -70.0 ... -10.0
    @Published private(set) var threshold = -40.0
    @Published private(set) var continuousArmed = false
    @Published private(set) var calibrating = false
    @Published private(set) var calibrationFailed = false
    private var calibrationTask: Task<Void, Never>?
    @Published private(set) var recordingActive = false
    @Published private(set) var recordingStarting = false
    @Published private(set) var recordingFinishing = false
    @Published private(set) var recordingFile: VoiceRecordingFile?
    @Published private(set) var recordingError: String?
    private var recording: VoiceRecording?
    private var recordingSession: (session: Session, generation: UInt64)?
    private var recordingRevision: UInt64 = 0
    private let recordingFeed = VoiceRecordingFeed()
    var reading: (level: Double, active: Bool) { gate.reading }
    @Published private(set) var standardInput = false

    @Published private(set) var voice: Voice?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playbackPump: VoicePlaybackPump?
    private var playbackVolumeObservation: AnyCancellable?
    private(set) var playbackMeter = PlaybackQueueMeter()
    private var observer: NSObjectProtocol?
    #if os(iOS)
    @Published private(set) var audioInterrupted = false
    @Published private(set) var speakerOverride = false
    @Published private(set) var microphoneInputModeInUse: MicrophoneInputMode?
    private var sessionObservers: [NSObjectProtocol] = []
    private var audioSessionRevision: UInt64 = 0
    private var interruptedSettings: (mic: Bool, play: Bool)?
    private static let sessionUsers = NSHashTable<VoiceAudio>(options: [.weakMemory, .objectPointerPersonality])
    static var hasActiveAudioSession: Bool { !sessionUsers.allObjects.isEmpty }
    private var usesAudioSession: Bool { Self.sessionUsers.contains(self) }
    private var lastEngineRecovery: ContinuousClock.Instant?
    private struct MicrophonePreview {
        let meter: LocalInputMeter
        let temporaryInput: Bool
        let onEvent: @MainActor (MicrophoneTestInputEvent) -> Void
    }
    private var microphonePreview: MicrophonePreview?
    private var supportsSpeakerOverride: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    var canToggleSpeaker: Bool {
        supportsSpeakerOverride && tabSelected && usesAudioSession && engine != nil && !audioInterrupted
            && AVAudioSession.sharedInstance().category == .playAndRecord
    }

    func toggleSpeaker() {
        guard canToggleSpeaker else { return }
        let enabled = !speakerOverride
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none)
            speakerOverride = enabled
            lastEngineRecovery = nil
        } catch {
            message = String(localized: "Could not change speaker output: \(error.localizedDescription)")
        }
    }
    #endif
    private var installedTap = false
    private var gate = CaptureGate()
    private let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    @Published private var requestedOutput = true
    @Published private var resumeMicrophone = false
    private var serverKey: String?
    private var microphonePreferenceKey: String? { serverKey.map { "connectionMicrophoneMuted.v1." + $0 } }
    private var microphoneMuted = false
    private var microphoneRequest: UInt64 = 0
    private var tabSelected = true

    func connect(_ voice: Voice, serverKey: String) {
        disconnect(preservingPreferences: true)
        if serverKey != self.serverKey {
            self.serverKey = serverKey
            microphoneMuted = microphonePreferenceKey.map { UserDefaults.standard.bool(forKey: $0) } ?? false
            requestedOutput = true
        }
        threshold = UserDefaults.standard.object(forKey: "voiceActivationThreshold.v1." + serverKey) as? Double ?? -40
        applyCaptureMode(.saved(for: serverKey))
        resumeMicrophone = !microphoneMuted && MicrophoneCapture.isAuthorized
        self.voice = voice
        #if os(iOS)
        activateConnectionAudio()
        #else
        if tabSelected { activateConnectionAudio() }
        #endif
    }

    func setThreshold(_ value: Double) {
        threshold = min(Self.thresholdRange.upperBound, max(Self.thresholdRange.lowerBound, value))
        if let serverKey {
            UserDefaults.standard.set(threshold, forKey: "voiceActivationThreshold.v1." + serverKey)
        }
        updateTransmission()
    }

    func setCaptureMode(_ mode: VoiceCaptureMode) {
        if let serverKey { mode.save(for: serverKey) }
        applyCaptureMode(mode)
    }

    private func applyCaptureMode(_ mode: VoiceCaptureMode) {
        guard mode != captureMode else { return }
        captureMode = mode
        resetTalkControls()
    }

    func setMicrophone(_ on: Bool) async {
        guard let original = voice else { return }
        microphoneRequest &+= 1
        let request = microphoneRequest
        if on && !MicrophoneCapture.isAuthorized {
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard voice === original, request == microphoneRequest else { return }
            guard allowed else {
                message = String(localized: "Allow microphone access in System Settings to talk.")
                return
            }
        }
        microphoneMuted = !on
        if let microphonePreferenceKey {
            UserDefaults.standard.set(microphoneMuted, forKey: microphonePreferenceKey)
        }
        resumeMicrophone = on
        #if os(iOS)
        if interruptedSettings != nil {
            interruptedSettings?.mic = on
            if tabSelected { microphone = on }
            return
        }
        #endif
        guard tabSelected else { return }
        if installedTap {
            microphone = on
            publishDevices()
            return
        }
        configure(mic: on, play: requestedOutput)
    }

    func toggleOutput() {
        guard voice != nil else { return }
        #if os(iOS)
        if interruptedSettings != nil {
            interruptedSettings?.play.toggle()
            output = interruptedSettings?.play ?? false
            requestedOutput = output
            return
        }
        if !tabSelected {
            requestedOutput.toggle()
            if let player {
                output = requestedOutput
                player.volume = output ? 1 : 0
                publishDevices()
            } else if requestedOutput {
                activateConnectionAudio()
            }
            return
        }
        #else
        guard tabSelected else {
            requestedOutput.toggle()
            return
        }
        #endif
        guard let player else { configure(mic: microphone, play: true); return }
        output.toggle()
        requestedOutput = output
        player.volume = output ? 1 : 0
        if !output { stopRecording() }
        publishDevices()
    }

    private func publishDevices() {
        #if os(macOS)
        // Muting an existing Voice Processing I/O route does not require a rebuild.
        if installedTap, let input = engine?.inputNode, input.isVoiceProcessingEnabled,
           input.isVoiceProcessingInputMuted != !microphone {
            input.isVoiceProcessingInputMuted = !microphone
        }
        #endif
        resetTalkControls()
        publishDeviceState()
    }

    private func publishDeviceState() {
        #if os(iOS)
        let captureMuted = !microphone || microphonePreview != nil
        #else
        let captureMuted = !microphone
        #endif
        voice?.setDevices(microphone: installedTap, output: player != nil,
                          micMuted: installedTap && captureMuted, outputMuted: player != nil && !output)
    }

    private var channelAllowsTransmission = true

    func setChannelAllowsTransmission(_ allowed: Bool) {
        guard channelAllowsTransmission != allowed else { return }
        channelAllowsTransmission = allowed
        resetTalkControls()
    }

    private var buttonHeld = false
    private var shortcutHeld = false
    var channelTalking: Bool { talking }
    private var transmissionChannel: UInt64?

    func updateTransmissionChannel(_ channel: UInt64?) {
        guard transmissionChannel != channel else { return }
        transmissionChannel = channel
        resetTalkControls()
        stopRecording()
    }

    func setTabSelected(_ selected: Bool) {
        guard tabSelected != selected else { return }
        tabSelected = selected
        #if os(iOS)
        guard voice != nil else { return }
        if !selected {
            if interruptedSettings == nil { resumeMicrophone = microphone }
            suspendManualCapture()
            clearSpeakerOverride()
        }
        if interruptedSettings == nil { activateConnectionAudio() }
        #else
        if selected {
            loadShortcutPreferences()
            if voice != nil { activateConnectionAudio() }
        } else {
            resumeMicrophone = microphone
            deactivateConnectionAudio()
        }
        #endif
    }

    private func activateConnectionAudio() {
        #if os(macOS)
        macMicrophoneInputMode = MicrophoneInputMode.saved
        devices = MacDeviceSelection(serverKey: serverKey)
        devices.inventory = MacAudioHardware.inventory()
        deviceMonitor = MacDeviceMonitor { [weak self] in self?.refreshDevices() }
        #elseif os(iOS)
        observeSession()
        #endif
        configure(mic: tabSelected && resumeMicrophone && MicrophoneCapture.isAuthorized, play: requestedOutput)
    }

    private func deactivateConnectionAudio() {
        #if os(macOS)
        deviceMonitor = nil
        #elseif os(iOS)
        interruptMicrophonePreview()
        audioSessionRevision &+= 1
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
        sessionObservers.removeAll()
        interruptedSettings = nil
        audioInterrupted = false
        lastEngineRecovery = nil
        #endif
        stopEngine()
        #if os(iOS)
        clearSpeakerOverride()
        leaveAudioSession()
        #endif
    }

    #if os(macOS)
    func refreshOtherAudioDucking() {
        guard let engine, microphone else { return }
        VoiceProcessingSettings.apply(to: engine.inputNode)
    }

    @Published private(set) var macMicrophoneInputMode = MicrophoneInputMode.saved

    func setMicrophoneInputMode(_ mode: MicrophoneInputMode) {
        guard mode != macMicrophoneInputMode else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: MicrophoneInputMode.key)
        macMicrophoneInputMode = mode
        // Respect microphone mute; rebuild a live engine without enabling a muted mic.
        if tabSelected, voice != nil { configure(mic: resumeMicrophone && MicrophoneCapture.isAuthorized, play: requestedOutput) }
    }

    @Published private(set) var devices = MacDeviceSelection()
    private var deviceMonitor: MacDeviceMonitor?
    #endif
    private var captureRoute: VoiceCaptureRoute?
    @Published private(set) var activeTalkGroup: UUID?
    private var talkGroupSource: Voice?

    var canStartTalkGroup: Bool {
        #if os(iOS)
        guard microphonePreview == nil, !audioInterrupted else { return false }
        #endif
        return tabSelected && microphone && output && installedTap && captureRoute != nil
            && !buttonHeld && !shortcutHeld && !calibrating
    }

    func beginTalkGroup(_ id: UUID, open: () -> [TalkGroupRoute],
                        archive: (@Sendable (Data, [String], Date) -> Void)? = nil) -> Bool {
        guard activeTalkGroup == nil, canStartTalkGroup, let captureRoute, let voice else { return false }
        gate.configure(held: false, threshold: nil)
        voice.setChannelCaptureSuppressed(suppressed: true)
        talkGroupSource = voice
        talking = false
        activeTalkGroup = id
        captureRoute.setGroup(TalkGroupCapture(routes: open(), archive: archive))
        return true
    }

    func endTalkGroup(_ id: UUID? = nil, resume: Bool = true) {
        guard let activeTalkGroup, id == nil || id == activeTalkGroup else { return }
        captureRoute?.setGroup(nil)
        talkGroupSource?.setChannelCaptureSuppressed(suppressed: false)
        talkGroupSource = nil
        self.activeTalkGroup = nil
        if resume { updateTransmission() }
    }
    #if os(macOS)
    var hasInputRoute: Bool { installedTap }
    var hasOutputRoute: Bool { player != nil }

    func selectDevice(_ side: DeviceSide, uid: String?) {
        guard tabSelected else { return }
        let previous = devices.preferred[side]
        devices.choose(side, uid: uid)
        if previous != devices.preferred[side], voice != nil, side == .output || resumeMicrophone {
            configure(mic: resumeMicrophone && MicrophoneCapture.isAuthorized, play: requestedOutput)
        }
    }

    func refreshDevices() {
        guard tabSelected, voice != nil else { return }
        if devices.updateInventory(MacAudioHardware.inventory(), microphone: installedTap, outputActive: player != nil,
                                   followsSystemInput: macMicrophoneInputMode == .systemProcessing) {
            configure(mic: microphone, play: requestedOutput)
        }
    }

    func handoffAudio(to target: VoiceAudio) {
        target.macMicrophoneInputMode = MicrophoneInputMode.saved
        var targetDevices = MacDeviceSelection(serverKey: target.serverKey)
        let targetMic = target.resumeMicrophone && MicrophoneCapture.isAuthorized
        guard tabSelected, !target.tabSelected, target.engine == nil,
              let engine, engine.isRunning, let player, let targetVoice = target.voice,
              installedTap == targetMic,
              macMicrophoneInputMode == target.macMicrophoneInputMode,
              devices.preferred == targetDevices.preferred else { return }

        // Stop submitting or playing the old connection before changing either route.
        tabSelected = false
        resumeMicrophone = microphone
        suspendManualCapture()
        stopRecording()
        captureRoute?.replace(nil)
        voice?.setDevices(microphone: false, output: false, micMuted: false, outputMuted: false)
        playbackVolumeObservation = nil
        playbackPump?.stop()
        player.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        deviceMonitor = nil

        target.tabSelected = true
        target.engine = engine
        target.player = player
        target.installedTap = installedTap
        target.microphone = targetMic
        target.output = target.requestedOutput
        target.standardInput = standardInput
        target.message = standardInput ? String(localized: "Voice processing unavailable. Using standard microphone input.") : nil
        targetDevices.inventory = devices.inventory
        targetDevices.actual = devices.actual
        target.devices = targetDevices
        target.captureRoute = captureRoute
        target.gate = CaptureGate()
        captureRoute?.replace(.init(voice: targetVoice, gate: target.gate, recordingFeed: target.recordingFeed))

        self.engine = nil
        self.player = nil
        installedTap = false
        microphone = false
        output = false
        captureRoute = nil
        playbackPump = nil
        playbackMeter = PlaybackQueueMeter()
        devices.actual = [:]
        resetTalkControls()

        target.loadShortcutPreferences()
        player.volume = target.output ? 1 : 0
        target.startPlayback(player, voice: targetVoice)
        target.publishDevices()
        target.observeMacAudio(engine)
    }

    private func observeMacAudio(_ engine: AVAudioEngine) {
        if deviceMonitor == nil {
            deviceMonitor = MacDeviceMonitor { [weak self] in self?.refreshDevices() }
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) {
            [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.configure(mic: self.microphone, play: self.output)
            }
        }
    }

    @Published var globalShortcut = UserDefaults.standard.bool(forKey: "globalTalkShortcut") {
        didSet {
            UserDefaults.standard.set(globalShortcut, forKey: "globalTalkShortcut")
            resetTalkControls()
        }
    }
    @Published private(set) var shortcutUnavailable = false

    private func loadShortcutPreferences() {
        let talk = UserDefaults.standard.bool(forKey: "globalTalkShortcut")
        if globalShortcut != talk { globalShortcut = talk }
    }

    func shortcutRegistrationRecovered() {
        shortcutUnavailable = false
    }

    func setShortcutHeld(_ held: Bool) {
        shortcutHeld = held && activeTalkGroup == nil
        updateTransmission()
    }

    #endif

    var microphoneEnabledForTab: Bool { tabSelected ? microphone : resumeMicrophone }
    var outputEnabledForTab: Bool { tabSelected ? output : requestedOutput }

    private func resetTalkControls() {
        suspendManualCapture()
        #if os(macOS)
        let canUseShortcuts = canTransmit && captureMode == .pushToTalk
        if canUseShortcuts && globalShortcut {
            shortcutUnavailable = !TalkHotKey.shared.activate(for: self)
        } else {
            TalkHotKey.shared.deactivate(for: self)
            shortcutUnavailable = false
        }
        #endif
        updateTransmission()
    }

    func press(_ held: Bool) {
        guard tabSelected || !held else { return }
        guard activeTalkGroup == nil || !held else { return }
        buttonHeld = held
        updateTransmission()
    }

    func setContinuousTransmission(_ armed: Bool) {
        continuousArmed = armed && captureMode == .continuous && canTransmit
        updateTransmission()
    }

    private func suspendManualCapture() {
        endTalkGroup(resume: false)
        gate.configure(held: false, threshold: nil)
        buttonHeld = false
        shortcutHeld = false
        continuousArmed = false
        cancelCalibration(resume: false)
        talking = false
    }

    func releaseViewCapture() {
        buttonHeld = false
        continuousArmed = false
        cancelCalibration(resume: false)
        updateTransmission()
    }

    func calibrateActivation() {
        guard voiceActivated, canTransmit, activeTalkGroup == nil, !calibrating else { return }
        calibrationFailed = false
        calibrating = true
        gate.startCalibration()
        updateTransmission()
        let calibratedGate = gate
        calibrationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, calibratedGate === gate else { return }
            let result = gate.endCalibration()
            calibrating = false
            calibrationTask = nil
            calibrationFailed = result == nil
            if let result { setThreshold(result) }
            updateTransmission()
        }
    }

    func cancelCalibration(resume: Bool = true) {
        guard calibrating else { return }
        calibrationTask?.cancel()
        calibrationTask = nil
        _ = gate.endCalibration()
        calibrating = false
        if resume { updateTransmission() }
    }

    var canRecord: Bool {
        recordingRouteAvailable && !recordingStarting && !recordingActive && !recordingFinishing && recordingFile == nil
    }

    private var recordingRouteAvailable: Bool {
        tabSelected && output && player != nil && transmissionChannel != nil
    }

    func startRecording(session: Session, generation: UInt64, channel: UInt64) {
        guard canRecord, transmissionChannel == channel else { return }
        let revision = recordingRevision
        recordingStarting = true
        recordingError = nil
        Task { [weak self] in
            let failure = await session.changeTalkPower(change: .recording(enabled: true), channel: channel, generation: generation)
            defer { self?.recordingStarting = false }
            if let failure {
                if let self, revision == recordingRevision {
                    recordingError = Self.recordingStatusMessage(failure)
                }
                if case .notConfirmed = failure { _ = await Self.clearRecordingStatus(session, generation: generation) }
                if case .channelChanged = failure { _ = await Self.clearRecordingStatus(session, generation: generation) }
                return
            }
            guard let self, revision == recordingRevision, recordingRouteAvailable, transmissionChannel == channel else {
                _ = await Self.clearRecordingStatus(session, generation: generation)
                return
            }
            do {
                let writer = try VoiceRecording { [weak self] writer in
                    Task { @MainActor in
                        guard self?.recording === writer else { return }
                        self?.stopRecording()
                    }
                }
                recording = writer
                recordingSession = (session, generation)
                recordingFeed.set(writer)
                recordingActive = true
            } catch {
                recordingError = error.localizedDescription
                _ = await Self.clearRecordingStatus(session, generation: generation)
            }
        }
    }

    func stopRecording() {
        recordingRevision &+= 1
        guard let recording else { return }
        recording.stopAcceptingAudio()
        let connection = recordingSession
        recordingSession = nil
        recordingFeed.set(nil)
        self.recording = nil
        recordingActive = false
        recordingFinishing = true
        Task { [weak self] in
            if let connection {
                let failure = await Self.clearRecordingStatus(connection.session, generation: connection.generation)
                if let failure { self?.recordingError = Self.recordingStatusMessage(failure) }
            }
            do {
                self?.recordingFile = try await recording.finish()
            } catch {
                self?.recordingError = error.localizedDescription
            }
            self?.recordingFinishing = false
        }
    }

    private static func clearRecordingStatus(_ session: Session, generation: UInt64) async -> TalkPowerFailure? {
        for attempt in 0..<8 {
            let snapshot = session.snapshot()
            guard snapshot.audioGeneration == generation, !snapshot.reconnecting,
                  let channel = snapshot.currentChannel else { return nil }
            let failure = await session.changeTalkPower(change: .recording(enabled: false), channel: channel, generation: generation)
            switch failure {
            case .busy?, .channelChanged?:
                if attempt == 7 { return failure }
                try? await Task.sleep(for: .milliseconds(250))
            default:
                return failure
            }
        }
        return nil
    }

    private static func recordingStatusMessage(_ failure: TalkPowerFailure) -> String {
        switch failure {
        case .permissionDenied(let permission):
            if let permission {
                return String(localized: "The server denied recording (permission ID: \(String(permission))).")
            }
            return String(localized: "The server denied recording.")
        case .notConfirmed:
            return String(localized: "The server did not confirm the recording status.")
        case .busy:
            return String(localized: "The server is processing another voice request. Try again.")
        case .serverRejected(_, let reason):
            return String(localized: "The server rejected the recording status: \(reason)")
        default:
            return failure.userMessage
        }
    }

    func discardRecording() {
        recordingFile = nil
    }

    private var canTransmit: Bool {
        guard tabSelected, channelAllowsTransmission, microphone, output, voice != nil else { return false }
        #if os(iOS)
        return !audioInterrupted && microphonePreview == nil
        #else
        return true
        #endif
    }

    private func updateTransmission() {
        if activeTalkGroup != nil {
            gate.configure(held: false, threshold: nil)
            return
        }
        let manuallyHeld = captureMode == .pushToTalk && (buttonHeld || shortcutHeld)
        talking = canTransmit && (manuallyHeld || continuousArmed)
        let listening = canTransmit && voiceActivated && !calibrating
        gate.configure(held: talking, threshold: listening ? threshold : nil)
    }

    func disconnect(preservingPreferences: Bool = false) {
        microphoneRequest &+= 1
        deactivateConnectionAudio()
        resumeMicrophone = false
        voice = nil
        if !preservingPreferences {
            requestedOutput = true
            serverKey = nil
            microphoneMuted = false
            applyCaptureMode(.pushToTalk)
        }
        message = nil
    }

    #if os(iOS)
    func refreshMicrophoneInputMode() {
        guard tabSelected, installedTap, !audioInterrupted else { return }
        let wasTransmittingContinuously = continuousArmed
        let keepsPreview = microphonePreview != nil
        lastEngineRecovery = nil
        configure(mic: microphone, play: requestedOutput, inputForPreview: keepsPreview, preserveRecording: true)
        if keepsPreview {
            if installedTap { continuousArmed = wasTransmittingContinuously }
            else { interruptMicrophonePreview() }
        } else if wasTransmittingContinuously {
            setContinuousTransmission(true)
        }
    }

    func refreshPreferredMicrophoneInput() {
        guard tabSelected, usesAudioSession, installedTap, !audioInterrupted else { return }
        clearSpeakerOverride()
        if microphonePreview != nil {
            refreshMicrophoneInputMode()
        } else {
            MicrophoneCapture.applyPreferredInput()
        }
    }

    func refreshOtherAudioDucking() {
        guard tabSelected, installedTap, let engine else { return }
        VoiceProcessingSettings.apply(to: engine.inputNode)
    }

    func beginMicrophonePreview(meter: LocalInputMeter,
                                onEvent: @escaping @MainActor (MicrophoneTestInputEvent) -> Void) throws -> String? {
        guard tabSelected, voice != nil, !audioInterrupted, installedTap || (!recordingStarting && !recordingActive),
              microphonePreview == nil else {
            throw NSError(domain: "OpenTS", code: 1, userInfo: [NSLocalizedDescriptionKey:
                String(localized: "The microphone test is unavailable while audio is busy.")])
        }
        let preview = MicrophonePreview(meter: meter, temporaryInput: !installedTap, onEvent: onEvent)
        microphonePreview = preview
        let wasTransmittingContinuously = continuousArmed
        if installedTap { installMicrophonePreview(preview) }
        suspendManualCapture()
        if preview.temporaryInput {
            configure(mic: microphone, play: requestedOutput, inputForPreview: true)
            guard installedTap else {
                microphonePreview = nil
                throw NSError(domain: "OpenTS", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    String(localized: "Microphone format unavailable")])
            }
        } else {
            publishDeviceState()
            continuousArmed = wasTransmittingContinuously
        }
        return AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName
    }

    func endMicrophonePreview(meter: LocalInputMeter) {
        guard let preview = microphonePreview, preview.meter === meter else { return }
        gate.setPreview(nil)
        microphonePreview = nil
        if preview.temporaryInput {
            configure(mic: microphone, play: requestedOutput)
        } else {
            publishDeviceState()
            updateTransmission()
        }
    }

    private func installMicrophonePreview(_ preview: MicrophonePreview) {
        let previewGate = gate
        previewGate.setPreview(.init(measure: { [meter = preview.meter] samples in meter.measure(samples) }, conversionFailed: {
            [weak self, weak meter = preview.meter, weak previewGate] in
            Task { @MainActor in
                guard let self, let meter, let previewGate, self.gate === previewGate,
                      let preview = self.microphonePreview, preview.meter === meter else { return }
                self.endMicrophonePreview(meter: meter)
                preview.onEvent(.interrupted)
            }
        }))
    }

    private func interruptMicrophonePreview() {
        guard let preview = microphonePreview else { return }
        gate.setPreview(nil)
        microphonePreview = nil
        preview.onEvent(.interrupted)
    }

    private func joinAudioSession(mic: Bool, processing: Bool) throws {
        let alreadyActive = Self.hasActiveAudioSession
        // Only the selected connection can change the input category or mode.
        if tabSelected || !alreadyActive {
            try MicrophoneCapture.activateSession(microphone: mic, processing: processing,
                                                  alreadyActive: alreadyActive, defaultToSpeaker: !supportsSpeakerOverride)
        }
        Self.sessionUsers.add(self)
    }

    private func leaveAudioSession() {
        guard usesAudioSession else { return }
        Self.sessionUsers.remove(self)
        if Self.sessionUsers.allObjects.isEmpty {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func clearSpeakerOverride() {
        guard speakerOverride else { return }
        if usesAudioSession { try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none) }
        speakerOverride = false
    }

    private func observeSession() {
        guard sessionObservers.isEmpty, let observedVoice = voice else { return }
        let revision = audioSessionRevision
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, self.audioSessionRevision == revision, self.voice === observedVoice else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    guard self.interruptedSettings == nil else { return }
                    self.interruptedSettings = (self.resumeMicrophone, self.requestedOutput)
                    self.interruptMicrophonePreview()
                    Self.sessionUsers.remove(self)
                    self.speakerOverride = false
                    self.lastEngineRecovery = nil
                    self.stopEngine()
                    self.audioInterrupted = true
                    self.microphone = self.tabSelected && (self.interruptedSettings?.mic ?? false)
                    self.output = self.interruptedSettings?.play ?? false
                    self.message = String(localized: "Audio interrupted.")
                } else if type == AVAudioSession.InterruptionType.ended.rawValue,
                          let settings = self.interruptedSettings {
                    self.interruptedSettings = nil
                    self.audioInterrupted = false
                    if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                        self.configure(mic: self.tabSelected && settings.mic && MicrophoneCapture.isAuthorized,
                                       play: settings.play)
                    } else {
                        self.microphone = false
                        self.output = false
                        self.requestedOutput = false
                        self.message = String(localized: "Audio interrupted. Reconnect to resume audio.")
                    }
                }
            }
        })
        sessionObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                  reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue else { return }
            Task { @MainActor in
                guard let self, self.audioSessionRevision == revision, self.tabSelected, self.voice === observedVoice,
                      self.interruptedSettings == nil, self.engine != nil else { return }
                self.speakerOverride = false
                self.lastEngineRecovery = nil
                if self.microphonePreview != nil {
                    self.refreshMicrophoneInputMode()
                } else {
                    self.configure(mic: self.microphone, play: self.output, preferVoiceProcessing: !self.standardInput)
                }
            }
        })
        if #available(iOS 26, *) {
            sessionObservers.append(center.addObserver(forName: AVAudioSession.availableInputsChangeNotification,
                                                       object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.audioSessionRevision == revision, self.voice === observedVoice,
                          self.tabSelected, self.installedTap, !self.audioInterrupted, !self.speakerOverride else { return }
                    MicrophoneCapture.applyPreferredInput()
                }
            })
        }
    }

    private func recoverEngine(_ engine: AVAudioEngine, inputFormat: AVAudioFormat?, voice: Voice) {
        guard !engine.isRunning, let player else { return }
        let now = ContinuousClock.now
        let repeated = lastEngineRecovery.map { $0.duration(to: now) < .seconds(2) } ?? false
        lastEngineRecovery = now

        if !repeated {
            // The mixer's connection follows the output route. Reuse the input
            // tap and converter only while their original format still matches.
            if inputFormat == nil || inputFormat == engine.inputNode.outputFormat(forBus: 0) {
                playbackPump?.stop()
                player.stop()
                playbackMeter = PlaybackQueueMeter()
                gate.configure(held: false, threshold: nil)
                do {
                    try engine.start()
                    startPlayback(player, voice: voice)
                    resetTalkControls()
                    return
                } catch {
                    // Rebuild the graph below if restarting it fails.
                }
            }
            configure(mic: microphone, play: output, preferVoiceProcessing: !standardInput)
        } else if installedTap && !standardInput {
            configure(mic: microphone, play: output, preferVoiceProcessing: false)
        } else {
            let hadMicrophone = microphone
            let failure = String(localized: "The audio configuration keeps changing.")
            if hadMicrophone {
                configure(mic: false, play: output, preferVoiceProcessing: false)
                let inputFailure = String(localized: "Microphone unavailable: \(failure)")
                message = [inputFailure, message].compactMap { $0 }.joined(separator: "\n")
            } else {
                interruptMicrophonePreview()
                stopEngine()
                clearSpeakerOverride()
                leaveAudioSession()
                message = String(localized: "Playback unavailable: \(failure)")
            }
        }
    }
    #endif

    private func stopEngine(preserveRecording: Bool = false) {
        suspendManualCapture()
        if !preserveRecording { stopRecording() }
        voice?.setDevices(microphone: false, output: false, micMuted: false, outputMuted: false)
        gate.configure(held: false, threshold: nil)
        gate = CaptureGate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if installedTap { engine?.inputNode.removeTap(onBus: 0) }
        installedTap = false
        #if os(iOS)
        microphoneInputModeInUse = nil
        #endif
        let previous = player
        playbackPump?.stop()
        playbackPump = nil
        player = nil
        playbackMeter = PlaybackQueueMeter()
        engine?.stop()
        previous?.stop()
        engine = nil
        playbackVolumeObservation = nil
        captureRoute?.replace(nil)
        captureRoute = nil
        #if os(macOS)
        devices.actual = [:]
        #endif
        microphone = false
        output = false
        resetTalkControls()
    }

    private func configure(mic: Bool, play: Bool, preferVoiceProcessing: Bool = true,
                           inputForPreview: Bool = false, preserveRecording: Bool = false) {
        #if os(iOS)
        guard let voice else { return }
        let mic = mic && tabSelected
        if !inputForPreview { interruptMicrophonePreview() }
        #else
        guard tabSelected, let voice else { return }
        #endif
        stopEngine(preserveRecording: preserveRecording)
        standardInput = false
        message = nil
        requestedOutput = play
        if mic || inputForPreview {
            do {
                try startAudio(voice, mic: true, microphoneEnabled: mic, play: play, preferVoiceProcessing: preferVoiceProcessing,
                               preserveRecording: preserveRecording)
                return
            }
            catch {
                stopEngine(preserveRecording: preserveRecording)
                message = String(localized: "Microphone unavailable: \(error.localizedDescription)")
            }
        }
        do { try startAudio(voice, mic: false, microphoneEnabled: false, play: play, preferVoiceProcessing: false) }
        catch {
            stopEngine()
            #if os(iOS)
            clearSpeakerOverride()
            leaveAudioSession()
            #endif
            let failure = String(localized: "Playback unavailable: \(error.localizedDescription)")
            message = [message, failure].compactMap { $0 }.joined(separator: "\n")
        }
    }

    private func startAudio(_ voice: Voice, mic: Bool, microphoneEnabled: Bool, play: Bool, preferVoiceProcessing: Bool,
                            preserveRecording: Bool = false) throws {
        #if os(macOS)
        let systemProcessingRequested = macMicrophoneInputMode == .systemProcessing
        #else
        let systemProcessingRequested = MicrophoneInputMode.saved == .systemProcessing
        #endif
        func attempt(bind: (AVAudioEngine) throws -> Void, verify: (AVAudioEngine) throws -> Void) throws {
            if mic && preferVoiceProcessing && systemProcessingRequested {
                do { try start(voice, mic: true, microphoneEnabled: microphoneEnabled, play: play, processing: true, bind: bind, verify: verify); return }
                catch { stopEngine(preserveRecording: preserveRecording) }
            }
            try start(voice, mic: mic, microphoneEnabled: microphoneEnabled, play: play, processing: false, bind: bind, verify: verify)
            if mic {
                standardInput = true
                if systemProcessingRequested {
                    message = String(localized: "Voice processing unavailable. Using standard microphone input.")
                }
            }
        }
        #if os(macOS)
        let bindings = devices.bindings(microphone: mic, followsSystemInput: systemProcessingRequested)
        try MacDeviceSelection.start(bindings: bindings) { ids in
            do {
                try attempt(bind: { try MacAudioHardware.bind(ids, to: $0) }, verify: { engine in
                    devices.actual = try MacAudioHardware.readback(engine, microphone: mic, expected: ids, defaults: devices.inventory?.defaults ?? [:])
                })
            } catch { stopEngine(); throw error }
        }
        #else
        try attempt(bind: { _ in }, verify: { _ in })
        #endif
    }

    private func start(_ voice: Voice, mic: Bool, microphoneEnabled: Bool, play: Bool, processing: Bool,
                       bind: (AVAudioEngine) throws -> Void, verify: (AVAudioEngine) throws -> Void) throws {
        #if os(iOS)
        try joinAudioSession(mic: mic, processing: processing)
        if speakerOverride {
            let session = AVAudioSession.sharedInstance()
            if !mic {
                speakerOverride = false
            } else if !session.currentRoute.outputs.contains(where: { $0.portType == .builtInSpeaker }) {
                do {
                    try session.overrideOutputAudioPort(.speaker)
                } catch {
                    speakerOverride = false
                }
            }
        }
        #endif
        let engine = AVAudioEngine()
        self.engine = engine
        let player = AVAudioPlayerNode()
        engine.attach(player)
        if processing {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            #if os(macOS)
            VoiceProcessingSettings.apply(to: engine.inputNode)
            #endif
        }
        try bind(engine)
        if mic {
            #if os(iOS)
            if let microphonePreview { installMicrophonePreview(microphonePreview) }
            #endif
            let route = VoiceCaptureRoute(voice: voice, gate: gate, recordingFeed: recordingFeed)
            try MicrophoneCapture.install(on: engine) { buffer, converter in
                route.receive(buffer, converter: converter)
            }
            captureRoute = route
            installedTap = true
        }
        engine.connect(player, to: engine.mainMixerNode, format: stereo)
        #if os(macOS)
        if processing { MacAudioHardware.alignVoiceProcessingSampleRates(in: engine) }
        #else
        let inputFormat = mic ? engine.inputNode.outputFormat(forBus: 0) : nil
        #endif
        try engine.start()
        try verify(engine)
        self.player = player
        #if os(iOS)
        if processing { VoiceProcessingSettings.apply(to: engine.inputNode) }
        if mic { microphoneInputModeInUse = processing ? .systemProcessing : .standard }
        #endif
        microphone = microphoneEnabled
        output = play
        player.volume = play ? 1 : 0
        startPlayback(player, voice: voice)
        publishDevices()
        #if os(macOS)
        observeMacAudio(engine)
        #else
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.recoverEngine(engine, inputFormat: inputFormat, voice: voice)
            }
        }
        #endif
    }

    private func startPlayback(_ player: AVAudioPlayerNode, voice: Voice) {
        if let mixer = engine?.mainMixerNode {
            playbackVolumeObservation = VoicePlaybackVolume.shared.bind(to: mixer)
        }
        let pump = VoicePlaybackPump(player: player, format: stereo, meter: playbackMeter) { [recordingFeed] in
            let frame = voice.playbackFrame()
            recordingFeed.playback(frame)
            return frame
        }
        playbackPump = pump
        pump.start()
    }
}

// A tap can finish on its original connection while the main actor changes routes.
// Each route has its own gate, which is closed before it is detached.
struct TalkGroupRoute {
    let id = UUID().uuidString
    let voice: Voice
    let token: UInt64
    let targetLabel: String

    var isActive: Bool { voice.groupWhisperActive(token: token) }
    var hasSent: Bool { voice.groupWhisperHasSent(token: token) }

    func close() { voice.endGroupWhisper(token: token) }
}

private final class TalkGroupCapture: @unchecked Sendable {
    private struct PendingSegment {
        let pcm: Data
        let routes: [TalkGroupRoute]
        let start: Date
    }

    let routes: [TalkGroupRoute]
    let gate = CaptureGate()
    private let archive: (@Sendable (Data, [String], Date) -> Void)?
    private var segment = OutgoingTalkSegment()
    private var pending: PendingSegment?

    init(routes: [TalkGroupRoute], archive: (@Sendable (Data, [String], Date) -> Void)?) {
        self.routes = routes
        self.archive = archive
        gate.configure(held: !routes.isEmpty, threshold: nil)
    }

    func stop() {
        gate.configure(held: false, threshold: nil)
        routes.forEach { $0.close() }
        guard archive != nil else { return }
        flushPending()
        segment.finish(save)
    }

    func receive(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        gate.consume(buffer, converter: converter, epoch: 1) { samples in
            let active = routes.filter(\.isActive)
            if archive != nil {
                if let pending, !pending.routes.contains(where: { $0.isActive && !$0.hasSent }) {
                    flushPending()
                }
                // Buffer from the first frame. Sending is asynchronous and may be
                // confirmed after the capture tap has already closed this segment.
                segment.append(samples, targets: active.map(\.id), emit: save)
            }
            for route in active {
                route.voice.submitPcm(epoch: route.token, samples: samples)
            }
        }
    }

    private func save(_ pcm: Data, _ routeIDs: [String], _ start: Date) {
        flushPending()
        pending = PendingSegment(pcm: pcm, routes: routes.filter { routeIDs.contains($0.id) }, start: start)
        if pending?.routes.contains(where: { $0.isActive && !$0.hasSent }) != true {
            flushPending()
        }
    }

    private func flushPending() {
        guard let pending else { return }
        self.pending = nil
        let targets = pending.routes.filter(\.hasSent).map(\.targetLabel)
        if !targets.isEmpty { archive?(pending.pcm, targets, pending.start) }
    }
}

private final class VoiceCaptureRoute: @unchecked Sendable {
    struct Target {
        let voice: Voice
        let gate: CaptureGate
        let recordingFeed: VoiceRecordingFeed
    }

    private let lock = NSLock()
    private var target: Target?
    private var group: TalkGroupCapture?

    init(voice: Voice, gate: CaptureGate, recordingFeed: VoiceRecordingFeed) {
        target = Target(voice: voice, gate: gate, recordingFeed: recordingFeed)
    }

    func setGroup(_ replacement: TalkGroupCapture?) {
        lock.withLock {
            group?.stop()
            group = replacement
        }
    }

    func replace(_ target: Target?) {
        lock.withLock {
            group?.stop()
            group = nil
            self.target = target
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        lock.withLock {
            if let group {
                group.receive(buffer, converter: converter)
                return
            }
            guard let target else { return }
            let epoch = target.voice.captureEpoch()
            target.gate.consume(buffer, converter: converter, epoch: epoch) { samples in
                target.recordingFeed.capture(samples)
                target.voice.submitPcm(epoch: epoch, samples: samples)
            }
        }
    }
}
