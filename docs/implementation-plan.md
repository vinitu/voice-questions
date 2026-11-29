# Voice Questions Implementation Plan

## Outcome

Build a local macOS app and CLI that let a local agent collect reviewed Russian answers to an ordered question batch. The app owns the interview session. The initiating agent receives the submitted result and owns any follow-up actions.

The product contract and acceptance requirements are in [requirements.md](requirements.md). This plan owns the implementation sequence, technical gates, and handoff evidence.

## Current State

As of 2026-11-29, the public Swift starter is available at commit `8c09311`. It builds the app and CLI, has a stable bundle identifier and microphone usage descriptions, and includes synthetic exchange examples. The microphone, speech, session exchange, interview UI, pilot, and shared skill are not yet implemented or verified.

## Start Here

From the repository root:

1. Check `git status -sb` and read `AGENTS.md`, [requirements.md](requirements.md), and [README.md](../README.md).
2. Run `make check` and `make review-config`.
3. On the target Mac, verify an interactive desktop and available audio input. If using the PKM checkout, run `make machine` from that repository.
4. Keep all repository questions and audio synthetic. Store real batches, transcripts, recordings, and session state outside this checkout.

## Implementation Sequence

### 1. Measure the Mac prototype

Target: 2026-11-30 20:00 Europe/Warsaw.

- Reuse the starter bundle identifier and microphone permission strings.
- Enumerate named input devices, capture through a selected input, and measure first-use and repeat microphone prompts after relaunching the same build and rebuilding it.
- Verify offline Russian speech with `DictationTranscriber` for `ru-RU`. Check `AssetInventory`; install the system-managed assets when needed. If the primary API cannot meet the target, try `SFSpeechRecognizer` with on-device recognition required.
- Measure stop-to-text latency and correction rate with Russian speech that includes names, dates, and negations. Record the model, API, Mac, macOS version, asset state, results, and limitations.
- Launch a one-question synthetic session from the initiating agent. Verify the matching result returns to the same task, then interrupt the CLI wait and recover the result by session ID.
- If neither Apple engine works offline or misses the proposed targets, record the gap and revisit the speech design before building the MVP.

### 2. Implement the shared exchange and session recovery

Target: part of the MVP milestone on 2026-12-02 18:30; begin after the prototype decision.

- Add a shared Swift module for the versioned `Codable` input and output, validation, session state, and storage.
- Preserve question IDs, order, source references, and all original question fields. Validate schema version, UUID session ID, locale, duplicate IDs, required fields, choices, and documented size limits before opening the app.
- Store sessions in user-only directories outside repositories and synced folders. Save drafts atomically and separately from final output.
- Implement `run --input ... --output ...`, `resume <session-id>`, and `status <session-id>`. Keep the original output destination with the session so a timed-out wait can resume. Make cancellation, invalid input, write failure, timeout, and submission distinguishable.
- Bind the final result to its session and question IDs. Write it atomically only after explicit submission. Reject stale or mismatched results, existing output, and a second writer for a live session.
- Test with synthetic fixtures and isolated temporary directories, including malformed and stale data, repeated launches, concurrent launches, cancellation, timeout, and resume.

### 3. Finish the typed interview, then connect speech

Target: MVP milestone on 2026-12-02 18:30.

- Build the ordered question list, progress count, context and choices, editable answer, keyboard navigation, and visible answered, draft, skipped, and unanswered states.
- Add autosave, review of the complete batch, explicit partial submission, resume after app or launcher exit, and explicit discard.
- Pass an ordered 30-question synthetic fixture through the normal CLI-to-app path and back, including an interrupted draft. A new recording or transcript must not replace an accepted answer before the user accepts it.
- After the typed exchange works, add AVFoundation device selection, input meter, recording status and elapsed time, playback, re-recording, and the speech engine chosen in step 1.
- Bind each capture and transcription to its question and recording IDs. Test permission denial, silent input, device loss, rapid navigation, re-recording, late transcription, cancel, quit, resume, partial submission, and session isolation.
- Build locally with ad hoc signing and no Apple developer account. Extend `make check` to run the Swift tests and verify the signed app. Run the interactive Mac checks in [requirements.md](requirements.md) and review with the repository RevMux profile using synthetic data.

### 4. Run the supervised local pilot

Target: 2026-12-06 12:00 Europe/Warsaw.

- Rehearse with a synthetic batch, then use the current PKM Decide questions under supervision. Keep audio and answers local.
- Verify every exported answer against the accepted text and its source reference. Recheck source state before any authorised follow-up action.
- Replay a result and change a source after submission; neither may cause a duplicate or stale action.
- Record quality, latency, recovery, and any remaining limitations in the local project evidence note.

### 5. Ship one shared agent skill

Target: 2026-12-07 18:30 Europe/Warsaw, after the pilot.

- Add the canonical `skills/voice-questions/SKILL.md` around the verified CLI.
- Document discovery of that shared source under `.agents/skills/` for Codex and `.claude/skills/` for Claude Code, plus installation from this repository.
- Verify explicit invocation in both agents with one accepted answer, one skipped question, and recovery after an interrupted wait. The skill keeps the session ID and returns reviewed answers to the same task.

## Decision Gates

- **Prototype gate:** confirm the supported macOS floor, microphone permission behavior, offline Russian engine, measured quality and latency, and same-agent recovery before committing to the speech implementation.
- **Pilot gate:** after the supervised pilot, decide whether the product is ready for regular use and whether voice playback or remote-agent transport should be considered next.

## Completion Evidence

- `make check` passes from a clean checkout; the app launches with local ad hoc signing and no Apple developer account.
- A synthetic 30-question batch completes the normal CLI-to-app path with IDs, order, source references, accepted answers, skips, partial submission, and draft recovery intact.
- Interactive checks cover microphone choice and levels, permissions on the same build and after rebuilding, denial, disconnection, silent input, re-recording, late results, cancellation, quit and resume, repeated launches, and session isolation.
- Ten natural Russian answers of up to 30 seconds are measured offline with language assets ready. The proposed target is a median stop-to-text time of at most 5 seconds and at least 8 of 10 answers needing no meaningful correction. Report names, dates, and negations separately; the user must review the text before submission.
- The supervised pilot passes source and replay checks. The shared skill passes discovery, answer, skip, and interrupted-wait recovery in both supported agents.
- The project evidence note records the tested Mac, macOS and Swift versions, speech model and asset state, measured results, implemented commit, and open limitations.

## Related Work Items

- Prototype: 2026-11-30 20:00 Europe/Warsaw.
- MVP: 2026-12-02 18:30 Europe/Warsaw; depends on the prototype result.
- Supervised pilot: 2026-12-06 12:00 Europe/Warsaw.
- Shared skill: 2026-12-07 18:30 Europe/Warsaw; depends on the pilot.

The PKM initiative `build-voice-questions` tracks these work items and local pilot evidence.
