# Acceptance battery

Run `make check` first. The interactive checks below use the synthetic batch in `Examples/acceptance-30.json`; keep all session files and results outside the checkout. Start with no Voice Questions window open. Before `make acceptance N=2`, make sure `~/Desktop/voice-questions-acceptance.json` does not exist.

```sh
make acceptance N=2
```

The signed app opens one window and brings it forward. Keep the session ID printed by the CLI.

## Two-question Space flow

1. Confirm the ordered list is on the left with no heading or count. The current prompt and answer area are on the right with no question number.
2. Press Space to start recording. The current row shows the microphone and `Запись` only after capture becomes active.
3. Press Space to stop. Wait for the transcript. The row stays `Не отвечен` until the next Space accepts the text.
4. Press Space to accept and advance. Repeat steps 2–4 for the second question. Accepted rows show `Отвечен`.
5. Confirm `Все ответы готовы` appears in the same window, with both rows still visible and no output file yet.
6. Confirm the final `Отправить все ответы агенту` row becomes highlighted after both answers are accepted. Press Space once. The window closes, the CLI exits 0, and the result has `status: submitted`, both accepted answers, the same session ID and the original question fields in input order.

## Recovery and boundaries

- Start a session, enter a synthetic typed answer, close the app before submission, and confirm no output was written. Run `voice-questions resume <session-id>` and confirm the draft returns.
- In a test session, submit attempts before all answers are accepted must not create a result. The ordinary interface offers no partial-submit control.
- Hold Space through a key repeat; it must trigger one action. A Space press during transcription must not accept text that arrives afterwards. The answer editor stays unavailable during recording/transcription; a late transcript must not overwrite typed text.
- In a synthetic or silent recording, confirm the current question remains active and can be retried or answered by typing.
- Verify Escape exits deliberate editing, while Space inside the answer editor inserts a space.
- Verify a live session cannot be opened by a second app or CLI writer. Verify `resume` reopens a closed draft and uses the original output destination.
- Check permission denial and microphone removal on the signed app. Record any permission prompt after rebuilding.

## Evidence

Record the app build and macOS version, whether permission prompts reappeared, whether capture and transcription worked offline, and any recovery failures. Do not place real questions, transcripts, recordings or session state in this repository.
