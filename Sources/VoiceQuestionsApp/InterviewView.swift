import SwiftUI
import VoiceQuestionsAppCore
import VoiceQuestionsCore

// Arrow-navigable interview matching the mockup:
// left — vertical question list with row states and a submit row; right —
// question, answer area, and Space/Enter hints. Up/Down select, Space toggles
// recording, Enter accepts a draft or submits from the selected ready row.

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
            model?.closeWithoutSubmitting()
            if InterviewScriptingRegistry.shared.model === model {
                InterviewScriptingRegistry.shared.model = nil
            }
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
        InterviewScriptingRegistry.shared.model = prepared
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
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.questions, id: \.id) { question in
                    QuestionRow(
                        prompt: question.prompt,
                        progress: model.progress[question.id] ?? .unanswered,
                        isCurrent: !model.isSubmissionSelected
                            && model.currentQuestion?.id == question.id,
                        isRecording: model.speech?.recordingQuestionID == question.id
                            && (model.speech?.phase.isRecording ?? false))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                SubmissionRow(isReady: model.allAccepted, isCurrent: model.isSubmissionSelected)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.quaternary.opacity(0.35))
    }

    // MARK: right — detail pane without numbering

    private var detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.isSubmissionSelected {
                Image(systemName: "paperplane.fill")
                    .font(.title2)
                    .foregroundStyle(model.allAccepted ? Color.accentColor : Color.secondary)
                Text(model.allAccepted ? InterviewText.confirmStatus : InterviewText.incompleteStatus)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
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
            }

            hint
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
            .disabled(model.speech?.phase.isBusy ?? false)
            .onChange(of: model.isEditing) { _, isEditing in
                editorFocused = isEditing
            }
            .onChange(of: editorFocused) { _, isFocused in
                if isFocused && !model.isEditing {
                    model.enterEditing()
                }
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
                if !model.enterVerb.isEmpty {
                    Text(InterviewText.enterKey).font(.callout.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5)))
                    Text(model.enterVerb).font(.callout)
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
    let isCurrent: Bool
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
        .padding(.horizontal, 8)
        .background(
            isCurrent ? Color.accentColor.opacity(0.12) : .clear,
            in: RoundedRectangle(cornerRadius: 8))
    }

    private var rowLabel: String {
        if isRecording { return InterviewText.recordingLabel }
        return progress.label
    }
}

private struct SubmissionRow: View {
    let isReady: Bool
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "paperplane.fill")
            Text(InterviewText.submitVerb)
                .fontWeight(isReady ? .semibold : .regular)
            Spacer(minLength: 0)
        }
        .foregroundStyle(isReady ? Color.accentColor : Color.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .background(
            isCurrent ? Color.accentColor.opacity(0.12) : .clear,
            in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private struct HintView: View {
    var body: some View { EmptyView() }
}
