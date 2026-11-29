import SwiftUI

@main
struct VoiceQuestionsApp: App {
    var body: some Scene {
        Window("Voice Questions", id: "main") {
            ContentUnavailableView(
                "Ожидание вопросов",
                systemImage: "mic",
                description: Text("Стартовая сборка Voice Questions")
            )
        }
        .defaultSize(width: 720, height: 480)
    }
}
