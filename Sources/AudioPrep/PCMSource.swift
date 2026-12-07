import AVFoundation
import Core

/// Where `AudioTranscodeJob` gets its audio: a sequence of mono 16 kHz Float32 PCM sample buffers.
/// Implementations are used from the job's serial queue only (except `cancel`, which may come from anywhere).
protocol PCMSource: AnyObject {
    /// Time stamp of the first buffer; the writer session starts there.
    var startTime: CMTime { get }
    /// Opens the source. Throws a `TranscriberError` on failure.
    func start() throws
    /// The next buffer, or nil at the end or on failure (see `failure`).
    func nextBuffer() -> CMSampleBuffer?
    /// Why `nextBuffer` returned nil, if it was not a normal end.
    var failure: Error? { get }
    /// Stops reading as soon as possible.
    func cancel()
}

/// PCM from an audio track through AVAssetReader; AVFoundation downmixes and resamples.
final class AssetPCMSource: PCMSource {
    private let asset: AVAsset
    private let track: AVAssetTrack
    private let range: CMTimeRange?
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?

    init(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange?) {
        self.asset = asset
        self.track = track
        self.range = range
    }

    var startTime: CMTime { range?.start ?? .zero }

    func start() throws {
        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: AACSettings.readerSettings)
        output.alwaysCopiesSampleData = false   // buffers go straight to the writer
        guard reader.canAdd(output) else {
            throw TranscriberError.audioProcessingFailed(loc("could not set up audio reading", "не удалось настроить чтение звука"))
        }
        reader.add(output)
        self.reader = reader
        self.output = output
        guard reader.startReading() else {
            throw TranscriberError.audioProcessingFailed(
                reader.error?.localizedDescription ?? loc("could not start reading", "не удалось начать чтение"))
        }
    }

    func nextBuffer() -> CMSampleBuffer? { output?.copyNextSampleBuffer() }

    var failure: Error? {
        guard let reader else { return nil }
        switch reader.status {
        case .failed:
            return TranscriberError.audioProcessingFailed(
                reader.error?.localizedDescription ?? loc("read error", "ошибка чтения"))
        case .cancelled:
            return TranscriberError.cancelled
        default:
            return nil
        }
    }

    func cancel() { reader?.cancelReading() }
}
