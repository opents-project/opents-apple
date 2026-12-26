import AVFoundation

@main
struct RoomCaptureCheck {
    static func main() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let converter = AVAudioConverter(from: format, to: format)!
        let gate = CaptureGate()
        func feed(_ count: UInt32, left: Float, right: Float, epoch: UInt64) -> [[Float]] {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
            buffer.frameLength = count
            buffer.floatChannelData![0].update(repeating: left, count: Int(count))
            buffer.floatChannelData![1].update(repeating: right, count: Int(count))
            var output: [[Float]] = []
            gate.consume(buffer, converter: converter, epoch: epoch) { output.append($0) }
            return output
        }

        precondition(feed(960, left: 1, right: 1, epoch: 1).isEmpty)
        gate.configure(held: true, threshold: nil)
        precondition(feed(480, left: 1, right: 1, epoch: 1).isEmpty)
        precondition(feed(960, left: 1, right: 1, epoch: 0).isEmpty)
        precondition(feed(480, left: 0.5, right: -0.25, epoch: 3).isEmpty)
        let frames = feed(480, left: 0.5, right: -0.25, epoch: 3)
        precondition(frames.count == 1 && frames[0].count == 1920)
        for i in 0..<960 {
            precondition(frames[0][2 * i] == 0.5 && frames[0][2 * i + 1] == -0.25)
        }
        // Grow the converter scratch, then reuse it for a shorter tap. Earlier
        // retained packets must not change when later taps are converted.
        let retained = feed(2400, left: 0.75, right: -1, epoch: 3)
        precondition(retained.count == 2)
        let joined = feed(480, left: 0.125, right: 0, epoch: 3)
        precondition(joined.count == 1)
        precondition(joined[0][958] == 0.75 && joined[0][959] == -1)
        precondition(joined[0][960] == 0.125 && joined[0][961] == 0)
        precondition(retained.allSatisfy { $0[1918] == 0.75 && $0[1919] == -1 })
        precondition(frames[0][0] == 0.5 && frames[0][1] == -0.25)
        gate.configure(held: false, threshold: nil)
        precondition(feed(960, left: 1, right: 1, epoch: 3).isEmpty)

        // A tap may skip the entire pending interval. Its local remainder and
        // the VAD hangover must still expire when the next generation arrives.
        gate.configure(held: false, threshold: -20)
        precondition(feed(960, left: 0, right: 0.5, epoch: 3).count == 1)
        precondition(feed(480, left: 0, right: 0.5, epoch: 3).isEmpty)
        precondition(feed(960, left: 0, right: 0, epoch: 5).isEmpty)
        precondition(!gate.reading.active && gate.reading.level == -90)
        // Entering intercom-only mode closes the room gate even if it was
        // holding a partial frame and VAD hangover. A release must not reopen it.
        precondition(feed(960, left: 1, right: 1, epoch: 5).count == 1)
        precondition(feed(480, left: 1, right: 1, epoch: 5).isEmpty)
        gate.configure(held: false, threshold: nil)
        precondition(feed(960, left: 1, right: 1, epoch: 0).isEmpty)
        precondition(feed(960, left: 1, right: 1, epoch: 7).isEmpty)
        precondition(!gate.reading.active)
        gate.configure(held: false, threshold: -20)
        precondition(feed(960, left: 0, right: 0, epoch: 9).isEmpty)
        precondition(feed(960, left: 1, right: 1, epoch: 9).count == 1)
        // During an engine rebuild the new tap can start before the capture
        // fence lifts. Neither the old hold nor a partial packet may resume.
        gate.configure(held: true, threshold: nil)
        precondition(feed(480, left: 1, right: 1, epoch: 9).isEmpty)
        gate.configure(held: false, threshold: nil)
        precondition(feed(960, left: 1, right: 1, epoch: 0).isEmpty)
        precondition(feed(960, left: 1, right: 1, epoch: 11).isEmpty)
        gate.configure(held: true, threshold: nil)
        precondition(feed(480, left: 0.25, right: 0.25, epoch: 11).isEmpty)
        let resumed = feed(480, left: 0.25, right: 0.25, epoch: 11)
        precondition(resumed.count == 1 && resumed[0].allSatisfy { $0 == 0.25 })
        print("Stereo capture, partial frames, voice activation and intercom-only transitions passed")
    }
}
