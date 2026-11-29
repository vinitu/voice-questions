# Acceptance battery — how to run it solo

The whole interactive MVP battery is one command plus this checklist. Run it from the repository
root when you have ~15 minutes and the microphone free. Nothing here touches real data: the
fixture is synthetic, the result lands on your Desktop and you can delete it afterwards.

```sh
make acceptance
```

The terminal prints `Session <uuid> created …` — keep the window (and that uuid) until the end.

## Phase 1 — typed flow (questions 1–10)

1. `make acceptance` — **the window takes focus on its own**; no click needed.
2. Type a short answer into the editor; the list badge turns to «Черновик».
3. `Принять и далее` (`⌘↩`) — badge turns green («Отвечено»), the app moves on.
4. `↓`/`↑` (or `⌘↓`/`⌘↑` even inside the editor) move between questions; the sidebar list has
   the same behavior when focused.
5. For one of the questions press `Пропустить` (`⌘⇧→`) — badge «Пропущен».
6. Click an answered question, press `Переписать`, edit, accept again — green state returns.
7. On a later question **hold SPACE** — recording starts on that question (the caret is not in
   the editor); speak; release — «Стоп» behavior (stop → transcribe → draft). Space inside the
   editor keeps typing spaces.
8. The sidebar's last row, «Отправить всё агенту», opens the partial-confirm dialog (or submits
   right away when nothing is outstanding) — use it at the very end of phase 4 instead of «Обзор
   и отправка».

## Phase 2 — voice flow (questions 11–20)

7. Toolbar: the named device list shows the system default (Insta360 Link 2 Pro); the meter bar
   reacts when you speak.
8. Press `Записать` — the button becomes a red `Стоп` with «Запись… N c». Speak 1–2 sentences.
9. Press `Стоп` — «Распознаём…» then the transcript appears in the editor as a draft with
   «Готово (DictationTranscriber)». Fix anything odd, `Принять и далее`.
10. Press `Перезаписать` from the `⋯` menu while a draft exists — the new recording must not
    replace an accepted answer on an answered (green) question until «Переписать».
11. `Воспроизвести запись` from `⋯` plays the audio of the current question.
12. One silent run: start and stop with no speech — the failure message must offer
    перезапись/текст/пропуск, and accepted answers elsewhere stay intact.

## Phase 3 — interruption (around question 20)

13. While a draft exists, quit the app (`⌘Q`). Nothing is submitted; no output file appears on
    the Desktop.
14. Resume: `voice-questions resume <uuid>` — the app reopens, drafts and the chosen device are
    intact.
15. Launch `make acceptance` again? No — it would refuse with exit 73 (`session already exists`);
    that refusal is the correct behavior.

## Phase 4 — review and submit (questions 21–30)

16. Answer the tail by typing (fast).
17. `Обзор и отправка` (`⌘↩`) — or the list's last row «Отправить всё агенту»: the review lists
    all 30 questions with states; the summary shows counts and warns about a partial submit.
18. `Отправить результат` — confirm partial. The window closes on its own; the CLI in the
    terminal exits 0 and prints `Session … partial: answered N, skipped M, unanswered K`.
19. Open `~/Desktop/voice-questions-acceptance.json`: `schema_version`, matching `session_id`,
    `status: partial`, 30 items in the source order, `answer_text` only for `answered`.

## Notes to record (fill in while going)

| Check | Result |
|---|---|
| Same-build relaunch re-prompted the mic? | |
| Rebuild after relaunch re-prompted? | |
| Device switch mid-list worked (if tried)? | |
| Dictation quality: any meaningful corrections? | |
| Silent-capture message offered typing/retry/skip? | |
| Quit + resume restored drafts and device? | |
| Wall time | |

The battery doubles as the plan's acceptance items 1–3. Record the outcome in
`docs/prototype-evidence.md` (or a follow-up note next to it) and let the agent update the
milestone status.
