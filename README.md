# Voice Questions

Voice Questions is a native macOS project for answering a batch of an agent's questions in Russian. The planned app uses the local microphone and on-device speech recognition. It returns answers to the agent after the user reviews and submits them.

The typed and voice interview pipeline is implemented: the CLI validates a question batch, opens the SwiftUI app with the prepared session, and returns the reviewed answers only after explicit submission. The app, session protocol, and agent integration are specified in [Requirements](docs/requirements.md). The build sequence is in the [Implementation Plan](docs/implementation-plan.md).

## Build and Run

Use macOS 26 or later and the Swift 6.2+ toolchain from Xcode or its Command Line Tools. The app bundle is ad hoc signed on the build Mac. A local build needs no Apple developer account.

```sh
make check
make run
swift run voice-questions --help
```

`make check` builds both products, runs the core test runner (66 checks), exercises the CLI, runs a hermetic CLI integration suite (`scripts/integration-test.sh`: stub-app round trips, timeout, cancel, second-writer and recovery in a temporary store via `$VOICE_QUESTIONS_STORE_DIR`) and verifies the signature of `dist/Voice Questions.app`.

On Macs whose toolchain is the Command Line Tools (no Xcode), the Makefile builds against the bundled `MacOSX26.sdk`: the macOS 27 SDK expresses the SwiftUI property wrappers as macros whose plugin ships with full Xcode only. A full Xcode toolchain ignores this override and uses its default SDK.

## Agent Exchange CLI

Commands:

```sh
voice-questions run --input questions.json --output answers.json [--timeout <seconds>]
voice-questions resume <session-id> [--timeout <seconds>]
voice-questions status <session-id>
```

- `run` validates the input (schema version 1, `ru-RU`, unique non-empty question ids, size limits), creates the session, records the output destination in the session state, opens the signed app with `--session <id>` and waits. On submission it writes the result atomically to the output path — exactly once; an existing output file is never overwritten.
- `resume` finds a session by id and waits again on its original output destination, even if the first launcher was interrupted, timed out or quit.
- `status` prints one machine-readable JSON line: `session_id`, `state` (`waiting`, `drafting`, `submitted`, `partial`), `result_status`, `output_path`, `holder_pid`.

Exit codes: `0` success; `64` bad arguments; `65` invalid input; `66` unknown session or missing input file; `69` app missing or failed to launch; `70` internal error; `73` session exists, is held by another writer, or the output file already exists; `74` write failure; `75` the wait timed out; `130` cancelled by signal.

Recoverability: a cancelled or timed-out wait leaves the session and its draft resumable and produces no output file. A launch failure removes the empty session so the id is reusable. `run` on an existing session id refuses with `73`; use `resume` or `status`. A second writer cannot take a live session: holder pids are recorded in lock files and dead-pid locks are reclaimed automatically.

## Interview App

The window shows the ordered question list with a progress count, the current prompt with context and choices, and an editable answer. States are marked by text and icon: `Отвечено` with a green check, `Черновик`, `Пропущен`, `Без ответа`. Choices are one click to insert. Drafts autosave on every edit. The review screen lists every question with its state before submission; the user submits explicitly, including an explicit partial submit (which marks outstanding questions as `unanswered` and the result as `partial`). Closing the window or quitting keeps a resumable draft and writes no output. An explicit discard action removes the session with its draft; the waiting agent then times out without a result.

The result is bound to the session: `schema_version`, the matching `session_id`, the ordered source questions with all original fields, and `answer_text` only for `answered` items.

## Session Storage

Sessions live in `~/Library/Application Support/VoiceQuestions/sessions/<uuid>/` (directories `0700`, files `0600`), outside repositories and synced folders. Each holds `input.json`, `session.json` (state, result status, output path), an atomically saved `draft.json` separate from the final output, and `result.json` once submitted. User content never goes into logs; the CLI prints only counts and paths.

## Speech

The interview supports voice answers alongside typing. The header toolbar hosts the named input-device picker (with the system default marked, selection persisted across resumes while the device exists) and a level meter. Per question there is one primary action per phase — «Записать» → «Стоп» → accepting the edited transcript and moving on — plus an overflow menu for playback, re-recording and skipping.

The primary engine is `SpeechAnalyzer` + `DictationTranscriber` (`longDictation`, `ru-RU`, on-device); Russian dictation assets must be enabled once per Mac (Системные настройки → Клавиатура → Диктовка). When the dictation pipeline yields nothing, the recorded file is transcribed through `SFSpeechRecognizer` with `requiresOnDeviceRecognition` as the documented fallback. Measurements are recorded in [docs/prototype-evidence.md](docs/prototype-evidence.md).

Keyboard: `↑`/`↓` move between questions (in the editor `⌘↑`/`⌘↓`), holding **Space** starts a recording on the active question and releasing it stops and transcribes (Space inside the editor keeps typing spaces). The window takes focus on launch. The sidebar's last row, «Отправить всё агенту», submits the batch to the agent (a partial batch asks for confirmation first); the dedicated review screen remains available.

Every capture is bound to its question; a late or repeated result never replaces an accepted answer until it is reopened. Failed or silent captures keep accepted answers and offer typing, re-recording or skipping. Audio for playback is kept per question in the session directory and is removed on submit or discard. Draft text is cleaned from dictation-command markup before review and export. A window opened without `--session` lists persistent sessions, so a draft resumes straight from the GUI.

## Review

Install [RevMux](https://github.com/umputun/revmux) and authenticate Claude Code and Codex. `make review-config` shows the resolved `focused` profile. Create a review round and use the `scope` path printed by RevMux to describe the diff and checks reviewers should examine.

```sh
revmux new --task feature-review --run 01-initial
revmux --task feature-review --run 01-initial
```

For changes to the interview, ask reviewers to check that accepted answers survive delayed updates and that the launcher reads only a result the user submitted. Use synthetic data for review context. RevMux keeps round files under `.revmux/tasks/`.
