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
                SessionPickerView()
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

/// The placeholder window without `--session`: lists persistent sessions so a
/// draft can be resumed straight from the GUI.
struct SessionPickerView: View {
    @State private var rows: [SessionStore.SessionSummary] = []
    @State private var model: SessionViewModel?
    @State private var loaded = false

    var body: some View {
        Group {
            if let model {
                InterviewView(model: model)
            } else {
                picker
            }
        }
        .onAppear {
            NSApp.activate(ignoringOtherApps: true)
            refresh()
        }
    }

    private var picker: some View {
        VStack(spacing: 18) {
            ContentUnavailableView(
                loaded && rows.isEmpty ? "Ожидание вопросов"
                    : "Выберите сессию",
                systemImage: "mic",
                description: Text(loaded && rows.isEmpty
                    ? "Нет сохранённых сессий. Запустите через CLI:\nvoice-questions run --input questions.json --output answers.json"
                    : "Черновики сохраняются; выберите сессию, чтобы продолжить."))
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(rows, id: \.id) { row in
                        Button {
                            attach(id: row.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: row.state == .complete
                                        ? "checkmark.seal.fill" : "pencil.and.list.clipboard")
                                    .foregroundStyle(row.state == .complete
                                        ? Color.green : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.prettyState).font(.callout.weight(.medium))
                                    Text(row.id.uuidString).font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Text(row.prettyCounts).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 24)
            }
            .frame(maxHeight: 320)
        }
        .frame(maxWidth: 560, maxHeight: .infinity)
        .padding()
    }

    private func refresh() {
        let store = SessionStore()
        rows = (try? store.listSummaries()) ?? []
        loaded = true
    }

    private func attach(id: UUID) {
        let prepared = SessionViewModel()
        prepared.prepare(sessionID: id)
        model = prepared
    }
}

extension SessionStore.SessionSummary {
    var prettyState: String {
        switch state {
        case .waiting: return "Ожидает продолжения"
        case .drafting: return "Сессия открыта в приложении"
        case .complete: return "Завершена: \(resultStatus?.rawValue ?? "submitted")"
        }
    }

    var prettyCounts: String {
        "отвечено \(answered) · пропущено \(skipped) · черновиков \(drafts)"
    }
}
