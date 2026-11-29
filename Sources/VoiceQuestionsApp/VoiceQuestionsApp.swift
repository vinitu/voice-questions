import SwiftUI
import VoiceQuestionsCore

@main
struct VoiceQuestionsApp: App {
    var body: some Scene {
        Window("Voice Questions", id: "main") {
            RootView()
        }
        .defaultSize(width: 880, height: 620)
    }
}
