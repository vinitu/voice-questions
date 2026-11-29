import SwiftUI
import VoiceQuestionsCore

/// The typed and voice interview window: ordered questions, an editable
/// transcript per question, device selection with a level meter, one primary
/// action per phase, a review screen before submission, and an explicit
/// discard.
struct InterviewView: View {
    @ObservedObject var model: SessionViewModel

    var body: some View {
        switch model.phase {
        case .loading:
            ProgressView("Загрузка сессии…")
        case .busy(let pid):
            ContentUnavailableView(
                "Сессия занята",
                systemImage: "lock",
                description: Text("Эта сессия уже открыта в другом процессе (pid \(pid))."))
        case .finished(let status):
            ContentUnavailableView(
                status == .submitted ? "Результат отправлен" : "Результат отправлен частично",
                systemImage: "tray.and.arrow.up.fill",
                description: Text("Спасибо, сессия закрыта."))
        case .failed(let message):
            ContentUnavailableView(
                "Ошибка сессии", systemImage: "exclamationmark.triangle", description: Text(message))
        case .interviewing:
            InterviewContentView(model: model)
                .onAppear {
                    // A CLI-launched window must take focus without a click.
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
    }
}

private struct InterviewContentView: View {
    @ObservedObject var model: SessionViewModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            QuestionEditorView(model: model)
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Вопрос \(model.activeIndex + 1) из \(model.questions.count)")
                .font(.headline)
            Spacer()
            deviceControls
            ProgressView(value: Double(model.answeredCount + model.skippedCount),
                         total: Double(max(model.questions.count, 1)))
                .frame(width: 140)
            Text("\(model.answeredCount + model.skippedCount)/\(model.questions.count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding()
    }

    private var deviceControls: some View {
        Group {
            if let speech = model.speech {
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill")
                        .foregroundStyle(speech.phase.isBusy ? Color.red : Color.secondary)
                    MeterBar(level: speech.meterLevel)
                        .frame(width: 54, height: 6)
                    Picker("Микрофон", selection: Binding(
                        get: { speech.selectedDeviceUID ?? "" },
                        set: { speech.select(deviceUID: $0) })) {
                        ForEach(speech.devices) { device in
                            Text(device.isDefault ? "\(device.name) · системный" : device.name)
                                .tag(device.uid)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 230)
                    .disabled(speech.phase.isBusy)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Отказаться от сессии", role: .destructive) {
                model.discard()
            }
        }
        .padding()
    }
}

/// Live input level, kept tiny so it fits the toolbar.
struct MeterBar: View {
    let level: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().foregroundStyle(.quaternary)
                Capsule()
                    .foregroundStyle(level > 0.92 ? Color.orange : Color.green)
                    .frame(width: max(4, geometry.size.width * level))
            }
        }
    }
}

private struct QuestionEditorView: View {
    @ObservedObject var model: SessionViewModel
    @FocusState private var editorFocused: Bool

    var body: some View {
        HSplitView {
            questionList
                .frame(minWidth: 260, maxWidth: 340)
            editor
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var questionList: some View {
        List(selection: Binding(
            get: { model.activeIndex },
            set: { newValue in
                if newValue == -1 {
                    model.requestSubmitFromList()
                } else {
                    model.activeIndex = newValue
                }
            })) {
            ForEach(Array(model.questions.enumerated()), id: \.element.id) { index, question in
                let progress = model.progress[question.id] ?? .unanswered
                let isRecording = model.speech?.recordingQuestionID == question.id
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
                    Text(question.prompt)
                        .lineLimit(2)
                }
                .tag(index)
            }
            // The tail of the list: hand the batch back to the agent.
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

    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let question = model.currentQuestion {
                    let progress = model.progress[question.id] ?? .unanswered

                    stateBadge(progress)
                    Text(question.prompt)
                        .font(.title3.weight(.semibold))
                    if let context = question.context, !context.isEmpty {
                        Text(context).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let choices = question.choices, !choices.isEmpty {
                        Text("Варианты:").font(.callout.weight(.medium))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(choices, id: \.id) { choice in
                                    Button(choice.label) { model.editDraft(choice.label) }
                                        .buttonStyle(.bordered)
                                }
                            }
                        }
                    }

                    speechControls(question: question, progress: progress)

                    TextEditor(text: Binding(
                        get: { model.texts[question.id] ?? "" },
                        set: { model.editDraft($0) }))
                    .frame(minHeight: 120, maxHeight: 200)
                    .padding(6)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1))
                    .overlay(alignment: .topLeading) {
                        if (model.texts[question.id] ?? "").isEmpty {
                            Text("Распознанный или набранный ответ появится здесь")
                                .font(.callout)
                                .foregroundStyle(Color.secondary.opacity(0.6))
                                .padding(10)
                                .allowsHitTesting(false)
                        }
                    }
                    .focused($editorFocused)
                    .disabled(progress == .answered || progress == .skipped)


                }
            }
            .padding()
        }
        .onAppear { editorFocused = true }
    }

    @ViewBuilder
    private func speechControls(question: Question, progress: QuestionProgress) -> some View {
        if let speech = model.speech {
            HStack(spacing: 10) {
                overflowMenu(question: question, progress: progress)
            }
        }
    }

    private func overflowMenu(
        question: Question, progress: QuestionProgress
    ) -> some View {
        Menu {
            Button("Воспроизвести запись") { model.playRecording(questionID: question.id) }
                .disabled(model.audioFileURL(for: question.id) == nil)
            Button("Перезаписать") {
                if progress == .answered { model.reopenCurrent() }
                model.prepareVoiceRecording(questionID: question.id)
            }
            Button("Переписать текст") { model.reopenCurrent() }
                .disabled(progress != .answered && progress != .skipped)
            Divider()
            Button("Пропустить вопрос") { model.skipCurrent() }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.button)
        .fixedSize()
    }

    private func stateBadge(_ progress: QuestionProgress) -> some View {
        let color: Color = progress == .answered ? Color.green
            : progress == .skipped ? Color.red
            : Color.secondary
        return Image(systemName: progress.symbol)
            .foregroundStyle(color)
            .font(.callout.weight(.medium))
            .padding(.vertical, 2)
    }
}