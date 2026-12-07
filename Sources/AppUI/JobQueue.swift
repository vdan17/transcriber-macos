import AppKit
import AVFoundation
import Foundation
import Core

private struct OutputError: LocalizedError {
    var errorDescription: String? {
        loc("Could not save the transcript file: the disk is full or the folders are not accessible. Free up some space and try again.",
            "Не удалось сохранить файл с расшифровкой: на диске нет места или нет доступа к папкам. Освободите место и попробуйте снова.")
    }
}

private struct EmptyTranscriptError: LocalizedError {
    var errorDescription: String? { loc("No speech could be recognized in the recording.", "В записи не удалось распознать речь.") }
}

/// The list of jobs and the single worker that processes them one by one, in order.
@MainActor
final class JobQueue: ObservableObject {
    @Published private(set) var jobs: [Job] = [] {
        didSet { updateDockBadge() }
    }
    /// A short message under the drop zone ("skipped this file because...").
    @Published private(set) var notice: String?

    let deps: AppDependencies

    private var currentTask: Task<Void, Never>?
    private var currentJobID: UUID?
    /// Only progress/results carrying the live token are applied; stale ones (after cancel) are dropped.
    private var liveToken: UUID?
    private var activity: NSObjectProtocol?
    private var noticeToken = UUID()
    private var ticker: Timer?

    init(deps: AppDependencies) {
        self.deps = deps
        // Leftovers of a previous crash. No job can be running at launch.
        try? FileManager.default.removeItem(at: Self.tempRoot)
    }

    var unfinishedCount: Int { jobs.filter { $0.status.isActive }.count }
    var hasUnfinished: Bool { unfinishedCount > 0 }

    // MARK: Commands

    func add(_ urls: [URL], options: TranscriptionOptions = AppSettings.currentOptions()) {
        var rejected: [String] = []
        var unopenable: [String] = []
        for url in urls where url.isFileURL {
            if MediaFilter.isUnopenable(url) { unopenable.append(url.lastPathComponent); continue }
            guard MediaFilter.isMedia(url) else { rejected.append(url.lastPathComponent); continue }
            if jobs.contains(where: { $0.input == url && $0.status.isActive }) { continue }
            jobs.append(Job(input: url, options: options))
        }
        var notices: [String] = []
        if !unopenable.isEmpty { notices.append(MediaFilter.unopenableNotice(unopenable)) }
        if rejected.count == 1 {
            notices.append(loc("“\(rejected[0])” is not audio or video and was skipped.", "«\(rejected[0])» — не аудио и не видео, пропустил."))
        } else if rejected.count > 1 {
            let names = rejected.joined(separator: ", ")
            notices.append(loc("Skipped files that are not audio or video: \(names).", "Пропустил файлы, которые не аудио и не видео: \(names)."))
        }
        if !notices.isEmpty { showNotice(notices.joined(separator: " ")) }
        startNextIfIdle()
    }

