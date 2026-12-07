import SwiftUI
import UniformTypeIdentifiers
import Core

struct MainView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var queue: JobQueue
    @ObservedObject private var keys = KeyStatus.shared
    @ObservedObject private var usage = UsageStore.shared

    @AppStorage(SettingsKey.provider) private var provider: ProviderID = .deepgram
    @AppStorage(SettingsKey.language) private var language: SpokenLanguage = .russian
    @AppStorage(SettingsKey.timestamps) private var timestamps = false
    @AppStorage(SettingsKey.speakers) private var speakers = false
    @AppStorage(SettingsKey.expectedSpeakers) private var expectedSpeakers = 0

    @State private var dropTargeted = false
    @State private var showImporter = false
    /// First launch (or an upgrade from a version without language choice): ask once.
    @State private var showLanguageChooser = !AppLanguage.hasBeenChosen

    private var hasJobs: Bool { !queue.jobs.isEmpty }

    var body: some View {
        VStack(spacing: 14) {
            header
            optionsCard
            if !keys.hasKey(provider) { keyBanner.transition(.opacity.combined(with: .move(edge: .top))) }

            Group {
                if hasJobs {
                    DropStrip(highlighted: dropTargeted) { showImporter = true }
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                } else {
                    DropHero(highlighted: dropTargeted) { showImporter = true }
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
            }

            if let notice = queue.notice {
                Label(notice, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
            if hasJobs { jobList.transition(.opacity) }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .ignoresSafeArea(.container, edges: .top)
        .background(AppBackground())
        .animation(.snappy, value: hasJobs)
        .animation(.snappy, value: keys.hasKey(provider))
        .animation(.snappy, value: speakers)
        .animation(.snappy, value: queue.notice)
        .tint(Brand.violet)
        .dropDestination(for: URL.self) { urls, _ in
            queue.add(urls.filter(\.isFileURL))
            return true
        } isTargeted: { dropTargeted = $0 }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: MediaFilter.allowedTypes,
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { queue.add(urls) }
        }
        .sheet(isPresented: $showLanguageChooser) {
            LanguageChooserView { language in
                AppLanguage.choose(language)
                showLanguageChooser = false
            }
            .interactiveDismissDisabled()
        }
        .onAppear { keys.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            keys.refresh()
        }
    }

    // MARK: Header (sits in the hidden title bar, next to the window buttons)

    private var header: some View {
        Text(AppInfo.name)
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .overlay(alignment: .trailing) {
                // Mirrors the window buttons: same size class and the same inset from the edge.
                TitleBarSettingsButton()
                    .padding(.trailing, -9)
            }
            .padding(.bottom, 4)
    }

    // MARK: Options

    private var optionsCard: some View {
        VStack(spacing: 12) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(loc("Service", "Сервис")).font(.caption).foregroundStyle(.secondary)
                    Picker(loc("Service", "Сервис"), selection: $provider) {
                        ForEach(ProviderID.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 270)
                    if let hint = UsageText.hint(for: provider, groq: usage.groq, ledger: usage.assembly,
                                                 deepgram: usage.deepgram, balance: usage.deepgramBalance) {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 4) {
                    Text(loc("Recording language", "Язык записи")).font(.caption).foregroundStyle(.secondary)
                    Picker(loc("Recording language", "Язык записи"), selection: $language) {
                        ForEach(SpokenLanguage.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            Divider().opacity(0.6)
            HStack(spacing: 20) {
                Toggle(loc("Timestamps", "Метки времени"), isOn: $timestamps)
                    .help(loc("Each paragraph starts with its time, for example [01:02:03]",
                              "Перед каждым абзацем будет стоять время, например [01:02:03]"))
                Toggle(loc("Speakers", "Собеседники"), isOn: $speakers)
                    .disabled(!provider.supportsSpeakers)
                    .help(loc("Label who is speaking: Speaker A, Speaker B…", "Подписывать, кто говорит: Спикер A, Спикер B…"))
                if speakers && provider.supportsSpeakers {
                    HStack(spacing: 4) {
                        Text(loc("count:", "сколько:")).font(.callout).foregroundStyle(.secondary)
                        Picker(loc("Number of speakers", "Сколько собеседников"), selection: $expectedSpeakers) {
                            Text(loc("auto", "авто")).tag(0)
                            ForEach(2...4, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .help(loc("If you know how many people speak in the recording, set it — the service will separate them more accurately",
                                  "Если знаете, сколько людей говорит в записи, укажите — сервис разделит их точнее"))
                    }
                    .transition(.opacity)
                }
                if !provider.supportsSpeakers {
                    Text(loc("\(provider.displayName) does not tell speakers apart", "\(provider.displayName) не различает собеседников"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .toggleStyle(.checkbox)
        }
        .padding(16)
        .card(radius: 16)
    }

    private var keyBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "key.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.orange.opacity(0.18)))
            VStack(alignment: .leading, spacing: 1) {
                Text(loc("\(provider.displayName) key needed", "Нужен ключ \(provider.displayName)")).font(.headline)
                Text(loc("Paste it once in Settings", "Один раз вставьте его в настройках"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            SettingsLink { Text(loc("Open Settings", "Открыть настройки")) }
                .buttonStyle(BrandButtonStyle())
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(scheme == .dark ? Color.yellow.opacity(0.14) : Color(red: 1.0, green: 0.95, blue: 0.74)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.yellow.opacity(scheme == .dark ? 0.35 : 0.55)))
    }

    // MARK: Jobs

    private var jobList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                // Newest on top. Display order only: the queue still processes oldest first.
                ForEach(Array(queue.jobs.reversed())) { job in
                    JobRow(job: job)
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.automatic)
        .mask(
            // fade the very top and bottom edges of the list a little
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 6)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 6)
            }
        )
    }
}

// MARK: - Drop zone (big when empty, a thin strip when there are jobs)

private struct DropBorder: View {
    let radius: CGFloat
    let highlighted: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(highlighted ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color.secondary.opacity(0.40)),
                          style: StrokeStyle(lineWidth: highlighted ? 2.5 : 1.5,
                                             dash: highlighted ? [] : [8, 6]))
    }
}

private struct DropHero: View {
    @Environment(\.colorScheme) private var scheme
    let highlighted: Bool
    let choose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Brand.gradient.opacity(highlighted ? 0.28 : 0.14))
                    .frame(width: 104, height: 104)
                Image(systemName: "waveform")
                    .font(.system(size: 46, weight: .regular))
                    .foregroundStyle(Brand.gradient)
                    .symbolEffect(.variableColor.iterative.reversing, isActive: highlighted)
            }
            .scaleEffect(highlighted ? 1.08 : 1)

            VStack(spacing: 5) {
                Text(loc("Drop audio or video here", "Перетащите аудио или видео"))
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                Text(loc("Get a .txt transcript next to the file", "Получите текст в .txt рядом с файлом"))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            Button(loc("Choose Files…", "Выбрать файлы…"), action: choose)
                .buttonStyle(BrandButtonStyle(large: true))
                .keyboardShortcut("o", modifiers: .command)
                .padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minHeight: 220)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(highlighted ? Brand.violet.opacity(0.12)
                      : (scheme == .dark ? Color.white.opacity(0.03) : Color.white.opacity(0.45)))
        )
        .overlay(DropBorder(radius: 22, highlighted: highlighted))
        .scaleEffect(highlighted ? 1.012 : 1)
        .animation(.snappy, value: highlighted)
    }
}

private struct DropStrip: View {
    @Environment(\.colorScheme) private var scheme
    let highlighted: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(Brand.gradient)
                    .font(.system(size: 16))
                Text(loc("Drop more files or press ⌘O", "Перетащите ещё файлы или нажмите ⌘O"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(highlighted ? Color.primary : Color.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(highlighted ? Brand.violet.opacity(0.12)
                          : (scheme == .dark ? Color.white.opacity(0.03) : Color.white.opacity(0.45)))
            )
            .overlay(DropBorder(radius: 14, highlighted: highlighted))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .keyboardShortcut("o", modifiers: .command)
        .scaleEffect(highlighted ? 1.01 : 1)
        .animation(.snappy, value: highlighted)
    }
}

// MARK: - Job row

private struct JobRow: View {
    @EnvironmentObject private var queue: JobQueue
    let job: Job
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: Self.fileIcon(for: job.input))
                .resizable()
                .interpolation(.high)
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(job.fileName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    trailing
                }
                Text(job.statusText)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if job.showsProgressBar {
                    ProgressCapsule(value: job.progressValue)
                        .padding(.top, 2)
                }
                if case .done = job.status, job.savedInAppFolderOnly {
                    Text(loc("Saved in the app folder (no access to the file's folder)", "Сохранено в папке программы (нет доступа к папке с файлом)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if case .done = job.status {
                    HStack(spacing: 6) {
                        Button(loc("Open Transcript", "Открыть текст")) { queue.open(job.id) }
                            .buttonStyle(BrandButtonStyle())
                        IconButton(systemName: "folder", help: loc("Show in Finder", "Показать в Finder")) { queue.reveal(job.id) }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(14)
        .card()
        .onHover { hovering = $0 }
        .animation(.snappy, value: hovering)
        .animation(.snappy, value: job.status.isActive)
    }

    /// Elapsed time, state glyph and the quiet icon buttons.
    private var trailing: some View {
        HStack(spacing: 4) {
            if job.status.isRunning, let start = job.startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Format.clock(context.date.timeIntervalSince(start)))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            switch job.status {
            case .waiting, .preparing, .uploading, .processing, .waitingRateLimit:
                IconButton(systemName: "xmark", help: loc("Cancel", "Отменить"), restingOpacity: hovering ? 1 : 0.55) { queue.cancel(job.id) }
            case .done:
                IconButton(systemName: "xmark", help: loc("Remove from list", "Убрать из списка"), restingOpacity: hovering ? 1 : 0) { queue.remove(job.id) }
            case .failed, .cancelled:
                IconButton(systemName: "arrow.clockwise", help: loc("Retry", "Повторить"), restingOpacity: hovering ? 1 : 0.55) { queue.retry(job.id) }
                IconButton(systemName: "xmark", help: loc("Remove from list", "Убрать из списка"), restingOpacity: hovering ? 1 : 0) { queue.remove(job.id) }
            }
            glyph.frame(width: 22, height: 22)
        }
    }

    @ViewBuilder private var glyph: some View {
        switch job.status {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 18))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.system(size: 16))
        case .cancelled:
            Image(systemName: "minus.circle").foregroundStyle(.secondary).font(.system(size: 18))
        case .waiting:
            Image(systemName: "clock").foregroundStyle(.secondary).font(.system(size: 16))
        case .waitingRateLimit:
            Image(systemName: "hourglass").foregroundStyle(.orange).font(.system(size: 16))
        case .preparing, .uploading, .processing:
            ProgressView().controlSize(.small)
        }
    }

    private static func fileIcon(for url: URL) -> NSImage {
        if FileManager.default.fileExists(atPath: url.path) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        let type = UTType(filenameExtension: url.pathExtension) ?? .audiovisualContent
        return NSWorkspace.shared.icon(for: type)
    }
}

/// Settings button (⌘,) in the title bar row: quiet by default, a native-looking highlight on hover.
private struct TitleBarSettingsButton: View {
    @State private var hovering = false

    var body: some View {
        SettingsLink {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.08 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(loc("Settings (⌘,)", "Настройки (⌘,)"))
    }
}
