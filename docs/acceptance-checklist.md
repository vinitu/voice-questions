# Acceptance battery

Run `make check` first. The interactive checks below use the synthetic batch in `Examples/acceptance-30.json`; keep all session files and results outside the checkout. Start with no Voice Questions window open. Before `make acceptance N=2`, make sure `~/Desktop/voice-questions-acceptance.json` does not exist.

```sh
make acceptance N=2
```

The signed app opens one window and brings it forward. Keep the session ID printed by the CLI.

## Two-question flow

1. Confirm the ordered list is on the left with no heading or count, each row showing an icon and a short title only. The current prompt and answer area are on the right with no question number.
2. Press Space to start recording. The current row shows the red microphone, with no text label, only after capture becomes active.
3. Press Space to stop. Wait for the transcript. When it arrives the row shows the check mark on its own, the answer is accepted without Enter, and the next row is selected.
4. Repeat steps 2–3 for the second question. Press Esc on a question instead of answering it and confirm its row shows the cross and the next row is selected. Go back to an answered question with Up, press Space, answer again and confirm the new text replaces the old one; press Esc during such a re-recording and confirm only the recording stops. On a question, press a letter key without clicking: the letter must appear in the answer field. Type a few words (Space types spaces), press Shift+Enter and confirm a new line starts, then press Enter and confirm the answer is accepted without surrounding blank space and the next row is selected. Start typing on an answered question and press Esc: the old answer comes back; start typing on a fresh question and press Esc: it is cancelled. Press Enter on an empty field and confirm nothing happens.
5. Select the final row. Confirm the right pane says `Все ответы готовы` when every question is answered or cancelled, otherwise `Без ответа: N` with the titles of the unanswered questions, and that no output file exists yet. Press Enter and confirm nothing is sent.
6. Press Space once on the final `Отправить ответы агенту` row. The window closes and the CLI exits 0. With every question answered or cancelled the result has `status: submitted`; with an unanswered question it has `status: partial`, that item has `answer_state: unanswered` and `answer_text: null`, and a cancelled question has `answer_state: skipped`. The session ID and the original question fields in input order are kept.

## Recovery and boundaries

- Start a session, enter a synthetic typed answer, close the app before submission, and confirm no output was written. Run `voice-questions resume <session-id>` and confirm the draft returns.
- Send a batch with one question left unanswered and one with an unaccepted draft: both must be exported as `unanswered` without text, and the result must be `partial`. Send a batch with nothing answered and confirm it is also sent.
- Hold Space through a key repeat; it must trigger one action. A Space press during transcription must not accept text that arrives afterwards. The answer editor stays unavailable during recording/transcription; a late transcript must not overwrite typed text.
- In a synthetic or silent recording, confirm the current question remains active and can be retried or answered by typing.
- Space inside the answer field inserts a space. Outside the field, press Esc during a recording and confirm the capture stops and the question is cancelled; confirm Esc does nothing on an accepted answer (without typing) or on the final row.
- With a question that offers choices, confirm the choices are listed as buttons. Click one: it becomes the accepted answer (the row shows the check mark) and the next row is selected; go back and confirm the chosen button is highlighted and another click changes the answer. A click during a recording stops it. The result carries `choice_id` only for answers taken from a button.
- With the 30-question batch (`make acceptance N=30`), confirm the list shows a scroll bar and that Up/Down keep the selected row in view, including the final row.
- Verify a live session cannot be opened by a second app or CLI writer. Verify `resume` reopens a closed draft and uses the original output destination.
- Check permission denial and microphone removal on the signed app. Record any permission prompt after rebuilding.

## Evidence

Record the app build and macOS version, whether permission prompts reappeared, whether capture and transcription worked offline, and any recovery failures. Do not place real questions, transcripts, recordings or session state in this repository.
