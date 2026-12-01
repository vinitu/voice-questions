import SwiftUI
import VoiceQuestionsAppCore
import VoiceQuestionsCore

// Arrow-navigable interview matching the mockup:
// left — vertical question list (one icon and a short title per row) and a submit
// row; right — question, offered choices as buttons, answer area, and key hints.
// Up/Down select, Space toggles recording (and sends from the submit row), Enter
// accepts a draft, Esc cancels the question, a click on a choice answers it.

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

private enum ListRowID: Hashable {
    case question(String)
    case submit
}

private struct InterviewContentView: View {
    @ObservedObject var model: SessionViewModel
    @FocusState private var editorFocused: Bool
    @State private var scrollMetrics = ListScrollMetrics()

    var body: some View {
        HSplitView {
            questionList
                .frame(minWidth: 250, maxWidth: 320)
            detail
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: left — vertical list: <icon> <short title>, no headings or counters

    private var questionList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.questions, id: \.id) { question in
                        QuestionRow(
                            title: question.title ?? question.prompt,
                            progress: model.progress[question.id] ?? .unanswered,
                            isCurrent: !model.isSubmissionSelected
                                && model.currentQuestion?.id == question.id,
                            isRecording: model.speech?.recordingQuestionID == question.id
                                && (model.speech?.phase.isRecording ?? false))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .id(ListRowID.question(question.id))
                    }
                    SubmissionRow(
                        allAnswered: model.unansweredQuestions.isEmpty,
                        isCurrent: model.isSubmissionSelected)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .id(ListRowID.submit)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // macOS hides its own overlay scroller unless the user turned on "always
            // show scroll bars", so the list draws its own bar: only when the rows do
            // not fit, always visible.
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: ListScrollMetrics.self) { geometry in
                ListScrollMetrics(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    content: geometry.contentSize.height,
                    visible: geometry.containerSize.height)
            } action: { _, metrics in
                scrollMetrics = metrics
            }
            .overlay(alignment: .trailing) { ListScrollBar(metrics: scrollMetrics) }
            .onAppear {
                // A resumed session can start far down the list.
                DispatchQueue.main.async { followSelection(proxy) }
            }
            .onChange(of: model.activeIndex) { _, _ in followSelection(proxy) }
            .onChange(of: model.isSubmissionSelected) { _, _ in followSelection(proxy) }
        }
        .background(.quaternary.opacity(0.35))
    }

    /// Keeps the selected row inside the visible part of the list.
    private func followSelection(_ proxy: ScrollViewProxy) {
        let target: ListRowID? = model.isSubmissionSelected
            ? .submit : model.currentQuestion.map { .question($0.id) }
        guard let target else { return }
        proxy.scrollTo(target)
    }

    // MARK: right — detail pane without numbering

    private var detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.isSubmissionSelected {
                submissionDetail
            } else {
                Text(model.currentQuestion?.prompt ?? "")
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                if let context = model.currentQuestion?.context, !context.isEmpty {
                    Text(context)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let question = model.currentQuestion,
                   let choices = question.choices, !choices.isEmpty {
                    choiceList(question: question, choices: choices)
                }

                answerArea
            }

            hint
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The batch is about to be sent: say what is still unanswered.
    @ViewBuilder
    private var submissionDetail: some View {
        let unanswered = model.unansweredQuestions
        Image(systemName: "paperplane.fill")
            .font(.title2)
            .foregroundStyle(Color.accentColor)
        Text(unanswered.isEmpty
            ? InterviewText.confirmStatus
            : InterviewText.unansweredStatus(unanswered.count))
            .font(.title3.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
        if !unanswered.isEmpty {
            Text(InterviewText.unansweredNote)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(unanswered.prefix(6)), id: \.id) { question in
                    Text("• " + (question.title ?? question.prompt))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if unanswered.count > 6 {
                    Text("и ещё \(unanswered.count - 6)")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Offered choices as a list of buttons. A click takes the choice as the
    /// accepted answer and moves on to the next question.
    private func choiceList(question: Question, choices: [QuestionChoice]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(InterviewText.choicesCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(choices, id: \.id) { choice in
                    let selected = model.choiceIDs[question.id] == choice.id
                    Button {
                        model.selectChoice(choice.id)
                    } label: {
                        Text(choice.label)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .background(
                        selected ? Color.accentColor : Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(
                                selected ? Color.accentColor : Color.secondary.opacity(0.45),
                                lineWidth: 1))
                    .focusable(false)
                    .disabled(model.stage == .sending)
                }
            }
            .frame(maxWidth: 420, alignment: .leading)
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
                KeyCap(InterviewText.escKey)
                Text(InterviewText.finishEditingVerb).font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                if !model.statusText.isEmpty {
                    Text(model.statusText).font(.callout)
                        .foregroundStyle(statusColor).monospacedDigit()
                }
                if !model.spaceVerb.isEmpty {
                    KeyCap(InterviewText.spaceKey)
                    Text(model.spaceVerb).font(.callout)
                        .foregroundStyle(.secondary)
                }
                if !model.enterVerb.isEmpty {
                    KeyCap(InterviewText.enterKey)
                    Text(model.enterVerb).font(.callout)
                        .foregroundStyle(.secondary)
                }
                if !model.cancelVerb.isEmpty {
                    KeyCap(InterviewText.escKey)
                    Text(model.cancelVerb).font(.callout)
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

/// Where the list is scrolled to, as far as the custom scroll bar needs to know.
struct ListScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var content: CGFloat = 0
    var visible: CGFloat = 0
}

/// A thin, non-interactive scroll bar for the question list. It exists only while
/// the rows do not fit the window.
private struct ListScrollBar: View {
    let metrics: ListScrollMetrics

    var body: some View {
        if metrics.visible > 0, metrics.content > metrics.visible + 1 {
            GeometryReader { proxy in
                let track = proxy.size.height
                let thumb = max(28, track * metrics.visible / metrics.content)
                let maxOffset = metrics.content - metrics.visible
                let progress = min(max(metrics.offset / maxOffset, 0), 1)
                Capsule()
                    .fill(Color.secondary.opacity(0.55))
                    .frame(width: 6, height: thumb)
                    .offset(y: (track - thumb) * progress)
                    .padding(.trailing, 3)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A key name in a capsule, as in the hint line.
private struct KeyCap: View {
    let name: String
    init(_ name: String) { self.name = name }

    var body: some View {
        Text(name).font(.callout.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5)))
    }
}

/// `<icon> <short title>`: one of four icons shows the status, nothing else.
private struct QuestionRow: View {
    let title: String
    let progress: QuestionProgress
    let isCurrent: Bool
    let isRecording: Bool

    var body: some View {
        HStack(spacing: 8) {
            statusIcon
                .frame(width: 18)
                .help(statusName)
                .accessibilityLabel(statusName)
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            isCurrent ? Color.accentColor.opacity(0.12) : .clear,
            in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusName: String {
        isRecording ? InterviewText.recordingName : progress.accessibilityName
    }

    @ViewBuilder
    private var statusIcon: some View {
        if isRecording {
            Image(systemName: "mic.fill").foregroundStyle(Color.red)
        } else {
            Image(systemName: progress.symbol)
                .foregroundStyle(progress == .answered ? Color.green : Color.secondary)
        }
    }
}

private struct SubmissionRow: View {
    let allAnswered: Bool
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "paperplane.fill")
                .frame(width: 18)
            Text(InterviewText.submitVerb)
                .fontWeight(allAnswered ? .semibold : .regular)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .background(
            isCurrent ? Color.accentColor.opacity(0.12) : .clear,
            in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
