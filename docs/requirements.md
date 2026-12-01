# Voice Questions Requirements

## Scope

A local agent prepares questions in Russian and launches Voice Questions on the same Mac. The user records or types answers, reviews them, and submits the batch. The original agent reads the reviewed answers and continues its task. The first supported agents are Claude Code and Codex.

Use Swift, Swift Package Manager, SwiftUI, and AVFoundation. Start with Apple Speech `SpeechAnalyzer` and `DictationTranscriber` for `ru-RU`. If the prototype needs a fallback, test `SFSpeechRecognizer` with on-device recognition required. Prepare any required language assets before going offline. Keep typed answers available if offline speech cannot run. The starter targets macOS 26 or later. Verify the exact API and supported macOS versions on the target Macs during the prototype. Keep the app buildable locally with ad hoc signing, a stable bundle identifier and no Apple developer account.

## Interview Window

- Show one native interview window. Put a read-only, ordered question list on the left and the selected question, context, choices and answer on the right. Do not show a list heading, question count, question number, mouse-selection controls, or a separate review screen. Allow Up/Down keyboard selection across the question rows and the final submit row.
- Show four row statuses: `Не отвечен`, a microphone icon with `Запись` only during live capture, `Отвечен`, and `Пропущен` for a restored legacy entry. A pending transcript or unaccepted draft remains `Не отвечен`.
- Use Up/Down to select a question or the final `Отправить все ответы агенту` row. Use Space only to start capture or stop and transcribe it; Space never accepts an answer or submits the batch. Use Enter to accept the selected visible nonempty transcript without changing the selection. Enter on the submit row sends only after every question is accepted. Ignore Space/Enter key repeat and key-up; allow normal Up/Down list repeat. In a deliberately focused editor, Space, arrows and Enter retain their text behavior; Escape leaves editing.
- Use the macOS default microphone. Keep typing available by clicking the answer area. Autosave drafts. Bind capture and transcription to the question and recording that started them; a late result must not replace an accepted answer. A failed or silent recording stays on the current question and allows retry or typing.
- Closing or quitting before submission leaves a resumable draft and writes no final answer file. Close the window after a successful submission. Keep protocol compatibility for reading old partial results; the current interview creates only complete submitted results.
- Ship a signed AppleScript dictionary for local debugging. Expose the active session and selection state plus commands for Up/Down navigation, toggling capture, entering an unaccepted draft, accepting it, and gated submission. AppleScript commands must call the same interview model and must not bypass review, capture, validation, single-writer, or complete-batch rules.

## Agent Exchange

Implement `voice-questions run --input /path/to/questions.json --output /path/to/answers.json`, `voice-questions resume <session-id>` and `voice-questions status <session-id>`. The launcher validates input and opens the app with the prepared session. It waits for a committed submission. The app and persistent session continue independently when the invoking agent interrupts its wait. `resume` uses the original output destination and reopens an unfinished session when no live app holds it.

- In version 1, input is UTF-8 JSON with `schema_version`, UUID `session_id`, `locale` (`ru-RU`) and an ordered `questions` array. Each question has a unique, nonempty `id`, a nonempty `prompt`, optional `context`, optional display `choices` with stable IDs and labels, and optional opaque `source_ref`. Define and test input limits before opening the app. Reject unsupported versions, malformed input and duplicate IDs.
- Output has `schema_version`, matching `session_id`, `status` (`submitted` or `partial`) and ordered `items`. Each item contains the source `question`, `answer_state` (`answered`, `skipped` or `unanswered`), and `answer_text` (the accepted text for `answered`, `null` otherwise). An item can also carry typed or voice input metadata. Preserve source question fields and order. `submitted` includes a decision to answer or skip each question. `partial` includes at least one unanswered or still-draft question. Export a draft question as `unanswered` unless the user already accepted an answer for it.
- Write the final result atomically after user submission. Reject a stale or mismatched result. A repeat launch for a live session must not create a second writer. Cancellation, invalid input, failed writes and timed-out waits must have distinguishable outcomes. Document the exact CLI behavior and recoverability with the implementation.
- In Claude Code and Codex, verify the original task can retrieve the complete ordered result after interrupting the wait. After the direct CLI and the pilot pass, add one shared skill at `skills/voice-questions/SKILL.md`. Document discovery under `.agents/skills/` for Codex and `.claude/skills/` for Claude Code. The skill prepares questions on explicit request, invokes the CLI, retains the session ID and passes the reviewed result to the same task.

See [example input](../Examples/questions.json) and [example result](../Examples/result.json).

## Storage and Recovery

- Store sessions in user-only directories outside repositories and synced folders. Save drafts atomically and separately from the final output. Keep user content, audio and device identifiers out of logs and review inputs.
- Record only while the user has started capture. Stop cleanly after a user stop, device removal or app quit. Keep accepted answers on permission errors, silent audio and transcription failures. Offer typing, retry and skip when capture fails.
- Keep local audio while it is needed for playback or draft recovery. Remove it on submit or discard. Return reviewed text and question data to the agent. The agent validates the session, IDs and current source state before acting. Replaying a result should have no repeated side effect.
- Keep the first version local. Reading questions aloud, remote agent support and installer distribution are follow-up work.

## Acceptance

1. Build from a clean checkout with `make check`. It covers shared JSON and storage validation, the interview state machine and keyboard policy, CLI integration, timeout and cancel recovery, reopening a closed draft, and the signed app bundle.
2. Run the signed app with a synthetic two-question batch. Without clicking, use Up/Down to select rows, Space to start and stop each recording, and Enter to accept each transcript. Select the final row and verify no output exists before Enter; the result must preserve source fields, IDs and order. Exercise the AppleScript dictionary and commands against a separate synthetic session.
3. Test microphone permission, denial, device loss, silence, consecutive recordings, transcript correction, closing with a saved draft, resuming, and a second session while one interview is active. Verify the four row statuses and that the microphone appears only during active capture.
4. Measure 10 synthetic or consented Russian answers up to 30 seconds each while offline with required assets ready. Aim for a median of 5 seconds or less between stop and transcript and for at least 8 of 10 answers to need no meaningful correction. Keep any real audio and transcripts outside the checkout.
5. Run a supervised end-to-end pilot before shipping the skill. Then test skill discovery, a fully accepted batch and interrupted-wait recovery in both supported agents.

## Apple References

- [SwiftUI](https://developer.apple.com/documentation/swiftui)
- [AVFoundation capture devices](https://developer.apple.com/documentation/avfoundation/avcapturedevice)
- [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber)
- [Microphone authorization](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos)
- [Local code identity](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)
