import AVFoundation
import AudioToolbox
import Core

/// Decodes an Opus stream in an Ogg container (Telegram, WhatsApp and similar voice messages)
/// with Apple's own Opus decoder and delivers mono 16 kHz Float32 PCM.
///
/// Pipeline: Ogg pages -> packets -> `AVAudioConverter` (Opus -> 48 kHz Float32) -> drop pre-skip,
/// trim to the end granule -> downmix to mono -> 3:1 resampling -> `CMSampleBuffer`.
final class OggOpusReader: PCMSource, @unchecked Sendable {
    /// Quick check for the Ogg capture pattern at the start of a file.
    static func looksLikeOgg(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)).map { Array($0) == OggPage.capturePattern } ?? false
    }

    /// Opus packets decoded per call; about half a second of speech at the usual 20 ms.
    private static let batchSamples = 24_000

    let head: OpusHead
    /// Length of the audio after pre-skip and end trimming, seconds.
    let duration: TimeInterval

    private let data: Data
    private var demuxer: OggDemuxer
    private let playable48k: Int
    private var skipRemaining: Int
    private var leadMeasured = false
    private var remaining48k: Int
    private var resampler = OpusResampler()
    private var converter: AVAudioConverter?
    private var outputFrames = 0           // 16 kHz samples delivered so far
    private let expectedFrames: Int        // 16 kHz samples in total
    private var flushed = false
    private let lock = NSLock()
    private var cancelled = false
    private(set) var failure: Error?

    var startTime: CMTime { .zero }

    /// Reads and checks the headers and works out the exact length. Throws `unsupportedFormat`
    /// for Vorbis and other codecs inside Ogg, and for Opus layouts other than mono/stereo.
    init(url: URL) throws {
        let data: Data
        do { data = try Data(contentsOf: url, options: .alwaysMapped) } catch {
            throw TranscriberError.audioProcessingFailed(error.localizedDescription)
        }
        var demuxer = OggDemuxer(data: data)
        guard let first = demuxer.nextPacket() else {
            throw TranscriberError.audioProcessingFailed(loc("damaged Ogg file", "повреждён файл Ogg"))
        }
        switch OggCodec.identify(firstPacket: first) {
        case .opus: break
        case .vorbis:
            throw TranscriberError.unsupportedFormat("Ogg Vorbis")
        case .other(let name):
            throw TranscriberError.unsupportedFormat(name)
        }
        let head = try OpusHead.parse(first)
        _ = demuxer.nextPacket()    // OpusTags (comments), not needed

        // Pass 1: total decodable samples, so the length is known before any decoding starts.
        var counter = demuxer
        var total = 0
        while let packet = counter.nextPacket() { total += OpusPacket.sampleCount(packet) ?? 0 }
        var playable = total - head.preSkip
        guard playable > 0 else { throw TranscriberError.noAudioTrack }
        if let granule = OggDemuxer.finalGranule(of: data), granule > Int64(head.preSkip) {
            playable = min(playable, Int(granule) - head.preSkip)   // the last packet may carry padding
        }

        self.data = data
        self.demuxer = demuxer
        self.head = head
        self.playable48k = playable
        self.skipRemaining = head.preSkip
        self.remaining48k = playable
        self.expectedFrames = Int((Double(playable) / Double(OpusResampler.factor)).rounded())
        self.duration = Double(playable) / Double(OpusPacket.sampleRate)
    }

    // MARK: - PCMSource

    func start() throws {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(OpusPacket.sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(head.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(OpusPacket.sampleRate),
                                      channels: AVAudioChannelCount(head.channels), interleaved: false),
              let converter = AVAudioConverter(from: opus, to: pcm) else {
            throw TranscriberError.audioProcessingFailed(loc("the system has no Opus decoder", "в системе нет декодера Opus"))
        }
        self.converter = converter
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    func nextBuffer() -> CMSampleBuffer? {
        while failure == nil {
            lock.lock(); let stop = cancelled; lock.unlock()
            if stop { failure = TranscriberError.cancelled; return nil }
            if flushed { return nil }

            var samples = [Float]()
            if remaining48k > 0, let decoded = readBatch() {
                samples = resampler.process(decoded)
            } else if failure == nil {
                // End of the packets (or of the playable range): flush the filter tail and pad/trim
                // to the exact length.
                flushed = true
                samples = resampler.finish()
                if outputFrames + samples.count < expectedFrames {
                    samples += [Float](repeating: 0, count: expectedFrames - outputFrames - samples.count)
                }
            }
            if outputFrames + samples.count > expectedFrames {
                samples.removeLast(outputFrames + samples.count - expectedFrames)
            }
            guard !samples.isEmpty else { continue }
            let pts = CMTime(value: CMTimeValue(outputFrames), timescale: Int32(AACSettings.sampleRate))
            outputFrames += samples.count
            if let buffer = Self.makeSampleBuffer(samples, pts: pts) { return buffer }
            failure = TranscriberError.audioProcessingFailed(loc("internal audio buffer error", "ошибка внутреннего буфера звука"))
        }
        return nil
    }

    // MARK: - Decoding

    /// Decodes the next batch of packets and returns mono 48 kHz samples (pre-skip and tail already
    /// applied), or nil when there are no more packets.
    private func readBatch() -> [Float]? {
        var packets: [Data] = []
        var counts: [Int] = []
        var samples = 0
        while samples < Self.batchSamples, let packet = demuxer.nextPacket() {
            guard let n = OpusPacket.sampleCount(packet) else { continue }   // empty or damaged packet
            packets.append(packet)
            counts.append(n)
            samples += n
        }
        guard !packets.isEmpty else { return nil }

        let decoded: AVAudioPCMBuffer
        do { decoded = try decode(packets, counts: counts) } catch {
            failure = error
            return nil
        }
        if !leadMeasured {
            // Apple's decoder swallows the first ~2.5 ms of the stream (120 samples at 48 kHz) on its own.
            // Measure how many samples the first batch is short by, and take that off the pre-skip, so the
            // timeline stays exact whatever the decoder does.
            leadMeasured = true
            let lead = min(max(0, samples - Int(decoded.frameLength)), skipRemaining)
            skipRemaining -= lead
        }
        var skip = min(skipRemaining, Int(decoded.frameLength))
        skipRemaining -= skip
        let available = Int(decoded.frameLength) - skip
        let take = min(available, remaining48k)
        remaining48k -= take
        guard take > 0, let channelData = decoded.floatChannelData else { return [] }
        skip = max(skip, 0)
        let channels = (0..<head.channels).map { UnsafePointer(channelData[$0] + skip) }
        return OpusResampler.downmix(channels, count: take, gain: head.gainFactor)
    }

    private func decode(_ packets: [Data], counts: [Int]) throws -> AVAudioPCMBuffer {
        guard let converter else {
            throw TranscriberError.audioProcessingFailed(loc("the Opus decoder is not ready", "декодер Opus не готов"))
        }
        let maxSize = packets.map(\.count).max() ?? 1
        let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: AVAudioPacketCount(packets.count),
                                            maximumPacketSize: maxSize)
        guard let descriptions = input.packetDescriptions else {
            throw TranscriberError.audioProcessingFailed(loc("the Opus decoder is not ready", "декодер Opus не готов"))
        }
        var offset = 0
        for (i, packet) in packets.enumerated() {
            packet.withUnsafeBytes { raw in
                (input.data + offset).copyMemory(from: raw.baseAddress!, byteCount: packet.count)
            }
            descriptions[i] = AudioStreamPacketDescription(mStartOffset: Int64(offset),
                                                           mVariableFramesInPacket: UInt32(counts[i]),
                                                           mDataByteSize: UInt32(packet.count))
            offset += packet.count
        }
        input.packetCount = AVAudioPacketCount(packets.count)
        input.byteLength = UInt32(offset)

        let total = counts.reduce(0, +)
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(total)) else {
            throw TranscriberError.audioProcessingFailed(loc("out of memory", "не хватило памяти"))
        }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if status == .error || output.frameLength == 0 {
            throw TranscriberError.audioProcessingFailed(
                conversionError?.localizedDescription ?? loc("Opus decoding failed", "не удалось декодировать Opus"))
        }
        return output
    }

    // MARK: - Sample buffers

    private static func makeSampleBuffer(_ samples: [Float], pts: CMTime) -> CMSampleBuffer? {
        var description = AudioStreamBasicDescription(
            mSampleRate: AACSettings.sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &format) == noErr, let format else { return nil }
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var buffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count,
            presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &buffer) == noErr else { return nil }
        return buffer
    }
}
