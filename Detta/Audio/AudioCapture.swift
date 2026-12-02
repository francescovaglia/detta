import AVFoundation
import CoreAudio
import Foundation

/// Records the chosen input device into an in-memory 16 kHz mono PCM buffer.
/// Nothing touches disk: the buffer goes straight to the transcriber.
///
/// Built on `AVCaptureSession` rather than `AVAudioEngine`, and not by preference. On macOS 26
/// the engine cannot be pointed at a particular input: `inputNode.auAudioUnit.setDeviceID`
/// returns success, the engine starts, and the tap is then never called again. Measured on
/// this Mac, 1.2 s of recording: 52920 frames on an untouched engine, 0 frames after naming a
/// device, for the built-in mic and the USB one alike. Setting
/// `kAudioOutputUnitProperty_CurrentDevice` on the same unit does the same nothing, with or
/// without an uninitialise/initialise around it, and asking the engine for the node's own
/// format afterwards fails to start with `kAudioUnitErr_FormatNotSupported`. A capture session
/// takes the device as an argument, which is the entire point of having a picker.
final class AudioCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Failure: LocalizedError {
        case microphoneDenied
        case engineUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                return "Detta needs microphone access. Grant it in System Settings › Privacy & Security › Microphone."
            case .engineUnavailable(let reason):
                return "Could not start the microphone: \(reason)"
            }
        }
    }

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    /// Sample buffers arrive here, off the main thread.
    private let queue = DispatchQueue(label: "io.tild.detta.capture", qos: .userInitiated)
    /// Session start and stop, in order. Starting blocks for 90-160 ms, which on the main
    /// thread froze the badge's opening animation for exactly that long.
    private let sessionQueue = DispatchQueue(label: "io.tild.detta.session", qos: .userInitiated)

    private let target = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(WAV.sampleRate),
        channels: AVAudioChannelCount(WAV.channels),
        interleaved: true
    )!

    /// Called on the main queue at most ~20x/s with a 0...1 input level, for the indicator.
    var levelHandler: ((Float) -> Void)?

    /// Called on the capture queue with each converted 16 kHz mono Int16 buffer, which is the
    /// exact format `SpeechAnalyzer` asks for, so live transcription costs no second conversion.
    var bufferHandler: ((AVAudioPCMBuffer) -> Void)?

    private var converter: AVAudioConverter?
    private var lastLevelEmit = Date.distantPast
    private let lock = NSLock()
    private var pcm = Data()

    var isRecording: Bool { session.isRunning }

    override init() {
        super.init()
        output.setSampleBufferDelegate(self, queue: queue)
    }

    /// `start()` without holding up the caller. The microphone opens just as soon as on the
    /// main thread; only the wait moves. A failure comes back on the main queue.
    func startInBackground(onFailure: @escaping (Error) -> Void) {
        sessionQueue.async {
            do {
                try self.start()
            } catch {
                DispatchQueue.main.async { onFailure(error) }
            }
        }
    }

    func start() throws {
        guard !session.isRunning else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            throw Failure.microphoneDenied
        }

        lock.withLock { pcm.removeAll(keepingCapacity: true) }
        // The source format is only known once the first sample buffer arrives, and it differs
        // per device: this USB camera hands over Int16, the built-in mic Float32.
        converter = nil

        guard let device = AudioDevice.selectedCaptureDevice ?? AVCaptureDevice.default(for: .audio) else {
            throw Failure.engineUnavailable("no input device")
        }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw Failure.engineUnavailable(error.localizedDescription)
        }

        session.beginConfiguration()
        // Rebuilt every time: the picker may have changed, or the device may have been
        // unplugged and come back as a different object.
        for existing in session.inputs { session.removeInput(existing) }
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw Failure.engineUnavailable("\(device.localizedName) is not available")
        }
        session.addInput(input)
        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                throw Failure.engineUnavailable("no audio output")
            }
            session.addOutput(output)
        }
        session.commitConfiguration()

        session.startRunning()
        guard session.isRunning else {
            throw Failure.engineUnavailable("\(device.localizedName) did not start")
        }
    }

    /// Stops the session and returns a playable WAV, or nil if nothing usable was captured.
    @discardableResult
    func stop(minimumDuration: Double = 0.25) -> Data? {
        // Behind a start still in flight, so a quick tap stops the session it opened.
        sessionQueue.sync { stopSession(minimumDuration: minimumDuration) }
    }

    /// The last `seconds` of the recording so far as a WAV, and how many bytes have been
    /// recorded in all, so a caller can tell whether anything new arrived.
    func recent(seconds: Int) -> (wav: Data, total: Int) {
        let (tail, total) = lock.withLock { (Data(pcm.suffix(seconds * WAV.sampleRate * 2)), pcm.count) }
        return (WAV.file(pcm: tail), total)
    }

    private func stopSession(minimumDuration: Double) -> Data? {
        guard session.isRunning else { return nil }
        session.stopRunning()
        converter = nil

        let samples = lock.withLock { pcm }
        guard WAV.duration(pcmBytes: samples.count) >= minimumDuration else { return nil }
        return WAV.file(pcm: samples)
    }

    // MARK: - Capture callback

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        append(buffer, using: converter)
    }

    /// Wraps the sample buffer's own memory layout without assuming one: the format comes off
    /// the buffer, so Int16 and Float32 devices both work.
    private static func pcmBuffer(from sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              let format = AVAudioFormat(streamDescription: &asbd) else { return nil }

        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(frames),
            into: buffer.mutableAudioBufferList
        ) == noErr else { return nil }
        return buffer
    }

    /// Called on the capture queue: keep it allocation-light and lock-short.
    private func append(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter) {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let channel = out.int16ChannelData else { return }

        let byteCount = Int(out.frameLength) * MemoryLayout<Int16>.size * Int(target.channelCount)
        let chunk = Data(bytes: channel[0], count: byteCount)
        lock.withLock { pcm.append(chunk) }
        bufferHandler?(out)
        emitLevel(channel[0], frames: Int(out.frameLength))
    }

    /// Root mean square of the chunk, mildly curved so ordinary speech fills the meter.
    /// Throttled: the indicator redraws 20x/s at most, the capture callback runs hotter.
    private func emitLevel(_ samples: UnsafeMutablePointer<Int16>, frames: Int) {
        guard let levelHandler, frames > 0, Date().timeIntervalSince(lastLevelEmit) > 0.05 else { return }
        lastLevelEmit = Date()

        var sumOfSquares = 0.0
        for index in 0..<frames {
            let value = Double(samples[index]) / Double(Int16.max)
            sumOfSquares += value * value
        }
        let rms = (sumOfSquares / Double(frames)).squareRoot()
        let shaped = Float(min(1, pow(rms, 0.6) * 1.6))
        DispatchQueue.main.async { levelHandler(shaped) }
    }
}
