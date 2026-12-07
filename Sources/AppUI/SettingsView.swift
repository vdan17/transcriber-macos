import SwiftUI
import Core

/// The Settings window (⌘,): one tab per service plus Statistics and General. Fixed size, nothing scrolls.
struct SettingsView: View {
    let deps: AppDependencies
    @ObservedObject private var usage = UsageStore.shared

    var body: some View {
        TabView {
            DeepgramTab(deps: deps)
                .tabItem { Label("Deepgram", systemImage: "waveform") }
            AssemblyAITab()
                .tabItem { Label("AssemblyAI", systemImage: "person.2.fill") }
            GroqTab(deps: deps)
                .tabItem { Label("Groq", systemImage: "bolt.fill") }
            StatsTab()
                .tabItem { Label(loc("Statistics", "Статистика"), systemImage: "chart.bar.xaxis") }
            GeneralTab()
                .tabItem { Label(loc("General", "Общие"), systemImage: "gearshape") }
        }
        .frame(width: SettingsLayout.width, height: SettingsLayout.height)
        .onAppear { Task { await usage.refreshDeepgram(deps: deps) } }
    }
}

enum SettingsLayout {
    static let width: CGFloat = 520
    static let height: CGFloat = 290
    static let margin: CGFloat = 20
    static let labelWidth: CGFloat = 56
}

// MARK: - Tabs

struct DeepgramTab: View {
    let deps: AppDependencies
    @ObservedObject private var usage = UsageStore.shared
    @ObservedObject private var keys = KeyStatus.shared

    var body: some View {
        TabPage {
            KeyRow(provider: .deepgram, helpURL: URL(string: "https://console.deepgram.com/")!) {
                Task { await usage.refreshDeepgram(deps: deps) }
            }
            InfoBox(title: loc("Balance", "Баланс")) {
                HStack(spacing: 10) {
                    if usage.deepgramBalance == nil {
                        Link(loc("Deepgram Console", "Кабинет Deepgram"), destination: URL(string: "https://console.deepgram.com/")!)
                            .font(.caption)
                    }
                    RefreshButton(isWorking: usage.isCheckingDeepgram, enabled: keys.hasKey(.deepgram)) {
                        Task { await usage.refreshDeepgram(deps: deps) }
                    }
                }
            } content: {
                balance
            }
            Spacer(minLength: 0)
            Capability(text: loc("Tells speakers apart", "Различает собеседников"), systemImage: "person.2.fill")
        }
    }

