# Task: One-window interview with Space

> **Current behaviour.** This plan is the original design. Where it differs, [README.md](../README.md) and [requirements.md](requirements.md) win: Up/Down select any row, Space starts and stops recording (a recognised answer is accepted on its own and the next row is selected; Space on an answered question records again; Space on the final row sends the batch), typing starts an answer without a click and Enter accepts it, Esc cancels a question, rows show one icon and a short title with no text status, offered choices are buttons that answer with a click, and a batch with unanswered questions can be sent and is exported as `partial`.

## Plan

Open the [interactive mockup](space-only-interview-mockup.html) in a browser. Use Space or the demo button below the window to step through a synthetic session. The demo button is outside the app design.

### Goal and scope

Open one interview window from the agent. Show one question at a time in input order. Use Space to record, stop, accept each answer and, once all questions are answered, send the batch. Put the final confirmation in the same window. Keep the version 1 JSON exchange, the current speech engines, the signed app bundle, and draft recovery.

Use the behavior below as the target for the interview UI. Update the existing UI requirements when implementing this change. Completed results and drafts made by older builds must still load.

### Original baseline

- [App and session picker](../Sources/VoiceQuestionsApp/VoiceQuestionsApp.swift). There is already one SwiftUI `Window` scene. A launch without `--session` shows a clickable session picker in it.
- [Interview view](../Sources/VoiceQuestionsApp/InterviewView.swift). It shows a clickable sidebar, a submit row, a microphone picker and meter, choice buttons, an overflow menu, a destructive discard button, and a text editor that claims focus on appear. The separate review screen was already removed in `f114cfe`.
- [Keyboard router](../Sources/VoiceQuestionsAppCore/Keyboard.swift) and [session model](../Sources/VoiceQuestionsAppCore/SessionViewModel.swift). These files moved to `VoiceQuestionsAppCore` after the baseline commit. Space toggles recording only outside an `NSTextView`. Arrow navigation can accept drafts, Escape skips, and Command-Return and the sidebar row can submit a partial batch. A recognized draft is updated in memory without an autosave at that point. The checkout also had a local change in `Keyboard.swift` adding diagnostics. Read the current diff before editing and incorporate any relevant concurrent work.
- [Speech capture](../Sources/VoiceQuestionsAppCore/SpeechCapture.swift). This file moved to `VoiceQuestionsAppCore` after the baseline commit. The controller reuses a capture session and binds completion to the recording run. Startup is asynchronous but already reports the recording phase before a run exists, so a rapid second press can be lost. Some debug output includes recognized text. The speech engine and the reuse of the capture session are important for consecutive answers.
- [CLI](../Sources/VoiceQuestionsCLI/main.swift) and [session store](../Sources/VoiceQuestionsCore/SessionStore.swift). `run` opens the app and waits. `resume` currently only waits or exports a committed result. Removing the GUI session picker requires a reliable CLI path to reopen a closed draft.
- [Requirements](requirements.md), [README](../README.md), [acceptance checklist](acceptance-checklist.md), and [pilot protocol](pilot-protocol.md). These still describe controls or paths that the new flow removes.

Inspected with `git status -sb`, `git log`, `git diff -- Sources/VoiceQuestionsApp/Keyboard.swift`, and source reads. The baseline commit was `f114cfe`. This plan is based on static inspection.

### Window contents

- Keep a vertical, read-only question list on the left and the active question on the right. Highlight the current row. The list starts at the first question, without a heading or a progress count. The detail pane starts with the question itself, without a question number or count. Show optional context and choice labels as plain text, the current transcript if present, and one short Space hint. Use the hint area for recording, transcription, and errors, including a missing microphone or denied permission.
- Use four list statuses: `Не отвечен`, a microphone icon for active recording, `Отвечен`, and `Пропущен`. Show the microphone on the question being recorded and only while capture is active. An unaccepted transcript or a pending recognition uses `Не отвечен`. A restored skipped entry remains `Пропущен`, stays out of the active question sequence, and counts as a completed decision when submitting.
- Remove question selection controls, clickable submit buttons, microphone picker and meter, choice buttons, overflow menu, playback, skip and discard controls, and alternate interview shortcuts. Use the macOS default input for each new recording. Keep the native window close and quit behavior.
- Keep a final `Отправить все ответы агенту` row after the question list. It is visible throughout the interview, subdued until every answer is accepted, and highlighted in the final state. The same window shows `Все ответы готовы`; one more Space submits the complete batch.
- Optional correction and typed fallback use the same answer area. It starts unfocused. Click the transcript or the empty answer area after a capture error to enter editing. While editing, Space types a space and Escape ends editing, restores interview focus, and neither accepts nor skips the question. Show one short editing hint while the editor is active. This keeps the ordinary voice path entirely on Space.

