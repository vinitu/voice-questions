# Voice Questions

Voice Questions is a native macOS app for answering an agent's questions in Russian. It uses the local microphone and on-device speech recognition, then returns the answers to the agent after the user accepts each one and submits the complete batch.

The typed and voice interview pipeline is implemented: the CLI validates a question batch, opens one SwiftUI interview window, and returns answers only after the user accepts every answer and submits the batch with Space. The target window is described in the [space-only interview plan](docs/space-only-interview-plan.md) and [mockup](docs/space-only-interview-mockup.html). The app, session protocol, and agent integration are specified in [Requirements](docs/requirements.md). The build sequence is in the [Implementation Plan](docs/implementation-plan.md).

## Build and Run

Use macOS 26 or later and the Swift 6.2+ toolchain from Xcode or its Command Line Tools. The app bundle is ad hoc signed on the build Mac. A local build needs no Apple developer account.

```sh
make check
make run
swift run voice-questions --help
```

`make check` builds both products, runs the core test runner (143 checks) and the app state-machine/keyboard runner (105 checks), exercises the CLI, runs a hermetic CLI integration suite (`scripts/integration-test.sh`: LaunchServices attachment, stale-app rejection, cancellation during attachment, stub-app round trips, timeout, cancel, second-writer and closed-draft recovery in a temporary store via `$VOICE_QUESTIONS_STORE_DIR`) and verifies the signature of `dist/Voice Questions.app`.

On Macs whose toolchain is the Command Line Tools (no Xcode), the Makefile builds against the bundled `MacOSX26.sdk`: the macOS 27 SDK expresses the SwiftUI property wrappers as macros whose plugin ships with full Xcode only. A full Xcode toolchain ignores this override and uses its default SDK.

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

One interview window shows a read-only vertical list on the left and the current question and answer on the right. The list has no heading or counter. It uses four statuses: `Не отвечен`, a microphone icon while recording, `Отвечен`, and `Пропущен` for compatible saved entries. An unaccepted transcript still shows `Не отвечен`. There is no question picker or separate review step.

Use Space to start recording, Space again to stop, then Space after the transcript appears to accept it and advance to the next question. After all questions are accepted, a final Space sends the complete batch. To type or correct an answer, click the answer area; Space then enters a space, and Escape leaves editing. Drafts autosave. Closing or quitting keeps a resumable draft and writes no result. A launch without a session does not leave an idle window; `resume` reopens an unfinished session when no live interview holds it.

The result is bound to the session: `schema_version`, the matching `session_id`, the ordered source questions with all original fields, and `answer_text` only for `answered` items.

## Session Storage

Sessions live in `~/Library/Application Support/VoiceQuestions/sessions/<uuid>/` (directories `0700`, files `0600`), outside repositories and synced folders. Each holds `input.json`, `session.json` (state, result status, output path), an atomically saved `draft.json` separate from the final output, and `result.json` once submitted. User content never goes into logs; the CLI prints only counts and paths.

## Speech

The interview supports voice answers and deliberate typed correction. New recordings use the macOS default input. The window has no device picker, meter, playback, skip or partial-submit controls.

The primary engine is `SpeechAnalyzer` + `DictationTranscriber` (`longDictation`, `ru-RU`, on-device); Russian dictation assets must be enabled once per Mac (Системные настройки → Клавиатура → Диктовка). When the dictation pipeline yields nothing, the recorded file is transcribed through `SFSpeechRecognizer` with `requiresOnDeviceRecognition` as the documented fallback. Measurements are recorded in [docs/prototype-evidence.md](docs/prototype-evidence.md).

Keyboard: each unmodified **Space** key-down performs one action. A repeated key-down and key-up do nothing. Space in the active text editor types a space; Escape exits editing. The final Space sends the batch only after every question has an accepted answer.

Every capture is bound to its question; a late result never replaces an accepted answer. Failed or silent captures keep accepted answers and allow typing or retry. Draft text is cleaned from dictation-command markup before acceptance and export. The protocol and CLI still read old partial results, but the interview creates only complete submitted results.

## Review

Install [RevMux](https://github.com/umputun/revmux) and authenticate Claude Code and Codex. `make review-config` shows the resolved `focused` profile. Create a review round and use the `scope` path printed by RevMux to describe the diff and checks reviewers should examine.

```sh
revmux new --task feature-review --run 01-initial
revmux --task feature-review --run 01-initial
```

For changes to the interview, ask reviewers to check that accepted answers survive delayed updates and that the launcher reads only a result the user submitted. Use synthetic data for review context. RevMux keeps round files under `.revmux/tasks/`.
