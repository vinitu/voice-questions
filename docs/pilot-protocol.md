# Supervised pilot protocol (implementation plan step 4)

Target: 2026-12-06 12:00 Europe/Warsaw. Prerequisite: the acceptance battery
([acceptance-checklist.md](acceptance-checklist.md)) passed.

## Before the pilot

- Pick the current PKM Decide batch (~15 questions max for the first supervised run) and export
  it as a version-1 session JSON with `session_id` and stable ids that map back to the PKM
  source notes. Real question text may leave the checkout only through the CLI input file kept
  outside the repository.
- Rehearse once with [Examples/acceptance-30.json](../Examples/acceptance-30.json).
- Decide where the result lands (e.g. `~/Desktop/pilot-<date>.json`) — outside the checkout.

## The run

1. `voice-questions run --input <pilot.json> --output ~/Desktop/pilot-<date>.json`
2. Answer with voice where natural; review every transcript before accepting.
3. Submit (partial is allowed; note which questions stayed unanswered and why).

## After the run — source and replay checks

- For every exported answer, verify the accepted text against what was reviewed on screen.
- For every answered item, open its `source_ref` in the PKM and confirm the source state still
  supports the answer before any follow-up action.
- Replay check: run the export against the SAME output path again (expect exit 73, no rewrite)
  and confirm no duplicate follow-up action was triggered anywhere.
- Change one source note after submission and confirm the pilot notes say "source changed after
  submission" next to that question — a stale answer must not be acted upon.

## Evidence to record

- Time from launch to submit, failures and their causes, per-question corrections.
- Whether voice or typing carried more questions; the same in the acceptance battery.
- New limitations for `docs/prototype-evidence.md`.

After the pilot passes these checks, implementation plan step 5 (the shared agent skill) is
unblocked.