    @ViewBuilder private var balance: some View {
        if let b = usage.deepgramBalance {
            let used = 1 - b.amount / DeepgramLedger.startingCredit
            Text(loc("Remaining: \(UsageText.usd(b.amount))", "Остаток: \(UsageText.usd(b.amount))"))
                .font(.callout.weight(.medium)).monospacedDigit()
            ProgressCapsule(value: min(1, max(0, used)))
            Text(usage.deepgramError ?? loc("as of \(Format.timeOrDate(b.capturedAt))", "по данным на \(Format.timeOrDate(b.capturedAt))"))
                .secondaryLine(warning: usage.deepgramError != nil)
        } else {
            let ledger = usage.deepgram
            if ledger.seconds > 0 {
                Text(loc("Transcribed: \(UsageText.hoursMinutes(ledger.seconds)) ≈ \(UsageText.usd(ledger.costUSD)) of the starting \(UsageText.usdWhole(DeepgramLedger.startingCredit)) (approx.)",
                         "Расшифровано: \(UsageText.hoursMinutes(ledger.seconds)) ≈ \(UsageText.usd(ledger.costUSD)) из стартовых \(UsageText.usdWhole(DeepgramLedger.startingCredit)) (примерно)"))
                    .font(.callout).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            } else {
                Text(loc("Nothing transcribed in this app yet", "Пока ничего не расшифровано в этой программе"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            ProgressCapsule(value: min(1, ledger.costUSD / DeepgramLedger.startingCredit))
            Text(usage.deepgramError ?? loc("The exact balance is shown if the key is allowed to view billing", "Точный остаток покажется, если ключ имеет право просмотра баланса"))
                .secondaryLine(warning: usage.deepgramError != nil)
        }
    }
}

struct AssemblyAITab: View {
    @ObservedObject private var usage = UsageStore.shared

    var body: some View {
        TabPage {
            KeyRow(provider: .assemblyAI, helpURL: URL(string: "https://www.assemblyai.com/dashboard/api-keys")!)
            InfoBox(title: loc("Balance", "Баланс")) {
                Link(loc("AssemblyAI Dashboard", "Кабинет AssemblyAI"), destination: URL(string: "https://www.assemblyai.com/dashboard")!)
                    .font(.caption)
            } content: {
                let ledger = usage.assembly
                if ledger.seconds > 0 {
                    Text(loc("Transcribed: \(UsageText.hoursMinutes(ledger.seconds)) ≈ \(UsageText.usd(ledger.costUSD)) of the starting \(UsageText.usdWhole(AssemblyLedger.startingCredit)) (approx.)",
                             "Расшифровано: \(UsageText.hoursMinutes(ledger.seconds)) ≈ \(UsageText.usd(ledger.costUSD)) из стартовых \(UsageText.usdWhole(AssemblyLedger.startingCredit)) (примерно)"))
                        .font(.callout).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
                        .help(loc("Counted only for recordings transcribed in this app", "Считается только по записям, расшифрованным в этой программе"))
                } else {
                    Text(loc("Nothing transcribed in this app yet", "Пока ничего не расшифровано в этой программе"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                ProgressCapsule(value: min(1, ledger.costUSD / AssemblyLedger.startingCredit))
                Text(loc("$0.21 per hour, +$0.02 with speakers, +$0.05 with frequent words", "$0,21 в час, +$0,02 с собеседниками, +$0,05 с частыми словами"))
                    .secondaryLine()
            }
            Spacer(minLength: 0)
            Capability(text: loc("Tells speakers apart", "Различает собеседников"), systemImage: "person.2.fill")
        }
    }
}

struct GroqTab: View {
    let deps: AppDependencies
    @AppStorage(SettingsKey.groqModel) private var groqModel: GroqModel = .largeV3
    @ObservedObject private var usage = UsageStore.shared
    @ObservedObject private var keys = KeyStatus.shared

    var body: some View {
        TabPage {
            KeyRow(provider: .groq, helpURL: URL(string: "https://console.groq.com/keys")!)
            FormRow(label: loc("Model", "Модель")) {
                Picker(loc("Model", "Модель"), selection: $groqModel) {
                    ForEach(GroqModel.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            InfoBox(title: loc("Limits", "Лимиты")) {
                RefreshButton(isWorking: usage.isChecking, enabled: keys.hasKey(.groq)) {
                    Task { await usage.refreshGroq(deps: deps) }
                }
                .help(loc("The check uses about 10 seconds of the hourly audio limit", "Проверка тратит около 10 секунд из часового лимита записи"))
            } content: {
                limits
            }
            Spacer(minLength: 0)
            Capability(text: loc("Free (up to ~8 h of audio per day), does not tell speakers apart", "Бесплатно (до ~8 ч записи в сутки), собеседников не различает"), systemImage: "person.fill")
        }
    }

    @ViewBuilder private var limits: some View {
        let snapshot = usage.groq
        if let snapshot, let h = UsageText.groqHour(snapshot) {
            Text(loc("Hourly limit: \(UsageText.minutes(h.used)) of \(UsageText.minutes(h.limit)) used", "Лимит в час: использовано \(UsageText.minutes(h.used)) из \(UsageText.minutes(h.limit))"))
                .font(.callout).monospacedDigit().lineLimit(1)
            HStack(spacing: 10) {
                ProgressCapsule(value: h.limit > 0 ? h.used / h.limit : 0)
                if h.restored {
                    Text(loc("limit restored", "лимит восстановлен")).font(.caption).foregroundStyle(.secondary).fixedSize()
                } else if let m = h.minutesToReset {
                    Text(loc("resets in \(m) min", "восстановится через \(m) мин")).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
            }
        } else {
            Text(loc("Appears after the first transcription or check", "Появится после первой расшифровки или проверки"))
                .font(.callout).foregroundStyle(.secondary)
            ProgressCapsule(value: 0)
        }
        Text(secondary(snapshot)).secondaryLine(warning: usage.checkError != nil)
    }

    private func secondary(_ s: RateLimitSnapshot?) -> String {
        if let e = usage.checkError { return e }
        guard let s else { return loc("The Refresh button asks the service for fresh numbers", "Кнопка «Обновить» спросит у сервиса свежие числа") }
        var parts: [String] = []
        if let limit = s.requestsLimit, let remaining = s.requestsRemaining {
            let restored = s.requestsResetAt.map { $0 <= Date() } ?? false
            let used = restored ? 0 : max(0, limit - remaining)
            parts.append(loc("Requests today: \(used) of \(limit)", "Запросов сегодня: \(used) из \(limit)"))
        }
        parts.append(loc("as of \(Format.timeOrDate(s.capturedAt))", "по данным на \(Format.timeOrDate(s.capturedAt))"))
        return parts.joined(separator: " · ")
    }
}

struct GeneralTab: View {
    @AppStorage(SettingsKey.keyterms) private var keytermsText = ""

    var body: some View {
        TabPage {
            LanguageSetting()
            Divider()
            let total = Keyterms.totalCount(keytermsText)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(loc("Frequent words and names", "Частые слова и имена")).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if total > Keyterms.maxCount {
                        Text(loc("Words: \(total) — only the first \(Keyterms.maxCount) are used", "Слов: \(total) — учтутся первые \(Keyterms.maxCount)"))
                            .font(.caption).foregroundStyle(.orange)
                    } else if total > 0 {
                        Text(loc("Words: \(total)", "Слов: \(total)")).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                TextEditor(text: $keytermsText)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 5).padding(.vertical, 4)
                    .frame(height: 78)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.14)))
                    .overlay(alignment: .topLeading) {
                        if keytermsText.isEmpty {
                            Text(loc("ChatGPT, Notion, Jane Smith", "ChatGPT, Notion, Иван Петров"))
                                .font(.system(size: 13)).foregroundStyle(.tertiary)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .allowsHitTesting(false)
                        }
                    }
                Text(loc("Brand names, people and terms that come up often in your recordings — the service will recognize them more reliably. For example: ChatGPT, Notion, Jane Smith",
                         "Названия, имена и термины, которые часто звучат в записях — сервис будет узнавать их точнее. Например: ChatGPT, Notion, Иван Петров"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button { JobQueue.openArchiveFolder() } label: {
                    Label(loc("Open Transcripts Folder", "Открыть папку с расшифровками"), systemImage: "folder")
                }
                .controlSize(.small)
                Spacer()
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Building blocks

/// Same margins and top alignment on every tab.
private struct TabPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(SettingsLayout.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// "Label   control": labels right-aligned in a fixed column.
private struct FormRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: SettingsLayout.labelWidth, alignment: .trailing)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Titled box with a trailing control in its header (the "Balance" / "Limits" block).
private struct InfoBox<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                trailing
            }
            .frame(height: 22)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 10)
    }
}

private struct RefreshButton: View {
    let isWorking: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if isWorking { ProgressView().controlSize(.small) }
            Button(loc("Refresh", "Обновить"), action: action)
                .controlSize(.small)
                .disabled(isWorking || !enabled)
        }
    }
}

private struct Capability: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private extension Text {
    func secondaryLine(warning: Bool = false) -> some View {
        self.font(.caption)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Key  Saved ✓ ····abcd [Change] [Delete]" or the entry field.
private struct KeyRow: View {
    let provider: ProviderID
    let helpURL: URL
    var onSaved: () -> Void = {}

    @ObservedObject private var keys = KeyStatus.shared
    @State private var draft = ""
    @State private var editing = false
    @State private var errorText: String?

    var body: some View {
        FormRow(label: loc("Key", "Ключ")) {
            VStack(alignment: .leading, spacing: 5) {
                if keys.hasKey(provider) && !editing {
                    savedLine
                } else {
                    entryLine
                    if !keys.hasKey(provider) {
                        Link(loc("Where to get a key?", "Где взять ключ?"), destination: helpURL).font(.caption)
                    }
                }
                if let errorText {
                    Text(errorText).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    private var savedLine: some View {
        HStack(spacing: 8) {
            Text(loc("Saved ", "Сохранён ")) + Text("✓").foregroundStyle(.green)
            if let tail = keys.tail(provider) {
                Text("····\(tail)").font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(loc("Change", "Изменить")) { draft = ""; errorText = nil; editing = true }
                .controlSize(.small)
            Button(loc("Delete", "Удалить"), role: .destructive, action: remove)
                .controlSize(.small)
        }
    }

    private var entryLine: some View {
        HStack(spacing: 8) {
            SecureField(loc("\(provider.displayName) API key", "Ключ доступа \(provider.displayName)"), text: $draft,
                        prompt: Text(loc("Paste your API key", "Вставьте ключ доступа")))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if editing {
                Button(loc("Save", "Сохранить"), action: save)
                    .controlSize(.small)
                    .disabled(cleaned.isEmpty)
                Button(loc("Cancel", "Отмена")) { draft = ""; errorText = nil; editing = false }
                    .controlSize(.small)
            } else {
                Button(loc("Save", "Сохранить"), action: save)
                    .buttonStyle(BrandButtonStyle())
                    .disabled(cleaned.isEmpty)
            }
        }
    }

    private var cleaned: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard !cleaned.isEmpty else { return }
        do {
            try keys.save(cleaned, for: provider)
            draft = ""
            editing = false
            errorText = nil
            onSaved()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try keys.remove(provider)
            errorText = nil
            onSaved()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
