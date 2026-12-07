import SwiftUI
import Core
import AppUI
import AudioPrep
import Providers

@main
struct TranscriberMain: App {
    @NSApplicationDelegateAdaptor(AppUIDelegate.self) private var appDelegate

    var body: some Scene {
        RootScenes(deps: AppDependencies(
            preparer: AVAudioPreparer(),
            providers: [.deepgram: DeepgramProvider(), .assemblyAI: AssemblyAIProvider(), .groq: GroqProvider()],
            format: { TranscriptFormatter.render($0, options: $1) }))
    }
}
