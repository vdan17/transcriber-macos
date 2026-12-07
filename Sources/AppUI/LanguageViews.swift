import SwiftUI
import Core

/// Wraps the root of a scene: re-creates the whole tree when the interface language changes and
/// gives dates and numbers the matching locale.
struct LocalizedRoot<Content: View>: View {
    @AppStorage(AppLanguage.defaultsKey) private var languageRaw = ""
    @ViewBuilder let content: Content

    var body: some View {
        let language = AppLanguage.from(languageRaw)
        content
            .id(language)
            .environment(\.locale, language.locale)
    }
}

/// First-launch sheet: pick the interface language. Shown in both languages at once.
struct LanguageChooserView: View {
    @State private var selection: AppLanguage
    let onContinue: (AppLanguage) -> Void

    init(initial: AppLanguage = .en, onContinue: @escaping (AppLanguage) -> Void) {
        _selection = State(initialValue: initial)
        self.onContinue = onContinue
    }

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 10) {
                ZStack {
                    Circle().fill(Brand.gradient.opacity(0.16)).frame(width: 64, height: 64)
                    Image(systemName: "globe")
                        .font(.system(size: 30, weight: .regular))
                        .foregroundStyle(Brand.gradient)
                }
                VStack(spacing: 3) {
                    Text("Choose a language")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                    Text("Выберите язык")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 10) {
                ForEach(AppLanguage.allCases) { language in
                    LanguageOption(language: language, selected: selection == language) { selection = language }
                }
            }

            Button(loc("Continue", "Продолжить", selection)) { onContinue(selection) }
                .buttonStyle(BrandButtonStyle(large: true))
                .keyboardShortcut(.defaultAction)
        }
        .padding(28)
        .frame(width: 360)
        .background(AppBackground())
        .tint(Brand.violet)
    }
}

private struct LanguageOption: View {
    @Environment(\.colorScheme) private var scheme
    let language: AppLanguage
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(language.displayName)
                    .font(.system(size: 17, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color.secondary.opacity(0.5)))
            }
            .padding(.horizontal, 18)
            .frame(height: 54)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(selected ? Brand.violet.opacity(scheme == .dark ? 0.18 : 0.09)
                          : (scheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.7)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color.primary.opacity(0.10)),
                                  lineWidth: selected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The language picker of Settings → General.
struct LanguageSetting: View {
    @AppStorage(AppLanguage.defaultsKey) private var languageRaw = ""

    var body: some View {
        let selection = Binding<AppLanguage>(
            get: { AppLanguage.from(languageRaw) },
            set: { AppLanguage.choose($0) })
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text(loc("Language", "Язык")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker(loc("Language", "Язык"), selection: selection) {
                    ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }
            Text(loc("Menu bar items switch after restarting the app.", "Пункты меню сменятся после перезапуска программы."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
