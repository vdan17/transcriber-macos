import AVFoundation
import Core

/// One read -> (optional loudness analysis) -> AAC write pass over an audio track.
///
/// The pass runs on its own serial queue (not the cooperative thread pool) and is driven by
/// `requestMediaDataWhenReady`, so the writer's back-pressure paces the reader without spinning.
/// AVFoundation objects stay on that queue; the only things touched from other threads are the
/// lock-protected flags below.
final class AudioTranscodeJob: @unchecked Sendable {
    private let asset: AVAsset
    private let track: AVAssetTrack
    private let range: CMTimeRange?
    private let outputURL: URL
    private let progressDuration: TimeInterval
    private let progress: (@Sendable (Double) -> Void)?
    private let queue = DispatchQueue(label: "audioprep.transcode", qos: .userInitiated)

    // Guarded by `lock`.
    private let lock = NSLock()
    private var cancelRequested = false
    private var finished = false
    private var continuation: CheckedContinuation<[Float], Error>?

    // Touched only on `queue`.
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private var meter: EnergyMeter?
    private var scratch = [Float]()
    private var lastProgress: DispatchTime = .now()
    private var startSeconds: TimeInterval = 0

    /// - Parameters:
    ///   - range: part of the track to convert, or nil for all of it.
    ///   - collectEnergy: also compute the RMS envelope (one value per `energyStep`).
    ///   - progressDuration: seconds that correspond to progress 1.0.
    init(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange?, outputURL: URL,
         collectEnergy: Bool, energyStep: TimeInterval,
         progressDuration: TimeInterval, progress: (@Sendable (Double) -> Void)?) {
        self.asset = asset
        self.track = track
        self.range = range
        self.outputURL = outputURL
        self.progressDuration = progressDuration
        self.progress = progress
        if collectEnergy {
            meter = EnergyMeter(samplesPerWindow: Int((AACSettings.sampleRate * energyStep).rounded()))
        }
    }

    /// Runs the pass. Returns the energy envelope (empty if not requested).
    /// On any failure or cancellation the partial output file is deleted.
    func run() async throws -> [Float] {
        try? FileManager.default.removeItem(at: outputURL)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<[Float], Error>) in
                    lock.lock()
                    continuation = c
                    lock.unlock()
                    queue.async { self.start() }
                }
            } onCancel: {
                lock.lock()
                cancelRequested = true
                lock.unlock()
            }
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    // MARK: - Everything below runs on `queue`

    private var isCancelRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelRequested
    }

    private func start() {
        if isCancelRequested { return finish(.failure(TranscriberError.cancelled)) }
        do {
            let reader = try AVAssetReader(asset: asset)
            if let range { reader.timeRange = range }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: AACSettings.readerSettings)
            output.alwaysCopiesSampleData = false   // we hand buffers straight to the writer
            guard reader.canAdd(output) else { throw fail(loc("could not set up audio reading", "не удалось настроить чтение звука")) }
            reader.add(output)

            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: AACSettings.writerSettings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw fail(loc("the encoder rejected the AAC settings", "кодер не принял параметры AAC")) }
            writer.add(input)
            self.reader = reader
            self.writer = writer

            guard reader.startReading() else {
                throw fail(reader.error?.localizedDescription ?? loc("could not start reading", "не удалось начать чтение"))
            }
            guard writer.startWriting() else {
                throw fail(writer.error?.localizedDescription ?? loc("could not start writing", "не удалось начать запись"))
            }
            let sessionStart = range?.start ?? .zero
            startSeconds = sessionStart.seconds
            writer.startSession(atSourceTime: sessionStart)

            input.requestMediaDataWhenReady(on: queue) { [self] in
                pump(output: output, input: input)
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func fail(_ detail: String) -> TranscriberError { .audioProcessingFailed(detail) }

    private func pump(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput) {
        guard let reader, let writer else { return }
        while input.isReadyForMoreMediaData {
            if isFinished { return }
            if isCancelRequested { return finish(.failure(TranscriberError.cancelled)) }

            guard let buffer = output.copyNextSampleBuffer() else {
                // End of data, or the reader broke.
                if reader.status == .failed {
                    return finish(.failure(fail(reader.error?.localizedDescription ?? loc("read error", "ошибка чтения"))))
                }
                if reader.status == .cancelled { return finish(.failure(TranscriberError.cancelled)) }
                input.markAsFinished()
                writer.finishWriting { [self] in
                    self.queue.async {
                        if writer.status == .completed {
                            self.reportProgress(1, force: true)
                            self.finish(.success(self.meter?.finish() ?? []))
                        } else {
                            self.finish(.failure(self.fail(writer.error?.localizedDescription ?? loc("write error", "ошибка записи"))))
                        }
                    }
                }
                return
            }

            analyse(buffer)
            reportProgress(buffer.presentationTimeStamp.seconds)
            if !input.append(buffer) {
                return finish(.failure(fail(writer.error?.localizedDescription ?? loc("encoding error", "ошибка кодирования"))))
            }
        }
    }

    /// Feed the PCM samples of one buffer to the loudness meter.
    private func analyse(_ buffer: CMSampleBuffer) {
        guard meter != nil, let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        let bytes = CMBlockBufferGetDataLength(block)
        let count = bytes / MemoryLayout<Float>.size
        guard count > 0 else { return }

        var pointer: UnsafeMutablePointer<Int8>?
        var lengthAtOffset = 0
        var total = 0
        let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                                 totalLengthOut: &total, dataPointerOut: &pointer)
        if status == kCMBlockBufferNoErr, let pointer, lengthAtOffset == total {
            // Common case: contiguous memory, read in place.
            pointer.withMemoryRebound(to: Float.self, capacity: count) { meter?.add($0, count: count) }
        } else {
            // Fragmented block buffer: copy into a scratch array first.
            if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
            let copied = scratch.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress!)
            }
            if copied == kCMBlockBufferNoErr {
                scratch.withUnsafeBufferPointer { meter?.add($0.baseAddress!, count: count) }
            }
        }
    }

    /// Throttled to ~20 calls per second.
    private func reportProgress(_ pts: TimeInterval, force: Bool = false) {
        guard let progress, progressDuration > 0 else { return }
        let now = DispatchTime.now()
        if !force, now.uptimeNanoseconds - lastProgress.uptimeNanoseconds < 50_000_000 { return }
        lastProgress = now
        let value = force ? 1 : (pts - startSeconds) / progressDuration
        progress(min(1, max(0, value)))
    }

    private var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    /// Completes the continuation exactly once; on failure also tears down reader and writer.
    private func finish(_ result: Result<[Float], Error>) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let c = continuation
        continuation = nil
        lock.unlock()

        if case .failure = result {
            reader?.cancelReading()
            if writer?.status == .writing { writer?.cancelWriting() }
        }
        c?.resume(with: result)
    }
}
