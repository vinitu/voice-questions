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

/// Decides what the window shows: the interview for a session passed through
/// `--session <uuid>`, or the waiting placeholder when the window opened from
/// the Dock instead of the CLI launch.
struct RootView: View {
    @State private var model: SessionViewModel?

    var body: some View {
        Group {
            if let model {
                InterviewView(model: model)
            } else {
                ContentUnavailableView(
                    "Ожидание вопросов",
                    systemImage: "mic",
                    description: Text("""
                    Окно без сессии. Запустите сессию через CLI:
                    voice-questions run --input questions.json --output answers.json
                    """))
            }
        }
        .onAppear(perform: loadSessionFromLaunchArguments)
    }

    private func loadSessionFromLaunchArguments() {
        guard model == nil else { return }
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--session"),
              index + 1 < arguments.count,
              let id = UUID(uuidString: arguments[index + 1])
        else { return }
        let prepared = SessionViewModel()
        prepared.prepare(sessionID: id)
        model = prepared
    }
}
