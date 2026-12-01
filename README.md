# Voice Questions

Voice Questions is a native macOS app for answering an agent's questions in Russian. It uses the local microphone and on-device speech recognition, then returns the answers to the agent after the user accepts each one and submits the complete batch.

The typed and voice interview pipeline is implemented: the CLI validates a question batch, opens one SwiftUI interview window, and returns the answers when the user sends the batch with Space on the final row; questions without an answer are sent as unanswered. The target window is described in the [interview plan](docs/space-only-interview-plan.md) and [mockup](docs/space-only-interview-mockup.html). The app, session protocol, and agent integration are specified in [Requirements](docs/requirements.md). The build sequence is in the [Implementation Plan](docs/implementation-plan.md).

## Build and Run

Use macOS 26 or later and the Swift 6.2+ toolchain from Xcode or its Command Line Tools. The app bundle is ad hoc signed on the build Mac. A local build needs no Apple developer account.

```sh
make check
make run
swift run voice-questions --help
```

`make check` builds both products, runs the core test runner (143 checks) and the app state-machine/keyboard runner (134 checks), validates the shared agent skill contract, exercises the CLI, runs a hermetic CLI integration suite (`scripts/integration-test.sh`: LaunchServices attachment, stale-app rejection, cancellation during attachment, stub-app round trips, timeout, cancel, second-writer and closed-draft recovery in a temporary store via `$VOICE_QUESTIONS_STORE_DIR`) and verifies the signature of `dist/Voice Questions.app`.

On Macs whose toolchain is the Command Line Tools (no Xcode), the Makefile builds against the bundled `MacOSX26.sdk`: the macOS 27 SDK expresses the SwiftUI property wrappers as macros whose plugin ships with full Xcode only. A full Xcode toolchain ignores this override and uses its default SDK.

## Install for Agents

Install the CLI and signed app for the current macOS account, without sudo:

```sh
make check && make install
```

This copies `voice-questions` to `~/.local/bin` and Voice Questions.app to `~/Applications`. Ensure `~/.local/bin` is on `PATH`. The CLI locates the app in `dist/`, `~/Applications`, or `/Applications`; `$VOICE_QUESTIONS_APP_BUNDLE` overrides that lookup. `make install` replaces a previous current-user installation.

The canonical shared skill is [`skills/voice-questions/SKILL.md`](skills/voice-questions/SKILL.md). To expose it from a consuming project, run these commands at that project's root, replacing the repository path with the actual checkout:

```sh
repo=/path/to/voice-questions
mkdir -p .agents/skills .claude/skills
ln -s "$repo/skills/voice-questions" .agents/skills/voice-questions
ln -s "$repo/skills/voice-questions" .claude/skills/voice-questions
```

Codex discovers `.agents/skills/`; Claude Code discovers `.claude/skills/`. The `ln` commands deliberately fail rather than replace an existing skill. The skill launches interviews only on an explicit user request, retains the session ID across an interrupted wait, and returns validated ordered answers to the initiating task.

## Agent Exchange CLI

Commands:

```sh
voice-questions run --input questions.json --output answers.json [--timeout <seconds>]
voice-questions resume <session-id> [--timeout <seconds>]
voice-questions status <session-id>
```

- `run` validates the input (schema version 1, `ru-RU`, unique non-empty question ids, size limits), creates the session, records the output destination in the session state, opens the signed app with `--session <id>` and waits. On submission it writes the result atomically to the output path — exactly once; an existing output file is never overwritten.
- `resume` finds a session by id and waits on its original output destination, even if the first launcher was interrupted or timed out. If an unfinished session has no live app holder, it reopens the signed app for that session; if the app is still open, it waits on the existing session. Only one CLI waiter can hold a session at a time.
- `status` prints one machine-readable JSON line: `session_id`, `state` (`waiting`, `drafting`, `submitted`, `partial`), `result_status`, `output_path`, `holder_pid`.

Exit codes: `0` success; `64` bad arguments; `65` invalid input; `66` unknown session or missing input file; `69` app missing or failed to launch; `70` internal error; `73` session exists, is held by another writer, or the output file already exists; `74` write failure; `75` the wait timed out; `130` cancelled by signal.

Recoverability: a cancelled or timed-out wait leaves the session and its draft resumable and produces no output file. A launch failure removes the empty session so the id is reusable. `run` on an existing session id refuses with `73`; use `resume` or `status`. A second writer cannot take a live session: holder pids are recorded in lock files and dead-pid locks are reclaimed automatically.

## Interview App