### Space behavior

The intended sequence for every spoken answer is **Space to start, Space to stop, Space to accept and advance**. After accepting the last answer, press **Space once more** to send. Acceptance and submission are separate actions.

| Current state | One new Space press | What the user sees |
| --- | --- | --- |
| Question has no draft | Start recording for this question | `Запуск микрофона…`, then `Запись · Пробел — остановить` |
| Microphone is starting | Request stop for the same attempt as soon as it becomes active | Remain on this question |
| Recording | Stop this recording and begin transcription | `Распознаём…` |
| Transcribing | Leave the current work in progress | Same question, with the recognition hint |
| Nonempty transcript or restored draft, outside editing | Save as accepted, then go to the first remaining question in input order | Next question, or the final confirmation if all are answered |
| Silent input or capture failure | Retry the same question | Inline error and `Пробел — повторить`; typed fallback remains available |
| All questions accepted | Commit one complete batch | `Отправляем…`, then close the window when the commit succeeds |
| Commit in progress | Leave the current work in progress | One submission in progress |
| Commit failed | Retry the commit | Same confirmation with an inline error |

Use one action per physical press. Route unmodified Space on key-down and ignore auto-repeat. Key-up must never trigger another action. A press during transcription cannot accept the transcript that arrives later. A held Space that accepted the last answer cannot send the batch. Only handle interview Space in the active main interview window. Space in an intentionally focused text editor remains ordinary text input.

### Steps

1. **Make the view model the only entry point for Space.** Add one handler that maps the current state to the table above. Route the keyboard to it once. Remove the arrow, Escape-to-skip, Command-Return and sidebar submission callbacks. Keep Escape scoped to leaving text editing. Attach and remove the local event monitor with the interview window. Avoid automatic editor focus at startup, after recovering a draft, and after advancing.
2. **Advance only after acceptance and autosave.** On open or resume, select the first unanswered or draft question. Restore a draft as ready to accept. Preserve a restored skipped entry as a completed decision and leave already accepted answers intact. When transcription produces nonempty text for the current recording, save it as a draft immediately, before waiting for the next Space. Save acceptance before selecting the next question. Editing an accepted answer returns it to draft status so it must be accepted again. Show a save error in the same window and keep the current question if saving fails.
3. **Keep capture transitions tied to one attempt.** In `SpeechCapture.swift`, distinguish startup from a live recording. Queue a stop against the current attempt if Space is pressed during startup, including while permission is pending. Clear it on denial or cancellation. Bind all completion and error callbacks to the active question ID and recording ID, and ignore stale callbacks after retry or close. On close or quit, cancel pending startup and stop capture without accepting a transcript or committing a result. Observe speech state in the view so status changes render immediately. Remove logs that contain transcript text; keep checks and review inputs synthetic.
4. **Repair the resume path before removing the picker.** In the existing CLI `resume` path, relaunch an unfinished session if no app holds it, then wait on the original output path. If the app still holds it, wait for that same session. For a committed result, use the existing export path. Preserve the draft if reopening fails. Keep existing CLI commands, timeout and cancellation semantics, and second-writer protection. Coordinate with an existing CLI waiter using the session wait lock. Reuse LaunchServices and confirm actual attachment for the requested session, including when its stored state is already `drafting` with a dead holder. A request for a different session while a live interview is open must fail clearly without opening a second window or switching the current interview.
5. **Render the single window.** Match the list and detail pane in the mockup from `InterviewView.swift`. Remove session browsing from `VoiceQuestionsApp.swift`. Launch without a session ID should leave no idle app instance that can intercept a later CLI launch. Keep one `Window` scene. Verify that closing an unfinished interview clears or makes its app lock reclaimable and leaves its draft.
6. **Gate submission on all questions.** The only window action that commits is Space in the final confirmation state. Before calling the result builder, validator and commit path, require every input question to have an accepted nonempty answer or a preserved skipped decision. Prevent a second commit while the first is in progress. On failure, retain the draft and allow retry from the final state. Release the app lock, clean up audio and close after success. Keep support for reading or exporting old partial results in the shared protocol and CLI.
7. **Delete obsolete UI handlers and update the docs.** Remove code used only by the deleted UI once replacement paths work. Update `README.md`, the interview and acceptance sections of `docs/requirements.md`, `docs/acceptance-checklist.md`, and the current pilot instructions. Link to this plan from the existing implementation plan as a later UI change. Keep historical prototype measurements intact.