    func cancel(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), job.status.isActive else { return }
        recordStats(job, outcome: .cancelled, progress: job.progress, errorMessage: nil, outputText: nil)
        if id == currentJobID {
            liveToken = nil               // ignore whatever the dying task still reports
            currentTask?.cancel()
        }
        update(id) { $0.status = .cancelled; $0.finishedAt = Date() }
    }

    func retry(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        switch job.status {
        case .failed, .cancelled:
            update(id) { $0.status = .waiting; $0.progress = nil; $0.startedAt = nil; $0.finishedAt = nil }
            startNextIfIdle()
        default: break
        }
    }

    func remove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        if job.status.isActive { cancel(id) }
        jobs.removeAll { $0.id == id }
    }

    func open(_ id: UUID) {
        if case .done(let url)? = jobs.first(where: { $0.id == id })?.status {
            NSWorkspace.shared.open(url)
        }
    }

    func reveal(_ id: UUID) {
        if case .done(let url)? = jobs.first(where: { $0.id == id })?.status {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Called when the app quits: stop the worker and remove temp files.
    func shutdown() {
        currentTask?.cancel()
        try? FileManager.default.removeItem(at: Self.tempRoot)
    }

    // MARK: Worker

    private static var tempRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Transcriber", isDirectory: true)
    }

    private func startNextIfIdle() {
        guard currentTask == nil else { return }
        guard let job = jobs.first(where: { $0.status == .waiting }) else {
            endActivity()
            stopTicker()
            return
        }
        beginActivity()
        Notifier.requestAuthorizationOnce()

        let token = UUID()
        liveToken = token
        currentJobID = job.id
        let now = Date()
        let rates = ProgressEstimator.rates(for: job.options.provider, history: ProgressHistory.load())
        update(job.id) {
            $0.status = .preparing(0)
            $0.startedAt = now
            $0.finishedAt = nil
            $0.progress = JobProgress(rates: rates, now: now)
        }
        startTicker()
        // Length of the recording, as early as possible (the exact value comes with the prepared audio).
        Task { [weak self] in
            let seconds = (try? await AVURLAsset(url: job.input).load(.duration)).map { CMTimeGetSeconds($0) }
            if let seconds, seconds.isFinite, seconds > 0 { self?.setAudioSeconds(job.id, token: token, seconds, overwrite: false) }
        }

        currentTask = Task { [weak self] in
            guard let self else { return }
            await self.run(job, token: token)
            self.currentTask = nil
            self.currentJobID = nil
            self.startNextIfIdle()
        }
    }

    private func run(_ job: Job, token: UUID) async {
        let fm = FileManager.default
        let workDir = Self.tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: workDir) }

        let report: @Sendable (JobStatus) -> Void = { [weak self] status in
            Task { @MainActor in self?.applyProgress(job.id, token: token, status) }
        }

        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
            let options = job.options

            // Check the key first: no point preparing an hour of audio if the key is missing.
            // The read may sit behind a macOS password prompt, so keep it off the main thread.
            let providerID = options.provider
            let read = await Task.detached { KeychainStore.read(providerID) }.value
            let apiKey: String
            switch read {
            case .found(let key): apiKey = key
            case .notFound: throw TranscriberError.missingAPIKey(providerID)
            default: throw KeychainAccessError(result: read)
            }
            try Task.checkCancellation()
            guard let provider = deps.providers[options.provider] else {
                throw TranscriberError.server(options.provider, loc("the service is not available in this version of the app.", "сервис недоступен в этой версии программы."))
            }

            let audio = try await deps.preparer.prepare(input: job.input, workDir: workDir) { p in
                report(.preparing(p))
            }
            try Task.checkCancellation()
            if audio.duration > 0 { setAudioSeconds(job.id, token: token, audio.duration, overwrite: true) }
            // The next stage starts now: upload for Deepgram/AssemblyAI, transcription for Groq.
            applyProgress(job.id, token: token,
                          ProgressEstimator.stages(for: options.provider).contains(.upload) ? .uploading(0) : .processing(nil))

            let transcript = try await provider.transcribe(
                audio: audio, options: options, apiKey: apiKey, workDir: workDir, preparer: deps.preparer
            ) { phase in
                switch phase {
                case .uploading(let p): report(.uploading(p))
                case .processing(let p): report(.processing(p))
                case .waitingRateLimit(let until): report(.waitingRateLimit(until: until))
                case .usage(let snapshot): Task { @MainActor in UsageStore.shared.update(snapshot) }
                }
            }
            try Task.checkCancellation()

            guard transcript.paragraphs.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw EmptyTranscriptError()
            }
            let text = deps.format(transcript, options)
            let saved = try Self.writeOutput(text, for: job.input)
            finish(job, token: token, .done(saved.url), appFolderOnly: saved.appFolderOnly, outputText: text)
        } catch {
            let wasCancelled = Task.isCancelled || error is CancellationError
                || (error as? TranscriberError) == .cancelled
            finish(job, token: token, wasCancelled ? .cancelled : .failed(Self.message(for: error)))
        }
    }

    private func applyProgress(_ id: UUID, token: UUID, _ new: JobStatus) {
        guard token == liveToken, let job = jobs.first(where: { $0.id == id }) else { return }
        switch (job.status, new) {
        case (.preparing(let old), .preparing(let p)): if p < old { return }
        case (_, .preparing): return        // a late "preparing" report after the stage moved on
        // Each report hops to the main actor in its own Task, so their order isn't guaranteed:
        // never let a late upload report pull the status back from "processing".
        case (.processing, .uploading), (.waitingRateLimit, .uploading): return
        case (.uploading(let old), .uploading(let p)): if p < old { return }
        default: break
        }
        guard job.status.isActive else { return }
        let provider = job.options.provider
        update(id) {
            $0.status = new
            $0.progress?.apply(new, provider: provider)
        }
    }

    private func setAudioSeconds(_ id: UUID, token: UUID, _ seconds: Double, overwrite: Bool) {
        guard token == liveToken else { return }
        let provider = jobs.first(where: { $0.id == id })?.options.provider ?? .deepgram
        update(id) {
            guard $0.progress != nil, overwrite || $0.progress?.audioSeconds == nil else { return }
            $0.progress?.audioSeconds = seconds
            $0.progress?.recompute(provider: provider)
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    /// Once a second while a job runs: move the bar along with time, refresh countdowns.
    private func tick() {
        guard let id = currentJobID, let job = jobs.first(where: { $0.id == id }), job.status.isRunning else { return }
        let provider = job.options.provider
        update(id) { $0.progress?.recompute(provider: provider) }
    }

    private func finish(_ job: Job, token: UUID, _ status: JobStatus, appFolderOnly: Bool = false, outputText: String? = nil) {
        guard token == liveToken else { return }   // cancelled or replaced while running (already counted by cancel())
        liveToken = nil
        var finalProgress = jobs.first(where: { $0.id == job.id })?.progress
        finalProgress?.finalize()
        switch status {
        case .done: recordStats(job, outcome: .done, progress: finalProgress, errorMessage: nil, outputText: outputText)
        case .failed(let message): recordStats(job, outcome: .failed, progress: finalProgress, errorMessage: message, outputText: nil)
        case .cancelled: recordStats(job, outcome: .cancelled, progress: finalProgress, errorMessage: nil, outputText: nil)
        default: break
        }
        if case .done = status, var p = jobs.first(where: { $0.id == job.id })?.progress {
            p.finalize()
            if let record = p.record(provider: job.options.provider) { ProgressHistory.add(record) }
            if let seconds = p.audioSeconds {
                switch job.options.provider {
                case .assemblyAI:
                    UsageStore.shared.addAssemblyJob(audioSeconds: seconds, speakers: job.options.speakers,
                                                     keyterms: !job.options.keyterms.isEmpty)
                case .deepgram:
                    UsageStore.shared.addDeepgramJob(audioSeconds: seconds, keyterms: !job.options.keyterms.isEmpty)
                case .groq:
                    break
                }
            }
            if job.options.provider == .deepgram {
                let deps = self.deps
                Task { await UsageStore.shared.refreshDeepgram(deps: deps) }
            }
        }
        update(job.id) { $0.status = status; $0.finishedAt = Date(); $0.savedInAppFolderOnly = appFolderOnly }
        switch status {
        case .done(let url):
            Notifier.post(title: loc("Done: \(job.fileName)", "Готово: \(job.fileName)"),
                          body: loc("Transcript saved: \(url.lastPathComponent)", "Расшифровка сохранена: \(url.lastPathComponent)"))
        case .failed(let message):
            Notifier.post(title: loc("Error: \(job.fileName)", "Ошибка: \(job.fileName)"), body: message)
        default: break
        }
    }

    /// One line in stats.json for a job that has just ended.
    private func recordStats(_ job: Job, outcome: JobStatRecord.Outcome, progress: JobProgress?,
                             errorMessage: String?, outputText: String?) {
        let now = Date()
        let options = job.options
        let started = jobs.first(where: { $0.id == job.id })?.startedAt ?? job.startedAt
        let audio = progress?.audioSeconds
        let done = outcome == .done
        StatsStore.shared.append(JobStatRecord(
            id: UUID(),
            finishedAt: now,
            provider: options.provider,
            audioSeconds: audio,
            totalSeconds: started.map { now.timeIntervalSince($0) },
            prepareSeconds: done ? progress?.stageSecs[.prepare] : nil,
            uploadSeconds: done ? progress?.stageSecs[.upload] : nil,
            processSeconds: done ? progress?.stageSecs[.process] : nil,
            outcome: outcome,
            errorMessage: errorMessage,
            outputWords: outputText.map(StatsPricing.wordCount),
            outputChars: outputText?.count,
            speakers: options.speakers,
            timestamps: options.timestamps,
            keyterms: !options.keyterms.isEmpty,
            estimatedCostUSD: done ? StatsPricing.cost(provider: options.provider, audioSeconds: audio ?? 0,
                                                       speakers: options.speakers, keyterms: !options.keyterms.isEmpty) : 0,
            waitedOnRateLimit: progress?.hadRateLimit ?? false))
    }

    private static func message(for error: Error) -> String {
        if let e = error as? TranscriberError { return e.errorDescription ?? loc("Something went wrong.", "Что-то пошло не так.") }
        if error is OutputError || error is EmptyTranscriptError || error is KeychainAccessError { return error.localizedDescription }
        if let e = error as? URLError { return TranscriberError.network(e.localizedDescription).errorDescription ?? "" }
        return loc("Something went wrong. Please try again.", "Что-то пошло не так. Попробуйте ещё раз.")
    }

    // MARK: Output file

    /// Where every transcript is kept first. Not protected by macOS privacy prompts, doubles as an archive.
    nonisolated static var archiveFolder: URL {
        AppFolders.transcripts()
    }

    /// Always saves a copy in the app's folder first, then one next to the original.
    /// If the folder of the original is not accessible, the job still succeeds with the app-folder copy.
    /// Never overwrites.
    nonisolated static func writeOutput(_ text: String, for input: URL) throws -> (url: URL, appFolderOnly: Bool) {
        let data = Data(text.utf8)
        let base = input.deletingPathExtension().lastPathComponent
        let fm = FileManager.default

        var archived: URL?
        do {
            try fm.createDirectory(at: archiveFolder, withIntermediateDirectories: true)
            archived = try writeUnique(data, base: base, in: archiveFolder)
        } catch {
            archived = nil
        }

        if let next = try? writeUnique(data, base: base, in: input.deletingLastPathComponent()) {
            return (next, false)
        }
        if let archived { return (archived, true) }
        throw OutputError()
    }

    func openArchiveFolder() { Self.openArchiveFolder() }

    static func openArchiveFolder() {
        try? FileManager.default.createDirectory(at: archiveFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(archiveFolder)
    }

    private nonisolated static func writeUnique(_ data: Data, base: String, in dir: URL) throws -> URL {
        let fm = FileManager.default
        for n in 1...9999 {
            let name = n == 1 ? "\(base).txt" : "\(base) (\(n)).txt"
            let url = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { continue }
            do {
                try data.write(to: url, options: [.withoutOverwriting])
                return url
            } catch let e as CocoaError where e.code == .fileWriteFileExists {
                continue
            }
        }
        throw OutputError()
    }

    // MARK: Helpers

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[i])
    }

    private func showNotice(_ text: String) {
        notice = text
        let token = UUID()
        noticeToken = token
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard let self, self.noticeToken == token else { return }
            self.notice = nil
        }
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: loc("Transcribing a recording", "Идёт расшифровка записи"))
    }

    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
    }

    private func updateDockBadge() {
        let n = unfinishedCount
        NSApplication.shared.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }
}
