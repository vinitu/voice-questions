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
            if model.showReview {
                ReviewListView(model: model)
            } else {
                QuestionEditorView(model: model)
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(showingReview ? "Обзор всех вопросов" : "Вопрос \(model.activeIndex + 1) из \(model.questions.count)")
                .font(.headline)
            Spacer()
            deviceControls
            if !showingReview {
                ProgressView(value: Double(model.answeredCount + model.skippedCount),
                             total: Double(max(model.questions.count, 1)))
                    .frame(width: 140)
                Text("\(model.answeredCount + model.skippedCount)/\(model.questions.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding()
    }

    private var showingReview: Bool { model.showReview }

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
            if let message = model.errorMessage {
                Text(message).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            if !showingReview {
                Button("Отказаться от сессии", role: .destructive) {
                    presentationConfirmed = true
                }
                .confirmationDialog(
                    "Удалить сессию вместе с черновиком?",
                    isPresented: Binding(get: { presentationConfirmed },
                                         set: { presentationConfirmed = $0 })) {
                    Button("Удалить сессию", role: .destructive) { model.discard() }
                    Button("Продолжить отвечать", role: .cancel) {}
                } message: {
                    Text("Ждущий агент не получит результат.")
                }
            }
            Button(model.showReview ? "Вернуться к ответам" : "Обзор и отправка") {
                withAnimation { model.showReview.toggle() }
            }
            .keyboardShortcut(.return, modifiers: [.command])
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    @State private var presentationConfirmed = false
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
                    model.showReview = false
                }
            })) {
            ForEach(Array(model.questions.enumerated()), id: \.element.id) { index, question in
                let isRecording = model.speech?.recordingQuestionID == question.id
                HStack(spacing: 8) {
                    if isRecording {
                        Image(systemName: "mic.fill")
                            .foregroundStyle(Color.red)
                            .symbolRenderingMode(.hierarchical)
                    } else {
                        Image(systemName: (model.progress[question.id] ?? .unanswered).symbol)
                            .foregroundStyle(
                                (model.progress[question.id] ?? .unanswered) == .answered
                                    ? Color.green : Color.secondary)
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
        .confirmationDialog(
            "Отправить частично?",
            isPresented: Binding(
                get: { model.pendingSubmitFromList },
                set: { model.pendingSubmitFromList = $0 })) {
            Button("Отправить \(model.outstandingCount) вопрос(ов) как unanswered") {
                model.submit()
            }
            Button("Вернуться к ответам", role: .cancel) {}
        } message: {
            Text("Статус результата будет partial.")
        }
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
                    .focused($editorFocused)
                    .disabled(progress == .answered || progress == .skipped)

                    HStack(spacing: 10) {
                        if progress == .answered || progress == .skipped {
                            Button("Переписать") { model.reopenCurrent() }
                        }
                        Button("Пропустить") { model.skipCurrent() }
                            .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
                        Button(progress == .answered ? "Ответ принят" : "Принять и далее") {
                            model.acceptCurrent()
                        }
                        .keyboardShortcut(.return, modifiers: [.command])
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            (model.texts[question.id] ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    HStack(spacing: 10) {
                        Button("↑ Предыдущий") { model.navigate(.up) }
                            .disabled(model.activeIndex == 0)
                            .keyboardShortcut(.upArrow, modifiers: .command)
                        Button("↓ Следующий") { model.navigate(.down) }
                            .disabled(model.activeIndex >= model.questions.count - 1)
                            .keyboardShortcut(.downArrow, modifiers: .command)
                    }
                    .padding(.top, 4)
                }
            }
            .padding()
        }
        .onAppear { editorFocused = true }
    }

    @ViewBuilder
    private func speechControls(question: Question, progress: QuestionProgress) -> some View {
        if let speech = model.speech {
            let answered = progress == .answered || progress == .skipped
            HStack(spacing: 10) {
                phaseButton(question: question, progress: progress)
                statusLabel(phase: speech.phase)
                overflowMenu(question: question, progress: progress)
            }
            if case .failed(let reason) = speech.phase {
                Text(reason).font(.callout).foregroundStyle(.red)
            }
            if answered {
                Text("Ответ принят: новая запись не заменит его, пока снова не нажмёшь «Переписать».")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func phaseButton(
        question: Question, progress: QuestionProgress
    ) -> some View {
        if let speech = model.speech {
            switch speech.phase {
            case .recording:
                Button {
                    model.stopVoiceRecording()
                } label: {
                    Label("Стоп", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            case .transcribing:
                ProgressView()
                    .controlSize(.small)
            default:
                // Voice starts with held Space; the button row carries no
                // «Записать» primary. Mouse users: the ⋯ menu has Перезаписать.
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func statusLabel(phase: SpeechPhase) -> some View {
        switch phase {
        case .idle:
            HStack(spacing: 6) {
                Image(systemName: "space")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().strokeBorder(Color.secondary.opacity(0.4)))
                Text("удерживай — запись · ↑↓ — вопросы")
                    .font(.callout).foregroundStyle(.secondary)
            }
        case .recording(let elapsed):
            VStack(alignment: .leading, spacing: 2) {
                Text("Запись… \(elapsed) c").font(.callout)
                    .foregroundStyle(.red).monospacedDigit()
                if let speech = model.speech, !speech.liveVolatile.isEmpty {
                    Text(speech.liveVolatile).font(.callout).italic()
                        .foregroundStyle(.secondary).lineLimit(3)
                }
            }
        case .transcribing:
            Text("Распознаём…").font(.callout).foregroundStyle(.secondary)
        case .done(let engine):
            Text("Готово (\(engine)): проверь текст и прими.").font(.callout)
                .foregroundStyle(.green)
        case .failed:
            Text("").font(.callout)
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
            Divider()
            Button("Пропустить вопрос") { model.skipCurrent() }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.button)
        .fixedSize()
    }

    private func stateBadge(_ progress: QuestionProgress) -> some View {
        Label(progress.label, systemImage: progress.symbol)
            .foregroundStyle(progress == .answered ? Color.green : Color.secondary)
            .font(.callout.weight(.medium))
            .padding(.vertical, 2)
    }
}

/// The final review before submission: every question, its state and text.
private struct ReviewListView: View {
    @ObservedObject var model: SessionViewModel
    @State private var confirmPartial = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                summary
                ForEach(model.questions, id: \.id) { question in
                    let progress = model.progress[question.id] ?? .unanswered
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: progress.symbol)
                            .foregroundStyle(progress == .answered ? Color.green : Color.secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(question.prompt).font(.body.weight(.medium))
                            Text(answerPreview(question, progress))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(progress.label).foregroundStyle(.secondary).font(.caption)
                    }
                    .padding(.vertical, 4)
                }
                if model.exportStatus == .partial {
                    Text("Вопросов без ответа: \(model.outstandingCount). "
                        + "Отправка пометит их как unanswered в результате.")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Отправить результат") {
                    if model.exportStatus == .partial { confirmPartial = true } else { model.submit() }
                }
                .buttonStyle(.borderedProminent)
                .confirmationDialog(
                    "Отправить частично?",
                    isPresented: Binding(get: { confirmPartial }, set: { confirmPartial = $0 })) {
                    Button("Отправить \(model.outstandingCount) вопрос(ов) как unanswered") {
                        model.submit()
                    }
                    Button("Вернуться к ответам", role: .cancel) {}
                } message: {
                    Text("Статус результата будет partial.")
                }
            }
            .padding()
        }
    }

    private var summary: some View {
        Text("Принято: \(model.answeredCount), пропущено: \(model.skippedCount), "
            + "без ответа: \(model.outstandingCount)")
            .font(.headline)
    }

    private func answerPreview(_ question: Question, _ progress: QuestionProgress) -> String {
        switch progress {
        case .answered: return (model.texts[question.id] ?? "").isEmpty
            ? "—" : model.texts[question.id]!
        case .skipped: return "Пользователь пропустил этот вопрос."
        case .draft: return "Черновик: \(model.texts[question.id] ?? "")"
        case .unanswered: return "Нет черновика."
        }
    }
}
