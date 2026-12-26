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
    @Published private var manualTalk = ManualTalkState()
    var continuousArmed: Bool { manualTalk.continuous }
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
    private var intercomSoundObservation: AnyCancellable?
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
    private let appMute: AppAudioMute
    private var appMuteObservation: AnyCancellable?
    private var lastAppMute: AppAudioMuteState
    private var requestedOutput: Bool { appMute.state.allowsOutput }
    private var requestedMicrophone: Bool { appMute.state.allowsMicrophone && MicrophoneCapture.isAuthorized }
    private var serverKey: String?
    private var microphoneRequest: UInt64 = 0
    private var tabSelected = true

    init(appMute: AppAudioMute? = nil) {
        let appMute = appMute ?? .shared
        self.appMute = appMute
        lastAppMute = appMute.state
        appMuteObservation = appMute.changes.sink { [weak self] state in self?.applyAppMute(state) }
        intercomSoundObservation = NotificationCenter.default.publisher(for: RoomSounds.receiveToneChanged)
            .sink { [weak self] _ in self?.refreshIntercomReceiveTone() }
    }

    func connect(_ voice: Voice, serverKey: String) {
        disconnect(preservingPreferences: true)
        self.serverKey = serverKey
        threshold = UserDefaults.standard.object(forKey: "voiceActivationThreshold.v1." + serverKey) as? Double ?? -40
        applyCaptureMode(.saved(for: serverKey))
        if intercomOnly { voice.setRoomCaptureSuppressed(suppressed: true) }
        self.voice = voice
        refreshIntercomReceiveTone()
        publishDeviceState()
        #if os(iOS)
        activateConnectionAudio()
        #else
        if let playbackTabs { playbackTabs.refreshPlayback() }
        else if tabSelected { activateConnectionAudio() }
        #endif
    }

    private func refreshIntercomReceiveTone() {
        guard let voice else { return }
        let enabled = IntercomCue.soundEnabled && SoundPackLibrary.shared.volume > 0
        if enabled {
            let clip = intercomSounds.receiveTone()
            voice.setIntercomReceiveTone(pcm24k: clip.pcm, volume: clip.volume)
        }
        voice.setIntercomReceiveToneEnabled(enabled: enabled)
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

    func setAppMicrophoneEnabled(_ enabled: Bool) async {
        microphoneRequest &+= 1
        let request = microphoneRequest
        let needsAuthorization = enabled && !MicrophoneCapture.isAuthorized
        if needsAuthorization {
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard request == microphoneRequest else { return }
            guard allowed else {
                message = String(localized: "Allow microphone access in System Settings to talk.")
                return
            }
        }
        let wasMuted = appMute.state.microphone
        appMute.setMicrophoneMuted(!enabled)
        if needsAuthorization && !wasMuted {
            appMute.refreshMicrophoneAuthorization()
        }
    }

    private func applyAppMute(_ state: AppAudioMuteState) {
        let old = lastAppMute
        lastAppMute = state
        guard voice != nil else { return }
        if !state.allowsMicrophone || !state.allowsOutput {
            suspendManualCapture()
        }
        #if os(iOS)
        if audioInterrupted { return }
        #else
        guard tabSelected || player != nil else {
            publishDeviceState()
            objectWillChange.send()
            return
        }
        #endif

        let wantsInput = tabSelected && requestedMicrophone
        if let player {
            if old.microphone != state.microphone || wantsInput != microphone {
                if wantsInput && !installedTap {
                    configure(mic: true, play: state.allowsOutput)
                    return
                }
                microphone = wantsInput && installedTap
            }
            if old.output != state.output {
                output = state.allowsOutput
                player.volume = output ? 1 : 0
                if !output { stopRecording() }
            }
            publishDevices()
        } else if wantsInput || state.allowsOutput {
            configure(mic: wantsInput, play: state.allowsOutput)
        } else {
            publishDeviceState()
        }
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
        let hasOutput = player != nil
        #else
        let captureMuted = !microphone
        let hasOutput = player != nil || sharedPlaybackAvailable
        #endif
        voice?.setDevices(microphone: installedTap, output: hasOutput,
                          micMuted: appMute.state.microphone || installedTap && captureMuted,
                          outputMuted: appMute.state.output || player != nil && !output)
    }

    private var roomAllowsTransmission = true
    @Published private(set) var manuallyAway = false

    func setManualAway(_ enabled: Bool) {
        guard manuallyAway != enabled else { return }
        manuallyAway = enabled
        if activeTalkGroup == nil { resetTalkControls() }
        else { releaseViewCapture() }
    }

    func setRoomAllowsTransmission(_ allowed: Bool) {
        guard roomAllowsTransmission != allowed else { return }
        roomAllowsTransmission = allowed
        resetTalkControls()
    }

    var roomTalking: Bool { talking }
    private var transmissionRoom: UInt64?

    func updateTransmissionRoom(_ room: UInt64?) {
        guard transmissionRoom != room else { return }
        transmissionRoom = room
        resetTalkControls()
        stopRecording()
    }

    func setTabSelected(_ selected: Bool) {
        guard tabSelected != selected else { return }
        tabSelected = selected
        #if os(iOS)
        if !selected { setIntercomOnly(false) }
        guard voice != nil else { return }
        if !selected {
            suspendManualCapture()
            clearSpeakerOverride()
        }
        if !audioInterrupted { activateConnectionAudio() }
        #else
        if selected {
            loadShortcutPreferences()
            if playbackTabs == nil, voice != nil { activateConnectionAudio() }
        } else {
            deactivateConnectionAudio()
        }
        #endif
    }

    private func activateConnectionAudio() {
        #if os(macOS)
        macRecovery = MacEngineRecovery()
        macMicrophoneInputMode = MicrophoneInputMode.saved
        devices = MacDeviceSelection(serverKey: serverKey)
        devices.inventory = MacAudioHardware.inventory()
        deviceMonitor = MacDeviceMonitor { [weak self] in self?.refreshDevices(restartEngine: $0) }
        #elseif os(iOS)
        observeSession()
        #endif
        configure(mic: tabSelected && requestedMicrophone, play: requestedOutput)
    }

    private func deactivateConnectionAudio() {
        #if os(macOS)
        deviceMonitor = nil
        #elseif os(iOS)
        interruptMicrophonePreview()
        audioSessionRevision &+= 1
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
        sessionObservers.removeAll()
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
        macRecovery = MacEngineRecovery()
        // Respect microphone mute; rebuild a live engine without enabling a muted mic.
        if tabSelected, voice != nil { configure(mic: requestedMicrophone, play: requestedOutput) }
    }

    @Published private(set) var devices = MacDeviceSelection()
    private var deviceMonitor: MacDeviceMonitor?
    private var macRecovery = MacEngineRecovery()
    #endif
    private var captureRoute: VoiceCaptureRoute?
    @Published private(set) var activeTalkGroup: UUID?
    private var talkGroupSource: Voice?
    private var intercomOnly = false

    #if os(iOS)
    /// A full-screen pad replaces the room controls. Keep the input available for
    /// intercom, but fence room packets until the controls are visible again.
    func setIntercomOnly(_ enabled: Bool) {
        guard enabled != intercomOnly else { return }
        if enabled {
            intercomOnly = true
            voice?.setRoomCaptureSuppressed(suppressed: true)
            suspendManualCapture()
        } else {
            // End any in-flight route while suppression still covers its release.
            suspendManualCapture()
            intercomOnly = false
            voice?.setRoomCaptureSuppressed(suppressed: false)
            updateTransmission()
        }
    }
    #endif

    var canStartTalkGroup: Bool {
        #if os(iOS)
        guard microphonePreview == nil, !audioInterrupted else { return false }
        #endif
        return tabSelected && microphone && output && installedTap && captureRoute != nil
            && !manualTalk.held && !calibrating
    }

    private let intercomSounds = RoomSounds()

    func signalSound(_ event: SoundEvent) {
        guard outputEnabledForTab else { return }
        #if os(macOS)
        intercomSounds.playEvent(event.rawValue, outputDeviceUID: devices.actual[.output]?.uid)
        #else
        intercomSounds.playEvent(event.rawValue)
        #endif
    }

    func signalIntercom(_ cue: IntercomCue) {
        #if os(macOS)
        intercomSounds.playIntercom(cue, audible: output, outputDeviceUID: devices.actual[.output]?.uid)
        #else
        intercomSounds.playIntercom(cue, audible: output)
        #endif
    }

    func reserveTalkGroup(_ id: UUID) -> Bool {
        guard activeTalkGroup == nil, canStartTalkGroup, let captureRoute, let voice else { return false }
        gate.configure(held: false, threshold: nil)
        voice.setRoomCaptureSuppressed(suppressed: true)
        talkGroupSource = voice
        talking = false
        activeTalkGroup = id
        // Block room audio immediately, including while recognizing a press-and-hold.
        captureRoute.setGroup(TalkGroupCapture(targets: [], archive: nil))
        return true
    }

    func startTalkGroupRouting(_ id: UUID, targets: [TalkTargetSnapshot],
                               archive: @escaping @Sendable (Data, TalkDelivery, Date) -> Void) -> Bool {
        guard activeTalkGroup == id, let captureRoute else { return false }
        captureRoute.setGroup(TalkGroupCapture(targets: targets, archive: archive))
        return true
    }

    func addTalkGroupRoute(_ route: TalkGroupRoute, hold: UUID) -> Bool {
        guard activeTalkGroup == hold, let captureRoute else { return false }
        return captureRoute.addGroupRoute(route)
    }

    /// A hold can span many history segments. Report failures once, after capture stops.
    @discardableResult
    func endTalkGroup(_ id: UUID? = nil, resume: Bool = true) -> Bool {
        guard let activeTalkGroup, id == nil || id == activeTalkGroup else { return false }
        let failed = captureRoute?.setGroup(nil) ?? false
        talkGroupSource?.setRoomCaptureSuppressed(suppressed: intercomOnly)
        talkGroupSource = nil
        self.activeTalkGroup = nil
        if resume { updateTransmission() }
        return failed
    }
    #if os(macOS)
    var hasInputRoute: Bool { installedTap }
    var hasOutputRoute: Bool { player != nil }

    func selectDevice(_ side: DeviceSide, uid: String?) {
        guard tabSelected else { return }
        let previous = devices.preferred[side]
        devices.choose(side, uid: uid)
        if previous != devices.preferred[side], voice != nil, side == .output || requestedMicrophone {
            macRecovery = MacEngineRecovery()
            configure(mic: requestedMicrophone, play: requestedOutput)
        }
    }

    weak var playbackTabs: ServerTabs?
    private var sharedPlaybackAvailable = false
    // A receiving tab may use another tab’s player while its own output is off.
    var allowsRoomSounds: Bool { outputEnabledForTab && (output || sharedPlaybackAvailable) }
    var hasPlayer: Bool { player != nil }
    var playbackSource: MacPlaybackMix.Source? {
        guard let voice else { return nil }
        return { [recordingFeed] in
            let frame = voice.playbackPcm()
            recordingFeed.playback(frame)
            return frame
        }
    }

    func ensurePlaybackHost() {
        guard player == nil || (tabSelected && requestedMicrophone && !installedTap) else { return }
        activateConnectionAudio()
    }

    func releasePlaybackHost() {
        if engine != nil || deviceMonitor != nil { deactivateConnectionAudio() }
    }

    func setSharedPlaybackAvailable(_ available: Bool) {
        guard sharedPlaybackAvailable != available else { return }
        sharedPlaybackAvailable = available
        // Never report a physical microphone on a receiving tab. Explicit
        // whispers use their own token and still honor the global mute flags.
        if player == nil { publishDeviceState() }
    }

    private func refreshDevices(restartEngine: Bool) {
        guard voice != nil, tabSelected || player != nil else { return }
        let routeChanged = devices.updateInventory(
            MacAudioHardware.inventory(), microphone: installedTap || (tabSelected && requestedMicrophone), outputActive: player != nil,
            followsSystemInput: macMicrophoneInputMode == .systemProcessing
        )
        let action = macRecovery.action(routeChanged: routeChanged, restartRequested: restartEngine,
                                        playing: engine?.isRunning == true && player?.isPlaying == true,
                                        hasInput: installedTap)
        switch action {
        case .ignore:
            return
        case .rebuild:
            configure(mic: routeChanged ? requestedMicrophone : microphone, play: requestedOutput,
                      preferVoiceProcessing: routeChanged || !standardInput)
        case .standardInput:
            configure(mic: microphone, play: requestedOutput, preferVoiceProcessing: false)
        case .playbackOnly:
            configure(mic: false, play: requestedOutput, preferVoiceProcessing: false)
            if requestedMicrophone {
                let failure = String(localized: "The audio configuration keeps changing.")
                let inputFailure = String(localized: "Microphone unavailable: \(failure)")
                message = [inputFailure, message].compactMap { $0 }.joined(separator: "\n")
            }
        case .stop:
            stopEngine()
            playbackTabs?.updatePlaybackAvailability(false)
            let failure = String(localized: "The audio configuration keeps changing.")
            message = String(localized: "Playback unavailable: \(failure)")
        }
    }

    func handoffAudio(to target: VoiceAudio) {
        target.macMicrophoneInputMode = MicrophoneInputMode.saved
        var targetDevices = MacDeviceSelection(serverKey: target.serverKey)
        let targetMic = target.requestedMicrophone
        guard let playbackTabs, playbackTabs === target.playbackTabs,
              tabSelected, !target.tabSelected, target.engine == nil,
              let engine, engine.isRunning, let player, let targetVoice = target.voice,
              installedTap == targetMic,
              macMicrophoneInputMode == target.macMicrophoneInputMode,
              devices.preferred == targetDevices.preferred else { return }

        // Fence the old capture target before transferring the live VPIO tap.
        // The output pump is shared and must not lose its queued audio.
        tabSelected = false
        suspendManualCapture()
        stopRecording()
        captureRoute?.replace(nil)
        target.playbackVolumeObservation = playbackVolumeObservation
        playbackVolumeObservation = nil
        target.playbackPump = playbackPump
        target.playbackMeter = playbackMeter
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let pendingRestart = deviceMonitor?.changes.pendingRestart
        deviceMonitor = nil

        target.tabSelected = true
        target.engine = engine
        target.player = player
        target.installedTap = installedTap
        target.microphone = targetMic
        target.output = target.requestedOutput
        target.macRecovery = macRecovery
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
        publishDeviceState()
        target.publishDevices()
        target.observeMacAudio(engine)
        if let pendingRestart { target.deviceMonitor?.changes.schedule(restartEngine: pendingRestart) }
    }

    private func observeMacAudio(_ engine: AVAudioEngine) {
        if deviceMonitor == nil {
            deviceMonitor = MacDeviceMonitor { [weak self] in self?.refreshDevices(restartEngine: $0) }
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
            [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.deviceMonitor?.changes.schedule(restartEngine: true)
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
        manualTalk.set(.shortcut, held, enabled: canPress)
        updateTransmission()
    }

    #endif

    var microphoneEnabledForTab: Bool { appMute.state.allowsMicrophone && (tabSelected ? microphone : requestedMicrophone) }
    var outputEnabledForTab: Bool { requestedOutput && (!tabSelected || output) }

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

    private var canPress: Bool { canTransmit && captureMode == .pushToTalk && activeTalkGroup == nil }

    func press(_ held: Bool) {
        manualTalk.set(.button, held, enabled: canPress)
        updateTransmission()
    }

    func setContinuousTransmission(_ armed: Bool) {
        manualTalk.set(.continuous, armed, enabled: captureMode == .continuous && canTransmit)
        updateTransmission()
    }

    private func suspendManualCapture() {
        endTalkGroup(resume: false)
        gate.configure(held: false, threshold: nil)
        manualTalk.suspend()
        cancelCalibration(resume: false)
        talking = false
    }

    func releaseViewCapture() {
        manualTalk.releaseView()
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
        tabSelected && output && player != nil && transmissionRoom != nil
    }

    func startRecording(session: Session, generation: UInt64, room: UInt64) {
        guard canRecord, transmissionRoom == room else { return }
        let revision = recordingRevision
        recordingStarting = true
        recordingError = nil
        Task { [weak self] in
            let failure = await session.changeTalkPower(change: .recording(enabled: true), room: room, generation: generation)
            defer { self?.recordingStarting = false }
            if let failure {
                if let self, revision == recordingRevision {
                    if case .permissionDenied = failure { signalSound(.permissionDenied) }
                    recordingError = Self.recordingStatusMessage(failure)
                }
                if case .notConfirmed = failure { _ = await Self.clearRecordingStatus(session, generation: generation) }
                if case .roomChanged = failure { _ = await Self.clearRecordingStatus(session, generation: generation) }
                return
            }
            guard let self, revision == recordingRevision, recordingRouteAvailable, transmissionRoom == room else {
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
                  let room = snapshot.currentRoom else { return nil }
            let failure = await session.changeTalkPower(change: .recording(enabled: false), room: room, generation: generation)
            switch failure {
            case .busy?, .roomChanged?:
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
        guard tabSelected, !intercomOnly, !manuallyAway, roomAllowsTransmission, microphone, output, voice != nil else { return false }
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
        let manuallyHeld = captureMode == .pushToTalk && manualTalk.held
        talking = canTransmit && (manuallyHeld || continuousArmed)
        let listening = canTransmit && voiceActivated && !calibrating
        gate.configure(held: talking, threshold: listening ? threshold : nil)
    }

    func disconnect(preservingPreferences: Bool = false) {
        microphoneRequest &+= 1
        deactivateConnectionAudio()
        voice = nil
        #if os(macOS)
        playbackTabs?.refreshPlayback()
        #endif
        if !preservingPreferences {
            intercomOnly = false
            serverKey = nil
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
            if installedTap { manualTalk.set(.continuous, wasTransmittingContinuously, enabled: true) }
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
            manualTalk.set(.continuous, wasTransmittingContinuously, enabled: true)
        }
        return AVAudioSession.sharedInstance().currentRoute.inputs.first?.localizedPortName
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
                    guard !self.audioInterrupted else { return }
                    self.interruptMicrophonePreview()
                    Self.sessionUsers.remove(self)
                    self.speakerOverride = false
                    self.lastEngineRecovery = nil
                    self.stopEngine()
                    self.audioInterrupted = true
                    self.message = String(localized: "Audio interrupted.")
                } else if type == AVAudioSession.InterruptionType.ended.rawValue, self.audioInterrupted {
                    self.audioInterrupted = false
                    if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                        self.configure(mic: self.tabSelected && self.requestedMicrophone,
                                       play: self.requestedOutput)
                    } else {
                        self.microphone = false
                        self.output = false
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
                      !self.audioInterrupted, self.engine != nil else { return }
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

    private func stopEngine(preserveRecording: Bool = false, rebuilding: Bool = false) {
        #if os(macOS)
        deviceMonitor?.changes.cancel()
        sharedPlaybackAvailable = false
        let deferDeviceReport = rebuilding
        #else
        let deferDeviceReport = false
        #endif
        suspendManualCapture()
        if !preserveRecording { stopRecording() }
        if deferDeviceReport {
            // Fence queued PCM without announcing the gap between synchronous attempts.
            voice?.setRoomCaptureSuppressed(suppressed: true)
        } else {
            voice?.setDevices(microphone: false, output: false,
                              micMuted: appMute.state.microphone, outputMuted: appMute.state.output)
        }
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
        #if os(macOS)
        if let engine, previous != nil { MacRouteChanges.retire(engine) }
        #endif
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
        guard let voice else { return }
        let mic = mic && tabSelected
        #if os(iOS)
        if !inputForPreview { interruptMicrophonePreview() }
        #else
        defer {
            voice.setRoomCaptureSuppressed(suppressed: intercomOnly)
            playbackTabs?.updatePlaybackAvailability(player != nil)
        }
        #endif
        let microphoneAllowed = mic && requestedMicrophone
        let outputAllowed = play && requestedOutput
        stopEngine(preserveRecording: preserveRecording, rebuilding: true)
        standardInput = false
        message = nil
        if microphoneAllowed || inputForPreview {
            do {
                try startAudio(voice, mic: true, microphoneEnabled: microphoneAllowed, play: outputAllowed, preferVoiceProcessing: preferVoiceProcessing,
                               preserveRecording: preserveRecording)
                return
            }
            catch {
                stopEngine(preserveRecording: preserveRecording, rebuilding: true)
                message = String(localized: "Microphone unavailable: \(error.localizedDescription)")
            }
        }
        do { try startAudio(voice, mic: false, microphoneEnabled: false, play: outputAllowed, preferVoiceProcessing: false) }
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
                catch { stopEngine(preserveRecording: preserveRecording, rebuilding: true) }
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
            } catch { stopEngine(rebuilding: true); throw error }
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
        let local: @Sendable () -> Data = { [recordingFeed] in
            let frame = voice.playbackPcm()
            recordingFeed.playback(frame)
            return frame
        }
        #if os(macOS)
        // Do not retain the original connection when the pump changes owners.
        let pull: MacPlaybackMix.Source
        if let mix = playbackTabs?.playbackMix { pull = { mix.next() } }
        else { pull = local }
        #else
        let pull = local
        #endif
        let pump = VoicePlaybackPump(player: player, format: stereo, meter: playbackMeter, frame: pull)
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
    let snapshot: TalkTargetSnapshot

    var isActive: Bool { voice.groupWhisperActive(token: token) }
    var hasSent: Bool { voice.groupWhisperHasSent(token: token) }

    func close() { voice.endGroupWhisper(token: token) }
}

private final class TalkGroupCapture: @unchecked Sendable {
    private struct PendingSegment {
        let id: UInt64
        let pcm: Data
        let routes: [TalkGroupRoute]
        let start: Date
    }

    private let targets: [TalkTargetSnapshot]
    private var routes: [TalkGroupRoute] = []
    private let gate = CaptureGate()
    private let archive: (@Sendable (Data, TalkDelivery, Date) -> Void)?
    private let began = Date()
    private var segment = OutgoingTalkSegment()
    private var segmentID: UInt64 = 1
    private var pending: PendingSegment?
    private var recordedNoActiveRoutes = false
    private(set) var hadDeliveryFailure = false

    init(targets: [TalkTargetSnapshot], archive: (@Sendable (Data, TalkDelivery, Date) -> Void)?) {
        self.targets = targets
        self.archive = archive
    }

    func add(_ route: TalkGroupRoute) -> Bool {
        guard !routes.contains(where: { $0.snapshot.address == route.snapshot.address }) else { return false }
        routes.append(route)
        recordedNoActiveRoutes = false
        gate.configure(held: true, threshold: nil)
        return true
    }

    func stop() {
        gate.configure(held: false, threshold: nil)
        routes.forEach { $0.close() }
        guard archive != nil else { return }
        flushPending(waiting: false)
        segment.finish(save)
        if segmentID == 1 && !recordedNoActiveRoutes {
            publish(PendingSegment(id: segmentID, pcm: Data(), routes: [], start: began), receipts: [:])
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        if pending != nil { flushPending(waiting: true) }
        gate.consume(buffer, converter: converter, epoch: 1) { samples in
            let active = routes.filter(\.isActive)
            if archive != nil {
                if active.isEmpty {
                    if !recordedNoActiveRoutes {
                        segment.finish(save)
                        publish(PendingSegment(id: segmentID, pcm: Data(), routes: [], start: Date()), receipts: [:])
                        recordedNoActiveRoutes = true
                    }
                } else {
                    segment.append(samples, targets: active.map(\.id), emit: save)
                }
            }
            for route in active {
                route.voice.submitGroupPcm(token: route.token, segment: segmentID, samples: samples)
            }
        }
    }

    private func save(_ pcm: Data, _ routeIDs: [String], _ start: Date) {
        flushPending(waiting: false)
        let segmentRoutes = routes.filter { routeIDs.contains($0.id) }
        pending = PendingSegment(id: segmentID, pcm: pcm, routes: segmentRoutes, start: start)
        segmentID += 1
        flushPending(waiting: true)
    }

    private func flushPending(waiting: Bool) {
        guard let pending else { return }
        var receipts: [String: GroupWhisperReceipt] = [:]
        for route in pending.routes {
            let receipt = route.voice.groupWhisperReceipt(token: route.token, segment: pending.id)
            if !receipt.complete && waiting { return }
            receipts[route.id] = receipt
        }
        self.pending = nil
        publish(pending, receipts: receipts)
    }

    private func publish(_ pending: PendingSegment, receipts: [String: GroupWhisperReceipt]) {
        let resolved = targets.map { target in
            guard let route = routes.first(where: { $0.snapshot.address == target.address }) else {
                return (target, Set<UInt64>(), Set<String>())
            }
            let receipt = receipts[route.id]
            return (route.snapshot, Set(receipt?.rooms ?? []), Set(receipt?.clientUids ?? []))
        }
        let delivery = TalkDelivery(resolved)
        guard !delivery.sent.isEmpty || !delivery.failed.isEmpty else { return }
        if !delivery.failed.isEmpty { hadDeliveryFailure = true }
        archive?(delivery.sent.isEmpty ? Data() : pending.pcm, delivery, pending.start)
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

    @discardableResult
    func setGroup(_ replacement: TalkGroupCapture?) -> Bool {
        lock.withLock {
            group?.stop()
            let failed = group?.hadDeliveryFailure ?? false
            group = replacement
            return failed
        }
    }

    func addGroupRoute(_ route: TalkGroupRoute) -> Bool {
        lock.withLock { group?.add(route) ?? false }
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
