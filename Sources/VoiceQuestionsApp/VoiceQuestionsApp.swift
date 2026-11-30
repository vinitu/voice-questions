import SwiftUI
import VoiceQuestionsAppCore
import VoiceQuestionsCore

@main
struct VoiceQuestionsApp: App {
    init() {
        speechDebugLog.line("app init; args=\(CommandLine.arguments.joined(separator: " "))")
    }

    var body: some Scene {
        Window("Voice Questions", id: "main") {
            RootView()
        }
        .defaultSize(width: 880, height: 620)
    }
}
