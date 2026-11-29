import SwiftUI
import VoiceQuestionsCore

// The space-only interview window: one column, one question at a time. Space
// drives everything (start → stop → accept → advance → submit when done);
// the hint line always renders the current stage and errors.

struct RootView: View {
    @State private var model: SessionViewModel?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let model {
                switch model.phase {
                case .loading:
                    ProgressView("Загрузка сессии…")
                case .failed(let message):
                    ContentUnavailableView(
                        "Сессия не открыта",
                        systemImage: "exclamationmark.triangle",
                        description: Text(message))
                case .finished(let status):
                    ContentUnavailableView(
                        status == .submitted ? "Результат отправлен"
                            : "Отправлено частично",
                        systemImage: "tray.and.arrow.up.fill",
                        description: Text("Окно можно закрыть."))
                case .interviewing:
                    InterviewContentView(model: model)
                }
            } else {
                ProgressView("Ожидание сессии…")
            }
        }
        .onAppear(perform: loadSessionFromLaunchArguments)
        .onDisappear {
            model?.keyboard.remove()
        }
    }

    private func loadSessionFromLaunchArguments() {
        guard model == nil else { return }
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--session"),
              index + 1 < arguments.count,
              let id = UUID(uuidString: arguments[index + 1])
        else {
            // No session: leave no idle instance that could swallow a later
            // launch with ignored arguments.
            NSApp.terminate(nil)
            return
        }
        let prepared = SessionViewModel()
        prepared.prepare(sessionID: id)
        model = prepared
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct InterviewContentView: View {
    @ObservedObject var model: SessionViewModel
    @FocusState private var editorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            promptBlock
            editor
            hintLine
        }
        .padding(20)
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        Text("Вопрос \(model.activeIndex + 1) из \(model.totalCount)")
            .font(.headline)
    }

    private var promptBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.currentQuestion?.prompt ?? "")
                .font(.title3.weight(.semibold))
            if let context = model.currentQuestion?.context, !context.isEmpty {
                Text(context)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let choices = model.currentQuestion?.choices, !choices.isEmpty {
                Text("Варианты: " + choices.map(\.label).joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var editor: some View {
        TextEditor(text: Binding(
            get: { model.currentTranscript },
            set: { model.editDraft($0) }))
        .frame(minHeight: 110, maxHeight: 170)
        .padding(6)
        .scrollContentBackground(.hidden)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .textBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1))
        .overlay(alignment: .topLeading) {
            if model.currentTranscript.isEmpty {
                Text("Ответ появится здесь; щелчок — правка вручную")
                    .font(.callout)
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .focused($editorFocused)
        .onChange(of: model.isEditing) { _, isEditing in
            editorFocused = isEditing
        }
        .onTapGesture {
            model.enterEditing()
        }
    }

    private var hintLine: some View {
        Text(model.hintLine())
            .font(.callout)
            .foregroundStyle(hintColor)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var hintColor: Color {
        if case .commitFailed = model.stage { return .red }
        if case .failed = model.stage { return .red }
        return model.stage == .recording ? .red : .secondary
    }
}

extension InterviewStage {
    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}
