import SwiftUI
import VoiceQuestionsCore

/// The typed interview window: ordered questions, an editable transcript per
/// question, explicit accept/skip, a review screen before submission, and an
/// explicit discard. Speech controls arrive after the prototype gate.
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
            Text("Вопрос \(model.activeIndex + 1) из \(model.questions.count)")
                .font(.headline)
            Spacer()
            ProgressView(value: Double(model.answeredCount + model.skippedCount),
                         total: Double(model.questions.count))
                .frame(width: 180)
            Text("\(model.answeredCount + model.skippedCount)/\(model.questions.count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding()
    }

    private var footer: some View {
        HStack {
            if let message = model.errorMessage {
                Text(message).foregroundStyle(.red).lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            Button("Отказаться от сессии", role: .destructive) {
                presentationConfirmed = true
            }
            .confirmationDialog(
                "Удалить сессию вместе с черновиком?",
                isPresented: $presentationConfirmed) {
                Button("Удалить сессию", role: .destructive) { model.discard() }
                Button("Продолжить отвечать", role: .cancel) {}
            } message: {
                Text("Ждущий агент не получит результат.")
            }
            Button(model.showReview ? "Вернуться к ответам" : "Обзор и отправка") {
                withAnimation { model.showReview.toggle() }
            }
            .keyboardShortcut(.return, modifiers: [.command])
            .buttonStyle(.borderedProminent)
            .disabled(model.phase != .interviewing || model.showReview == false && model.currentQuestion == nil)
        }
        .padding()
    }

    @State private var presentationConfirmed = false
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
            set: { model.activeIndex = $0; model.showReview = false })) {
            ForEach(Array(model.questions.enumerated()), id: \.element.id) { index, question in
                HStack(spacing: 8) {
                    Image(systemName: (model.progress[question.id] ?? .unanswered).symbol)
                        .foregroundStyle(
                            (model.progress[question.id] ?? .unanswered) == .answered
                                ? Color.green : Color.secondary)
                    Text(question.prompt)
                        .lineLimit(2)
                    if index == model.activeIndex { Spacer() }
                }
                .tag(index)
            }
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
                        Text(context).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }

                    if let choices = question.choices, !choices.isEmpty {
                        Text("Варианты:").font(.callout.weight(.medium))
                        FlexibleChoiceRow(choices: choices) { model.editDraft($0.label) }
                    }

                    TextEditor(text: Binding(
                        get: { model.texts[question.id] ?? "" },
                        set: { model.editDraft($0) }))
                    .frame(minHeight: 120, maxHeight: 200)
                    .font(.body.monospaced(false))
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
                        .disabled(text(of: question).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    HStack(spacing: 10) {
                        Button("← Предыдущий") { model.movePrevious() }
                            .disabled(model.activeIndex == 0)
                        Button("Следующий →") { model.moveNext() }
                            .disabled(model.activeIndex >= model.questions.count - 1)
                            .keyboardShortcut(.rightArrow, modifiers: .command)
                    }
                    .padding(.top, 4)
                }
            }
            .padding()
        }
        .onAppear { editorFocused = true }
    }

    private func text(of question: Question) -> String { model.texts[question.id] ?? "" }

    private func stateBadge(_ progress: QuestionProgress) -> some View {
        Label(progress.label, systemImage: progress.symbol)
            .foregroundStyle(progress == .answered ? Color.green : Color.secondary)
            .font(.callout.weight(.medium))
            .padding(.vertical, 2)
    }
}

/// Choice buttons wrap into rows instead of forcing one column.
private struct FlexibleChoiceRow: View {
    let choices: [QuestionChoice]
    let onPick: (QuestionChoice) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(choices, id: \.id) { choice in
                    Button(choice.label) { onPick(choice) }
                        .buttonStyle(.bordered)
                }
            }
        }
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
                    isPresented: $confirmPartial) {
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
        case .answered: return (model.texts[question.id] ?? "").isEmpty ? "—" : model.texts[question.id]!
        case .skipped: return "Пользователь пропустил этот вопрос."
        case .draft: return "Черновик: \(model.texts[question.id] ?? "")"
        case .unanswered: return "Нет черновика."
        }
    }
}
