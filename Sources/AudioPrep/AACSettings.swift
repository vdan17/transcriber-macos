import AVFoundation

/// Audio formats used throughout AudioPrep: what we read from the source (PCM) and what we write (AAC).
enum AACSettings {
    static let sampleRate: Double = 16_000
    static let bitRate: Int = 32_000

    /// What AVAssetReaderTrackOutput should hand us: mono 16 kHz Float32 PCM.
    /// AVFoundation does the downmix and resampling for us.
    static var readerSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    /// What AVAssetWriterInput should encode: AAC-LC, mono, 16 kHz, 32 kbit/s.
    static var writerSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
    }
}
