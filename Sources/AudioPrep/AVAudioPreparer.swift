import AVFoundation
import Core

/// Turns any audio/video file AVFoundation can open into mono 16 kHz AAC 32 kbit/s .m4a,
/// and later cuts that file into pieces at the quietest moments. No ffmpeg needed.
public final class AVAudioPreparer: AudioPreparing {
    /// Loudness envelope resolution, seconds.
    static let energyStep: TimeInterval = 0.1
    /// How many chunk files are encoded at the same time.
    static let maxParallelChunks = 4

    public init() {}

    // MARK: - prepare

    public func prepare(input: URL, workDir: URL,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedAudio {
        guard FileManager.default.fileExists(atPath: input.path) else {
            throw TranscriberError.audioProcessingFailed(loc("file not found", "файл не найден"))
        }
        try createDirectory(workDir)

        let outputURL = workDir.appendingPathComponent("prepared.m4a")
        let pcm: PCMSource
        let expectedDuration: TimeInterval
        if OggOpusReader.looksLikeOgg(input) {
            // AVFoundation cannot open Ogg; Opus voice messages are decoded by our own reader.
            let reader = try OggOpusReader(url: input)
            pcm = reader
            expectedDuration = reader.duration
        } else {
            let source = try await Self.openAudio(at: input, unreadableIsUnsupported: true)
            pcm = AssetPCMSource(asset: source.asset, track: source.track, range: nil)
            expectedDuration = source.duration
        }
        progress(0)

        let job = AudioTranscodeJob(source: pcm, outputURL: outputURL, collectEnergy: true,
                                    energyStep: Self.energyStep, progressDuration: expectedDuration,
                                    progress: progress)
        let energy = try await job.run()

        // Report the real length of what we wrote, not what we expected.
        let written = try? await AVURLAsset(url: outputURL).load(.duration).seconds
        let duration = (written?.isFinite == true ? written : nil) ?? expectedDuration
        return PreparedAudio(url: outputURL, duration: duration, energy: energy, energyStep: Self.energyStep)
    }

    // MARK: - split

    public func split(_ audio: PreparedAudio, maxChunkDuration: TimeInterval,
                      workDir: URL) async throws -> [AudioChunk] {
        if audio.duration <= maxChunkDuration {
            return [AudioChunk(url: audio.url, start: 0, duration: audio.duration)]
        }
        try Task.checkCancellation(as: TranscriberError.cancelled)
        try createDirectory(workDir)

        let cuts = SplitPlanner.cutPoints(duration: audio.duration, maxChunk: maxChunkDuration,
                                          energy: audio.energy, step: audio.energyStep)
        let bounds = [0] + cuts + [audio.duration]
        let pieces: [(index: Int, start: TimeInterval, duration: TimeInterval, url: URL)] =
            (0..<(bounds.count - 1)).map { i in
                (i, bounds[i], bounds[i + 1] - bounds[i],
                 workDir.appendingPathComponent(String(format: "chunk_%03d.m4a", i)))
            }

        do {
            let chunks = try await withThrowingTaskGroup(of: AudioChunk.self) { group in
                var results: [AudioChunk] = []
                var next = 0
                func startNext() {
                    let p = pieces[next]
                    next += 1
                    group.addTask { try await Self.encodeChunk(from: audio.url, start: p.start,
                                                              duration: p.duration, to: p.url) }
                }
                while next < min(Self.maxParallelChunks, pieces.count) { startNext() }
                while let chunk = try await group.next() {
                    results.append(chunk)
                    if next < pieces.count { startNext() }
                }
                return results
            }
            return chunks.sorted { $0.start < $1.start }
        } catch {
            for p in pieces { try? FileManager.default.removeItem(at: p.url) }
            throw error
        }
    }

    // MARK: - extract

    public func extract(_ audio: PreparedAudio, start: TimeInterval, end: TimeInterval,
                        workDir: URL) async throws -> AudioChunk {
        guard start.isFinite, end.isFinite else {
            throw TranscriberError.audioProcessingFailed(loc("invalid time range", "некорректный отрезок"))
        }
        let s = max(0, start)
        let e = min(audio.duration, end)
        guard e - s > 0.05 else {
            throw TranscriberError.audioProcessingFailed(loc("the audio segment is empty", "пустой отрезок звука"))
        }
        try Task.checkCancellation(as: TranscriberError.cancelled)
        try createDirectory(workDir)
        // Unique name: several clips may be cut at the same time.
        let name = "clip_\(Int((s * 1000).rounded()))_\(Int((e * 1000).rounded())).m4a"
        let url = workDir.appendingPathComponent(name)
        return try await Self.encodeChunk(from: audio.url, start: s, duration: e - s, to: url)
    }

    private static func encodeChunk(from url: URL, start: TimeInterval, duration: TimeInterval,
                                    to output: URL) async throws -> AudioChunk {
        let source = try await openAudio(at: url, unreadableIsUnsupported: false)
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 16_000),
                                duration: CMTime(seconds: duration, preferredTimescale: 16_000))
        let job = AudioTranscodeJob(source: AssetPCMSource(asset: source.asset, track: source.track, range: range),
                                    outputURL: output, collectEnergy: false, energyStep: energyStep,
                                    progressDuration: duration, progress: nil)
        _ = try await job.run()
        return AudioChunk(url: output, start: start, duration: duration)
    }

    // MARK: - helpers

    /// Opens the file and finds its first audio track, translating failures into TranscriberError.
    private static func openAudio(at url: URL, unreadableIsUnsupported: Bool) async throws
        -> (asset: AVURLAsset, track: AVAssetTrack, duration: TimeInterval) {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            if Task.isCancelled { throw TranscriberError.cancelled }
            if unreadableIsUnsupported {
                let ext = url.pathExtension.lowercased()
                throw TranscriberError.unsupportedFormat(ext.isEmpty ? loc("no extension", "без расширения") : ext)
            }
            throw TranscriberError.audioProcessingFailed(error.localizedDescription)
        }
        guard let track = tracks.first else { throw TranscriberError.noAudioTrack }

        // Prefer the audio track's own length; fall back to the whole asset.
        var duration = (try? await track.load(.timeRange).duration.seconds) ?? .nan
        if !duration.isFinite || duration <= 0 {
            duration = (try? await asset.load(.duration).seconds) ?? .nan
        }
        guard duration.isFinite, duration > 0 else {
            throw TranscriberError.audioProcessingFailed(loc("could not determine the duration", "не удалось определить длительность"))
        }
        return (asset, track, duration)
    }

    private func createDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw TranscriberError.audioProcessingFailed(error.localizedDescription)
        }
    }
}

private extension Task where Success == Never, Failure == Never {
    /// Throws `error` instead of CancellationError when the current task is cancelled.
    static func checkCancellation(as error: Error) throws {
        if Task.isCancelled { throw error }
    }
}
