import AVFoundation

@MainActor
private final class FakeInput: MicrophoneTestSource {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var open = false
    private(set) var processingPreferences: [Bool] = []
    var denyStart = false
    var meter: LocalInputMeter?
    var event: (@MainActor (MicrophoneTestInputEvent) -> Void)?

    func start(meter: LocalInputMeter, preferVoiceProcessing: Bool,
               onEvent: @escaping @MainActor (MicrophoneTestInputEvent) -> Void) throws -> String? {
        starts += 1
        processingPreferences.append(preferVoiceProcessing)
        open = true
        self.meter = meter
        event = onEvent
        if denyStart { throw NSError(domain: "MockInput", code: 42) }
        return "Mock USB input"
    }

    func stop() {
        stops += 1
        open = false
        meter = nil
        event = nil
    }
}

@main
enum MicrophoneTestCheck {
    @MainActor
    static func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        preconditionFailure("Expected state change")
    }

    @MainActor
    static func main() async {
        let silentMeter = LocalInputMeter()
        let silence = [Float](repeating: 0, count: 960)
        for _ in 0..<99 { silentMeter.measure(silence) }
        precondition(!silentMeter.receivingOnlyZeros)
        silentMeter.measure(silence)
        precondition(silentMeter.receivingOnlyZeros)
        silentMeter.measure([Float](repeating: 1e-6, count: 960))
        precondition(silentMeter.level == -90 && !silentMeter.receivingOnlyZeros)

        let source = FakeInput()
        var permits = 0
        let test = MicrophoneTest(permission: { permits += 1; return true }, makeSource: { source })
        precondition(test.state == .idle && test.level == nil && permits == 0 && !source.open)
        test.start()
        test.start()
        await waitFor { test.state == .running }
        precondition(source.starts == 1 && permits == 1 && test.inputName == "Mock USB input")

        let meter = source.meter!
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let converter = AVAudioConverter(from: format, to: format)!
        let gate = CaptureGate()
        gate.configure(held: true, threshold: nil)
        func feed(_ left: Float, _ right: Float, count: UInt32 = 960) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
            buffer.frameLength = count
            buffer.floatChannelData![0].update(repeating: left, count: Int(count))
            buffer.floatChannelData![1].update(repeating: right, count: Int(count))
            gate.consume(buffer, converter: converter, send: meter.measure)
        }
        feed(0, 0, count: 480)
        precondition(test.level == nil)
        feed(0, 0, count: 480)
        precondition(test.level == -90)
        precondition(!test.receivingOnlyZeros)
        feed(0.1, -0.1)
        precondition(abs(test.level! + 20) < 0.01)
        feed(1, 0)
        precondition(abs(test.level! + 3.0103) < 0.01)
        feed(1, 1)
        precondition(test.level == 0)
        let replay = meter.playbackData()!
        precondition(replay.count == 44 + 4 * 1_920 * 2)
        precondition(String(decoding: replay[0..<4], as: UTF8.self) == "RIFF")
        precondition(String(decoding: replay[8..<12], as: UTF8.self) == "WAVE")

        let previewGate = CaptureGate()
        let previewMeter = LocalInputMeter()
        let resumedMeter = LocalInputMeter()
        let previewConverter = AVAudioConverter(from: format, to: format)!
        let half = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        half.frameLength = 480
        for channel in 0..<2 { half.floatChannelData![channel].update(repeating: 1, count: 480) }
        previewGate.configure(held: true, threshold: nil)
        previewGate.consume(half, converter: previewConverter, epoch: 4, send: resumedMeter.measure)
        previewGate.setPreview(.init(measure: { previewMeter.measure($0) }, conversionFailed: {
            preconditionFailure("Unexpected preview conversion failure")
        }))
        previewGate.consume(half, converter: previewConverter, epoch: 0) { _ in preconditionFailure("Preview transmitted audio") }
        precondition(previewMeter.level == nil)
        previewGate.consume(half, converter: previewConverter, epoch: 0) { _ in preconditionFailure("Preview transmitted audio") }
        precondition(previewMeter.level == 0)
        previewGate.consume(half, converter: previewConverter, epoch: 0) { _ in preconditionFailure("Preview transmitted audio") }
        previewGate.setPreview(nil)
        for channel in 0..<2 { half.floatChannelData![channel].update(repeating: 0.1, count: 480) }
        previewGate.consume(half, converter: previewConverter, epoch: 5, send: resumedMeter.measure)
        precondition(resumedMeter.level == nil)
        previewGate.consume(half, converter: previewConverter, epoch: 5, send: resumedMeter.measure)
        precondition(abs(resumedMeter.level! + 20) < 0.01)

        precondition(CaptureGate.recommendedThreshold(Array(repeating: -55, count: 55) + Array(repeating: -5, count: 5)) == -43)
        precondition(CaptureGate.recommendedThreshold(Array(repeating: -14, count: 100)) == nil)
        precondition(CaptureGate.recommendedThreshold(Array(repeating: -60, count: 10)) == nil)
        var transmittedFrames = 0
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
        block.frameLength = 960
        block.floatChannelData![0].update(repeating: 0.001, count: 960)
        block.floatChannelData![1].update(repeating: 0.001, count: 960)
        gate.startCalibration()
        for _ in 0..<60 {
            gate.consume(block, converter: converter) { _ in transmittedFrames += 1 }
        }
        let threshold = gate.endCalibration()!
        precondition(transmittedFrames == 0 && (-48 ... -47).contains(threshold))

        let recorder = try! VoiceRecording { _ in preconditionFailure("Unexpected recording stop") }
        recorder.capture(Array(repeating: 0.25, count: 960))
        let feedRecorder = VoiceRecordingFeed()
        feedRecorder.set(recorder)
        let remote = [Float](repeating: 0.25, count: 1920)
        feedRecorder.playback(remote.withUnsafeBytes { Data($0) })
        feedRecorder.playback(Data())
        feedRecorder.set(nil)
        feedRecorder.playback(Data())
        recorder.stopAcceptingAudio()
        recorder.playback(Data())
        let recording = try! await recorder.finish()!
        let wav = try! AVAudioFile(forReading: recording.url)
        precondition(wav.length == 1920)
        let contents = AVAudioPCMBuffer(pcmFormat: wav.processingFormat, frameCapacity: 1920)!
        try! wav.read(into: contents)
        precondition(wav.processingFormat.sampleRate == 48_000 && wav.processingFormat.channelCount == 2)
        precondition(contents.frameLength == 1920)
        precondition(abs(contents.floatChannelData![0][0] - 0.5) < 0.001)
        precondition(contents.floatChannelData![1][960] == 0)

        // Compare an entire queued recording to the previous float mix and
        // PCM16 conversion, including non-finite samples and clipped peaks.
        let mixed = try! VoiceRecording { _ in preconditionFailure("Unexpected recording stop") }
        let pattern: [Float] = [0.25, -0.7, 1.5, -2, .nan, .infinity, -.infinity, 0]
        var expected = VoiceWave.header(sampleCount: 12 * 1920, channels: 2)
        for frame in 0..<12 {
            let mic = (0..<(frame % 3 * 960)).map { Float($0 % 11 - 5) / 8 }
            if !mic.isEmpty { mixed.capture(mic) }
            let silent = frame.isMultiple(of: 2)
            let stereo = (0..<1920).map { silent ? Float(0) : pattern[($0 + frame) % pattern.count] }
            var raw = silent ? Data() : stereo.withUnsafeBytes { Data($0) }
            mixed.playback(raw)
            raw.resetBytes(in: 0..<raw.count)
            let reference = stereo.indices.map { i -> Int16 in
                var sample = stereo[i]
                if !mic.isEmpty { sample += mic[mic.count == 960 ? i / 2 : i] }
                return Int16((sample.isFinite ? min(1, max(-1, sample)) : 0) * 32_767).littleEndian
            }
            reference.withUnsafeBytes { expected.append(contentsOf: $0) }
        }
        let result = try! await mixed.finish()!
        let actual = try! Data(contentsOf: result.url)
        precondition(actual == expected, "Call recording PCM or clock changed")

        let late = source.event!
        test.stop()
        test.stop()
        precondition(test.state == .idle && test.level == nil && test.inputName == nil && !source.open && source.stops == 1)
        test.start()
        await waitFor { test.state == .running }
        feed(1, 1)
        late(.configurationChanged)
        precondition(test.state == .running && test.level == nil)

        // The second test can receive a configuration change while opening its input.
        let replaced = source.event!
        let retiredMeter = source.meter!
        replaced(.configurationChanged)
        precondition(test.state == .running && source.open && source.meter !== retiredMeter)
        precondition(source.processingPreferences == [true, true, false] && source.stops == 2)
        replaced(.conversionFailed)
        precondition(test.state == .running && source.starts == 3)
        source.meter?.measure(Array(repeating: 0.1, count: 960))
        precondition(abs(test.level! + 20) < 0.01)
        source.event?(.interrupted)
        guard case .failed = test.state else { preconditionFailure("Expected device interruption") }
        precondition(!source.open && source.stops == 3 && test.inputName == nil)

        test.start()
        await waitFor { test.state == .running }
        source.event?(.conversionFailed)
        precondition(test.state == .running && source.processingPreferences.suffix(2) == [true, false])
        source.event?(.configurationChanged)
        guard case .failed = test.state else { preconditionFailure("Expected recovery to stop after one attempt") }
        precondition(!source.open && source.starts == 5 && source.stops == 5)

        source.denyStart = true
        test.start()
        await waitFor { if case .failed = test.state { return true }; return false }
        precondition(!source.open && source.stops == 6 && test.level == nil)
        let denied = MicrophoneTest(permission: { false }, makeSource: { preconditionFailure("Opened input after denial") })
        denied.start()
        await waitFor { if case .failed = denied.state { return true }; return false }
        precondition(denied.level == nil)

        var answer: CheckedContinuation<Bool, Never>?
        let waiting = MicrophoneTest(permission: { await withCheckedContinuation { answer = $0 } },
                                     makeSource: { preconditionFailure("Opened input after dismissal") })
        waiting.start()
        await waitFor { answer != nil }
        waiting.stop()
        answer!.resume(returning: true)
        await Task.yield()
        precondition(waiting.state == .idle && waiting.level == nil)

        let neverOpened = MicrophoneTest(permission: { preconditionFailure("Prompted after cancellation") },
                                         makeSource: { preconditionFailure("Opened input after cancellation") })
        neverOpened.start()
        neverOpened.stop()
        await Task.yield()
        precondition(neverOpened.state == .idle)
        print("PASS: local meter, playback and recording WAV, calibration, bounded input recovery and cleanup")
    }
}