One interview window shows a read-only vertical list on the left and the selected question, its offered choices as buttons and the answer on the right. Each list row is `<icon> <short title>` (the optional `title` of the question, otherwise the start of the prompt) and nothing else: an empty circle for not answered, a microphone while recording, a check mark for answered, a cross for cancelled. An unaccepted transcript stays not answered. The list has no heading or counter, shows a scroll bar when it does not fit and follows the selection. There is no separate review step.

Use **Up/Down** to select any question or the final submit row. **Space starts or stops recording** on a question; when the speech is recognised, the answer is accepted on its own and the next question is selected. Press Space on an answered or cancelled question to record it again; the new text replaces the answer. To type an answer, just start typing: the key goes straight into the answer field, no click needed. **Esc** cancels the selected question that has no decision yet and moves to the next one. A click on an offered choice accepts it as the answer and moves on. Select `Отправить ответы агенту` and press **Space** to send the batch: questions without an answer are sent as unanswered, and the right pane names them first. In the answer field Space types a space, **Enter** accepts the text and moves to the next question, **Shift+Enter** starts a new line, and **Esc** gives back the answer you were editing, or cancels the question if it had none. Drafts autosave. Closing or quitting keeps a resumable draft and writes no result. A launch without a session does not leave an idle window; `resume` reopens an unfinished session when no live interview holds it.

The result is bound to the session: `schema_version`, the matching `session_id`, the ordered source questions with all original fields, and `answer_text` only for `answered` items.

## Session Storage

Sessions live in `~/Library/Application Support/VoiceQuestions/sessions/<uuid>/` (directories `0700`, files `0600`), outside repositories and synced folders. Each holds `input.json`, `session.json` (state, result status, output path), an atomically saved `draft.json` separate from the final output, and `result.json` once submitted. User content never goes into logs; the CLI prints only counts and paths.

## Speech

The interview supports voice answers and deliberate typed correction. New recordings use the macOS default input. The window has no device picker, meter, playback or overflow menu.

The primary engine is `SpeechAnalyzer` + `DictationTranscriber` (`longDictation`, `ru-RU`, on-device); Russian dictation assets must be enabled once per Mac (Системные настройки → Клавиатура → Диктовка). When the dictation pipeline yields nothing, the recorded file is transcribed through `SFSpeechRecognizer` with `requiresOnDeviceRecognition` as the documented fallback. Measurements are recorded in [docs/prototype-evidence.md](docs/prototype-evidence.md).

Keyboard: unmodified **Up/Down** change the selected row (auto-repeat is allowed). **Space** toggles capture on a question and sends the batch on the submit row, **Enter** accepts a draft or the text being typed and moves on (and does nothing on the submit row), and **Esc** cancels the question (or only the re-recording of an answered one); their repeats and key-up do nothing. A printable key starts typing the answer; in the answer field Space types a space, Shift+Enter is a line break, and Esc gives back an edited answer. Navigation is blocked while capture is starting, recording, or transcribing.

Every capture is bound to its question; a late result never replaces an accepted answer or revives a cancelled question, unless a deliberate re-recording of that question is running. Failed or silent captures keep accepted answers and allow typing or retry. Recognised text is cleaned from dictation-command markup before acceptance and export. A batch sent with unanswered questions is exported as `partial`; an unaccepted draft is not sent as text, and a cancelled question is exported as `skipped`.

## AppleScript Debugging

The signed bundle includes `VoiceQuestions.sdef`. AppleScript targets the same live interview model as the keyboard; it cannot bypass draft review or complete-batch validation.

```applescript
tell application id "com.vinitu.voicequestions"
    get {session id, selected row, question count, current question id, interview state}
    move down
    type answer "Synthetic draft" -- saves an unaccepted draft
    accept answer
    toggle recording
    -- Sends the batch; questions without an answer go as unanswered:
    submit answers
end tell
```

Read-only properties: `session id`, `selected row` (one-based; `question count + 1` is submit), `question count`, `current question id`, `interview state`, `answer text`, `is recording`, `all accepted`, and `unanswered count`. Commands: `move up`, `move down`, `toggle recording`, `type answer`, `accept answer`, `cancel question`, `choose option` (by choice id), and `submit answers` (sends from any state; unanswered questions are sent as unanswered). Query answer text only when needed for local debugging; do not put real transcripts into logs.

## Review

Install [RevMux](https://github.com/umputun/revmux) and authenticate Claude Code and Codex. `make review-config` shows the resolved `focused` profile. Create a review round and use the `scope` path printed by RevMux to describe the diff and checks reviewers should examine.

```sh
revmux new --task feature-review --run 01-initial
revmux --task feature-review --run 01-initial
```

For changes to the interview, ask reviewers to check that accepted answers survive delayed updates and that the launcher reads only a result the user submitted. Use synthetic data for review context. RevMux keeps round files under `.revmux/tasks/`.
