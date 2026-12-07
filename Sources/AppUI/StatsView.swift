import SwiftUI
import Core

/// Statistics tab: totals for the month / all time, per-service table, errors.
struct StatsTab: View {
    @ObservedObject private var stats = StatsStore.shared
    @State private var period: StatsPeriod = .month
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if stats.records.isEmpty {
                empty
            } else {
                content(StatsSummary(records: stats.records, period: period))
            }
        }
        .padding(SettingsLayout.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Brand.gradient)
            Text(loc("Statistics will appear after the first transcription", "Статистика появится после первой расшифровки"))
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func content(_ s: StatsSummary) -> some View {
        Picker(loc("Period", "Период"), selection: $period) {
            ForEach(StatsPeriod.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 240)
        .frame(maxWidth: .infinity)

        HStack(spacing: 10) {
            Tile(value: "\(s.files)", label: loc("Files", "Файлов"))
            Tile(value: s.files > 0 ? UsageText.hoursMinutes(s.audioSeconds) : "—", label: loc("Audio length", "Часов записи"))
            Tile(value: s.files > 0 ? UsageText.usd(s.costUSD) : "—", label: loc("Spent ≈", "Потрачено ≈"))
        }
        if s.files > 0 {
            Text(loc("≈ \(UsageText.grouped(s.words)) words of text · longest file \(UsageText.hoursMinutes(s.longestSeconds))",
                     "≈ \(UsageText.grouped(s.words)) слов текста · самый длинный файл \(UsageText.hoursMinutes(s.longestSeconds))"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }

        table(s)
        Spacer(minLength: 0)
        bottom(s)
    }

    private func table(_ s: StatsSummary) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 4) {
            GridRow {
                Text(loc("Service", "Сервис")).frame(maxWidth: .infinity, alignment: .leading).gridColumnAlignment(.leading)
                Text(loc("Files", "Файлов")); Text(loc("Audio", "Часов")); Text("≈ $"); Text(loc("Speed", "Скорость"))
            }
            .font(.caption).foregroundStyle(.secondary)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(s.providers, id: \.provider) { p in
                let has = p.files > 0
                GridRow {
                    Text(p.provider.displayName).frame(maxWidth: .infinity, alignment: .leading)
                    Text(has ? "\(p.files)" : "—")
                    Text(has ? UsageText.hoursMinutes(p.audioSeconds) : "—")
                    Text(has ? (p.costUSD > 0 ? UsageText.usd(p.costUSD) : "$0") : "—")
                    Text(p.secondsPerAudioHour.map(UsageText.speed) ?? "—")
                }
                .font(.system(size: 12, weight: p.provider == s.mostUsed ? .semibold : .regular))
                .foregroundStyle(has ? Color.primary : Color.secondary)
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity)
    }

    private func bottom(_ s: StatsSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(errorLine(s))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                    .help(s.lastError.map { fullError($0) } ?? "")
                Spacer(minLength: 6)
                Button(loc("Reset…", "Сбросить…")) { confirmReset = true }
                    .controlSize(.small)
                    .confirmationDialog(loc("Delete all statistics?", "Удалить всю статистику?"), isPresented: $confirmReset, titleVisibility: .visible) {
                        Button(loc("Delete", "Удалить"), role: .destructive) { stats.reset() }
                        Button(loc("Cancel", "Отмена"), role: .cancel) {}
                    } message: {
                        Text(loc("Balances and transcripts are not affected.", "Балансы и расшифровки не затрагиваются."))
                    }
            }
        }
    }

    private func errorLine(_ s: StatsSummary) -> String {
        var text = loc("Errors: \(s.errors) · Cancelled: \(s.cancelled)", "Ошибок: \(s.errors) · Отменено: \(s.cancelled)")
        if let e = s.lastError {
            let when = UsageText.dayAndTime(e.finishedAt)
            let message = firstLine(e.errorMessage)
            text += loc(" · last \(when) — “\(message)”", " · последняя \(when) — „\(message)“")
        }
        return text
    }

    private func fullError(_ e: JobStatRecord) -> String {
        "\(UsageText.dayAndTime(e.finishedAt)), \(e.provider.displayName): \(e.errorMessage ?? "")"
    }

    private func firstLine(_ m: String?) -> String {
        (m ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
}

private struct Tile: View {
    let value: String
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 21, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 10)
    }
}

