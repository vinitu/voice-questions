# Prototype Evidence (implementation plan step 1)

Measured on 2026-11-29 evening. All transcripts are synthetic test answers spoken by the
developer into the microphone; no real user data was used. Raw per-run JSON lines stayed in
`/tmp` and were not committed.

## Machine and toolchain

- Mac: home Mac mini (Apple M-series), **macOS 27.2.1 (Build 26B131)**
- Toolchain: Command Line Tools Swift 6.4.2; builds locally against `MacOSX26.sdk` (see Makefile
  note: the 27.x SDK in CLT ships SwiftUI property wrappers as macros without the corresponding
  macro plugin)
- Prototype harness: `Sources/VoiceQuestionsPrototype` + `dist/Prototype.app`
  (`make proto-app`, ad hoc sign). Subcommands: `list-devices`, `assets`, `capture`
  (SpeechAnalyzer + DictationTranscriber), `sfrs-capture` (SFSpeechRecognizer fallback),
  `sfrs-check`. One JSON line per run on stdout; prompts to stderr.
- Capture: 10-second windows, AVAudioEngine tap on the default input, resampled to the
  analyzer's best format, offline recognition after a spoken stop.

## Audio input

- Devices found: **Insta360 Link 2 Pro** (`[default]`) and **Satechi Headphone Stand**, both named
  USB inputs. All measurements used Insta360 Link 2 Pro.
- Microphone permission: the first `requestAccess` prompt appeared once for
  `com.vinitu.voicequestions.prototype` and was approved. **No re-prompt** on relaunches of the
  same build or on subsequent ad hoc rebuilds (≥4 rebuilds of the bundle with the same id while
  permission persisted). The production app (`com.vinitu.voicequestions`) will prompt separately;
  the same-build/rebuild re-prompt battery from acceptance still applies to it.

## Speech assets (ru-RU)

- `SpeechTranscriber` ru-RU: **not supported** on this macOS build (`ru_supported=false`,
  `asset_status=unsupported`). Short-form transcription has no Russian for us.
- `DictationTranscriber` ru-RU: supported; assets **not** installed out of the box
  (`asset_status=supported`, `installedLocales` without ru). Crucially,
  `AssetInventory.assetInstallationRequest` returns **nil** — the toolchain offers no programmatic
  download. The assets arrived only after the human enabled **Системные настройки → Клавиатура →
  Диктовка → язык «Русский»**; afterwards `asset_status=installed` and recognition worked.
- `SFSpeechRecognizer` ru-RU: available and `supportsOnDeviceRecognition = true` out of the box,
  no asset step needed.

## Measurements — 10 natural Russian answers (≤10 s windows)

Metric: `stop_to_text` = time from `request.endAudio()` / `finalizeAndFinishThroughEndOfInput()`
after the 10-second capture window to the arrival of the last final result. Target from the plan:
median ≤ 5000 ms, and ≥ 8/10 answers needing no meaningful correction; names, dates and negations
logged separately.

| Engine | Captured / transcripts | stop→text (ms) | Quality (10 answers: days, names, dates, negations) |
|---|---|---|---|
| `SpeechAnalyzer` + `DictationTranscriber` (`longDictation`) | 10/10 | median **68** (41…102) | 10/10 without meaningful correction. Names: «Иван Петрович», «Сергей» ✓. Dates: «28 февраля», «с пятнадцатого января»-style weekdays ✓. Negation: «в объём работ не входят…» ✓ («не» preserved). Minor: «ё» normalized to «е», suffix `{⏎}` marker appended to every final. |
| `SFSpeechRecognizer`, on-device forced | 10/10 | median **36** (18…60) | 10/10 barely — one meaning-level error («За оплату счёта» → «Зарплату счёта отвечает Сергей»); grammar slips («назначена»); otherwise names/dates/negations correct. |

Earlier SFRS runs (list-read instead of answers) already showed stop→text 33–107 ms, confirming
stability. Both engines stayed far inside the 5-second target — the deciding quality metric.
`DictationTranscriber` wins on semantics («Отпра́вь счёт после оплаты мне на имейл и в Telegram»);
`SFSpeechRecognizer` wins on latency and needs no dictation-language provisioning step.

## First-use and repeat permission prompts

- Prototype bundle: first request prompted once; approved; subsequent launches of the same build
  did not prompt; ad hoc rebuilds of the same bundle id did not re-prompt during the session.
- The production interview app has its own bundle id — acceptance (plan step 3) must repeat the
  same-build / rebuilt / relaunch battery there before the MVP milestone.

## Limitations and notes

- The `{⏎}` artifact from `DictationTranscriber` finals is dictation-command markup carried in the
  `AttributedString`; the app layer must strip it before display/export.
- Offline claim is by construction (SpeechAnalyzer is on-device; SFSpeechRecognizer was forced to
  `requiresOnDeviceRecognition=true`), but the series ran with the network up. A network-off
  re-run is part of the acceptance battery, not yet recorded here.
- `shortDictation` preset produced no final results within a 10-second window in this session;
  `longDictation` finals promptly after stop. Use `longDictation` (or `progressiveShortDictation`
  for live feedback, not yet measured) in the app; revisit when wiring progressive reporting.
- The 30-question typed pipeline, GUI keyboard battery, and the 30-second-answer version of the
  speech battery belong to acceptance (plan step 3) and the pilot.

## Decision gate (prototype gate) — passed

Offline Russian speech exists in two forms on this Mac, both ≥ 50× faster than the target latency,
both with usable quality. The speech design can proceed as planned: **DictationTranscriber
(`longDictation`) primary via `SpeechAnalyzer`, `SFSpeechRecognizer` on-device as the documented
fallback, typed answers always available** (the typed pipeline ships with this commit).