### Checks / tests

- Run `make check` from the repository root. Cover phase transitions, ignored repeats, startup stop, stale callbacks, failed draft writes, a blocked early submit, single commit, and reopen after quit. Use the existing CLI integration suite to cover a finished result and a timed-out wait. Add coverage for reopening a closed unfinished session.
- Run the signed app through `make acceptance N=2` with a fresh output destination. The fixed Desktop output must be absent or moved aside before the run. Start with no app instance open. Without clicking, press Space to start, Space to stop, then Space after the transcript appears. Repeat for question 2. Verify the final prompt appears in the same window with no output file yet. Press Space once to send. Verify the window closes, CLI exits 0, and the output is `submitted` with two answered items, the matching session ID, and original question fields, IDs, source references, and order.
- On the signed app also test a one-question run, holding Space across the final transition, a press before recording starts, a press while transcription is running, a silent recording, permission denial, microphone loss, transcript correction containing spaces, and repeated consecutive recordings. Verify errors stay on the current question. Record same-build/rebuild permission behavior as required.
- Verify that the left list has no visible heading or counter and the detail pane has no question number. Check all four row statuses, including a restored skipped question and the microphone icon during active recording only.
- Quit after a recognized draft and again after all answers are accepted but before final Space. Each time, verify no final output. Interrupt the original CLI wait if it is still running, then resume by session ID and check that the appropriate question or confirmation returns. Separately, interrupt and resume the CLI wait while the interview window stays open. Check that a second session cannot take over the active window.
- Pass the synthetic 30-question batch through the normal CLI-to-app path and verify all answers in order. Run the repository's focused RevMux review with scope and results under the ignored `.revmux/tasks/` directory. In the handoff, list what passed and which interactive checks could not be performed.

### Assumptions

- The user wants to review each transcript before accepting it. A successful transcription by itself does not advance.
- The user wants the ordinary interview to use only Space. Editing is deliberate and stays in the same window.
- A new batch is sent only after every question has an accepted answer. Closing early leaves a draft that can be resumed.

### Automated coverage

`make check` now runs:

- 143 shared-core checks for JSON validation, session/result binding, storage permissions, locks, atomic writes, transcript cleanup, device fallback, legacy result export and the synthetic 30-question fixture.
- 111 app-state and keyboard checks for initial Space hints, Space phases, queued startup stops and capture-failure routes, Caps Lock and real chord modifiers, editor focus and busy-state guards, auto-repeat and key-up, empty and delayed transcripts, successful retry and stale callbacks, observable microphone/status changes, restored skips, draft-save errors after capture failures, complete-batch submission, source/order preservation, close and resume.
- CLI integration checks for LaunchServices attachment, stale-app rejection, cancellation during attachment, launch failure, result export, timeout, cancellation, a competing waiter, reopening a closed draft with a stale app lock, and preserving that draft if reopening fails.

Microphone permission denial, physical device loss, and speech-quality measurements still need dedicated signed-app checks; they are not simulated by the hermetic runners. The signed app was manually run with synthetic two-question voice and typed-answer batches. The left list had no selectable rows, heading, or counter; accepted rows showed `Отвечен`; Space advanced and submitted the complete ordered result with source references only after final confirmation. Clicking the answer editor switched to its editing hint, accepted typed text, and Escape returned to the Space flow.
