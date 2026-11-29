# Voice Questions Requirements

## Scope

A local agent prepares questions in Russian and launches Voice Questions on the same Mac. The user records or types answers, reviews them, and submits the batch. The original agent reads the reviewed answers and continues its task. The first supported agents are Claude Code and Codex.

Use Swift, Swift Package Manager, SwiftUI, and AVFoundation. Start with Apple Speech `SpeechAnalyzer` and `DictationTranscriber` for `ru-RU`. If the prototype needs a fallback, test `SFSpeechRecognizer` with on-device recognition required. Prepare any required language assets before going offline. Keep typed answers available if offline speech cannot run. The starter targets macOS 26 or later. Verify the exact API and supported macOS versions on the target Macs during the prototype. Keep the app buildable locally with ad hoc signing, a stable bundle identifier and no Apple developer account.

## Interview Window

- Show the ordered list of questions and a progress count. Show the current prompt, any supplied context and choices, and an editable transcript. Mark an accepted answer with a green check and `Отвечено`. Distinguish draft, skipped and unanswered states by text.
- Use one primary action for each phase, from `Записать` to `Стоп` to accepting the edited answer and moving to the next question. Put input selection in the toolbar. Show the system default, named input devices and an input meter. Keep the selection when the device is still available. Use an overflow menu for playback, re-recording and skipping.
- Begin capture on user action and show recording status and elapsed time. Bind capture and transcription to the question and recording that started them, even when the selection changes or a previous request completes late. A new recording must not replace an accepted answer until the new text is accepted.
- Autosave drafts. Support a final review of all questions, an explicit partial submit and resume after the app or launcher quits. Close the session window after successful submission. Closing or cancelling before submission leaves a resumable draft and produces no final answer file. Provide an explicit discard action.

## Agent Exchange

Implement `voice-questions run --input /path/to/questions.json --output /path/to/answers.json`, `voice-questions resume <session-id>` and `voice-questions status <session-id>`. The launcher validates input and opens the app with the prepared session. It waits for a committed submission. The app and persistent session continue independently when the invoking agent interrupts its wait. On resuming, the agent can find and wait for that same session and its original output destination.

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

1. Build the app from a clean checkout with `make check`. Launch the signed bundle. Verify microphone permissions on the same build and again after rebuilding. Record any re-prompt and the supported macOS and hardware combinations.
2. Pass a synthetic batch of 30 questions through the normal CLI-to-app path. Select a device, check audio levels, navigate by keyboard, record, edit, accept, skip and explicitly submit a partial batch. Verify each returned question and accepted answer against the source and on-screen review.
3. Test denial, microphone disconnection, silent input, re-recording, fast selection changes, a late transcript, cancelled drafts, quit and resume, repeated launches and isolation between sessions. Verify timeout recovery and reject version, session ID and question ID mismatches.
4. Measure 10 natural Russian answers up to 30 seconds each while offline with the required assets ready. Aim for a median of 5 seconds or less between stop and transcript and for at least 8 of 10 answers to need no meaningful correction. Log names, dates and negations separately in the test notes. Check that the submitted text is the reviewed text.
5. Run a supervised end-to-end pilot before shipping the skill. Then test skill discovery, an accepted answer, a skipped question and interrupted wait recovery in both supported agents.

## Apple References

- [SwiftUI](https://developer.apple.com/documentation/swiftui)
- [AVFoundation capture devices](https://developer.apple.com/documentation/avfoundation/avcapturedevice)
- [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber)
- [Microphone authorization](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos)
- [Local code identity](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)
