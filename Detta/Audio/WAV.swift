import Foundation

/// The 16 kHz mono PCM format Groq's Whisper endpoint expects. Sending anything
/// richer just makes the upload bigger without improving the transcript.
enum WAV {
    static let sampleRate = 16_000
    static let channels = 1
    static let bitsPerSample = 16

    /// Wraps raw little-endian Int16 samples in a canonical 44-byte RIFF header.
    static func file(pcm: Data) -> Data {
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8

        var header = Data(capacity: 44)
        header.append(ascii: "RIFF")
        header.append(le32: UInt32(36 + pcm.count))
        header.append(ascii: "WAVE")
        header.append(ascii: "fmt ")
        header.append(le32: 16)                       // PCM subchunk size
        header.append(le16: 1)                        // format: PCM
        header.append(le16: UInt16(channels))
        header.append(le32: UInt32(sampleRate))
        header.append(le32: UInt32(byteRate))
        header.append(le16: UInt16(blockAlign))
        header.append(le16: UInt16(bitsPerSample))
        header.append(ascii: "data")
        header.append(le32: UInt32(pcm.count))
        return header + pcm
    }

    /// Seconds of audio in a raw PCM buffer, used to skip empty recordings.
    static func duration(pcmBytes: Int) -> Double {
        Double(pcmBytes) / Double(sampleRate * channels * bitsPerSample / 8)
    }
}

private extension Data {
    mutating func append(ascii: String) { append(contentsOf: Array(ascii.utf8)) }
    mutating func append(le16: UInt16) { append(contentsOf: Swift.withUnsafeBytes(of: le16.littleEndian, Array.init)) }
    mutating func append(le32: UInt32) { append(contentsOf: Swift.withUnsafeBytes(of: le32.littleEndian, Array.init)) }
}
