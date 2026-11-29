import SwiftUI
import VoiceQuestionsCore

// The space-only interview window, matching docs/space-only-interview-mockup.html:
// left — vertical question list with row states («Не отвечен», mic «Запись»,
// «Отвечен», «Пропущен»); right — question, answer area, footer hint with
// the Space verb. Space is the single control; Esc only ends editing.

struct RootView: View {
    @State private var model: SessionViewModel?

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
                        description: Text("Ответы отправлены. Окно закрыто."))
                case .interviewing:
                    InterviewContentView(model: model)
                }
            } else {
                ProgressView("Ожидание сессии…")
            }
        }
        .onAppear {
            speechDebugLog.line("RootView appear")
            loadSessionFromLaunchArguments()
        }
        .onDisappear {
            model?.keyboard.remove()
        }
        .frame(minWidth: 720, minHeight: 480)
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
        HSplitView {
            questionList
                .frame(minWidth: 250, maxWidth: 320)
            detail
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: left — vertical list without headings or counters

    private var questionList: some View {
        List(selection: Binding<Int?>(
            get: { model.activeIndex },
            set: { newValue in
                guard let newValue, model.questions.indices.contains(newValue) else { return }
                model.selectQuestion(newValue)
            })) {
            ForEach(Array(model.questions.enumerated()), id: \.element.id) { index, question in
                QuestionRow(
                    prompt: question.prompt,
                    progress: model.progress[question.id] ?? .unanswered,
                    isRecording: model.speech?.recordingQuestionID == question.id
                        && model.captureActive)
                    .tag(index)
            }
            // Last item: hand the whole batch back to the agent.
            HStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.up")
                    .foregroundStyle(Color.green)
                Text("Отправить всё агенту")
                    .font(.callout.weight(.semibold))
                Spacer()
            }
            .tag(-1)
        }
        .listStyle(.sidebar)
    }

    // MARK: right — detail pane without numbering

    private var detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.currentQuestion?.prompt ?? "")
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)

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

            answerArea

            hint
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture {
            // Clicking the empty answer area after an error enters editing.
            guard model.currentTranscript.isEmpty else { return }
            model.enterEditing()
        }
    }

    private var answerArea: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Ваш ответ")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: Binding(
                get: { model.currentTranscript },
                set: { model.editDraft($0) }))
            .frame(minHeight: 64, maxHeight: 120)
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
                    Text("Распознанный или набранный ответ появится здесь")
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
    }

    private var hint: some View {
        HStack(spacing: 8) {
            if model.isEditing {
                Text(InterviewText.escKey).font(.callout.weight(.semibold))
                Text(InterviewText.finishEditingVerb).font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                if !model.statusText.isEmpty {
                    Text(model.statusText).font(.callout)
                        .foregroundStyle(statusColor).monospacedDigit()
                }
                if !model.spaceVerb.isEmpty {
                    Text(InterviewText.spaceKey).font(.callout.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5)))
                    Text(model.spaceVerb).font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .animation(.none, value: model.stage)
    }

    private var statusColor: Color {
        model.failureHint.isEmpty
            ? (model.stage == .recording ? .red : .secondary)
            : .red
    }
}

private struct QuestionRow: View {
    let prompt: String
    let progress: QuestionProgress
    let isRecording: Bool

    var body: some View {
        HStack(spacing: 8) {
            if isRecording {
                Image(systemName: "mic.fill")
                    .foregroundStyle(Color.red)
            } else {
                let color: Color = progress == .answered ? Color.green
                    : progress == .skipped ? Color.red
                    : Color.secondary
                Image(systemName: progress.symbol)
                    .foregroundStyle(color)
            }
            Text(prompt)
                .lineLimit(2)
            Spacer(minLength: 0)
            Text(rowLabel)
                .font(.caption)
                .foregroundStyle(isRecording ? .red : .secondary)
        }
    }

    private var rowLabel: String {
        if isRecording { return InterviewText.recordingLabel }
        return progress.label
    }
}

private struct HintView: View {
    var body: some View { EmptyView() }
}
