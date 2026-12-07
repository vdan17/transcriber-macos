import SwiftUI
import Core

/// The scenes of the app: the main window and the Settings window (⌘,).
public struct RootScenes: Scene {
    private let queue: JobQueue
    /// Read so that the scene (window title, menu commands) is rebuilt when the language changes.
    @AppStorage(AppLanguage.defaultsKey) private var languageRaw = ""

    @MainActor
    public init(deps: AppDependencies) {
        queue = AppModel.configure(deps)
    }

    public var body: some Scene {
        let language = AppLanguage.from(languageRaw)

        Window(loc("Cheapukvitsa", "Чипуквица", language), id: "main") {
            LocalizedRoot {
                MainView()
                    .environmentObject(queue)
                    .frame(minWidth: 560, minHeight: 480)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 640, height: 580)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button(loc("Open Transcripts Folder", "Открыть папку с расшифровками", language)) { queue.openArchiveFolder() }
            }
        }

        Settings {
            LocalizedRoot {
                SettingsView(deps: queue.deps).tint(Brand.violet)
            }
        }
    }
}
