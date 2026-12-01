#!/usr/bin/env python3
"""Helpers for the voice-questions skill (standard library only).

  vq_batch.py prepare QUESTIONS.json [--dir DIR]
      Build the version-1 input file from a simple list of questions, in a new
      private directory, and print where everything is.

  vq_batch.py summarize DIR
      Check the result file of a finished interview against its input and print
      a compact summary of the answers.

Both commands print one JSON document on stdout. A failure prints
{"error": "..."} on stderr and exits non-zero: 2 for bad arguments or input,
3 when a result does not match its input.
"""
import argparse
import json
import os
import sys
import tempfile
import uuid
from pathlib import Path

SCHEMA_VERSION = 1
LOCALE = "ru-RU"
MAX_QUESTIONS = 200
MAX_CHOICES = 30
MAX_TITLE_CHARS = 60
QUESTION_KEYS = {"id", "title", "prompt", "context", "choices", "source_ref"}


def fail(message, code=2):
    print(json.dumps({"error": message}, ensure_ascii=False), file=sys.stderr)
    raise SystemExit(code)


def text_field(raw, key, index, required=False):
    value = raw.get(key)
    if value is None:
        if required:
            fail(f"question {index}: '{key}' is required")
        return None
    if not isinstance(value, str) or not value.strip():
        fail(f"question {index}: '{key}' must be a nonblank string")
    return value.strip()


def build_choices(raw, index):
    choices = raw.get("choices")
    if choices is None:
        return None
    if not isinstance(choices, list) or not choices:
        fail(f"question {index}: 'choices' must be a nonempty list")
    if len(choices) > MAX_CHOICES:
        fail(f"question {index}: at most {MAX_CHOICES} choices")
    built, seen = [], set()
    for number, item in enumerate(choices, start=1):
        if isinstance(item, str):
            choice = {"id": f"c{number}", "label": item.strip()}
        elif isinstance(item, dict) and set(item) == {"id", "label"}:
            choice = {"id": str(item["id"]).strip(), "label": str(item["label"]).strip()}
        else:
            fail(f"question {index}: a choice is a string or an object with id and label")
        if not choice["id"] or not choice["label"]:
            fail(f"question {index}: a choice has an empty id or label")
        if choice["id"] in seen:
            fail(f"question {index}: choice id '{choice['id']}' appears twice")
        seen.add(choice["id"])
        built.append(choice)
    return built


def build_question(index, raw):
    if not isinstance(raw, dict):
        fail(f"question {index}: must be an object")
    unknown = sorted(set(raw) - QUESTION_KEYS)
    if unknown:
        fail(f"question {index}: unknown fields {', '.join(unknown)}")
    question = {"id": text_field(raw, "id", index) or f"q{index:02d}"}
    title = text_field(raw, "title", index)
    if title:
        if len(title) > MAX_TITLE_CHARS:
            fail(f"question {index}: the title is {len(title)} characters; "
                 f"keep it under {MAX_TITLE_CHARS}, 40 is better")
        question["title"] = title
    question["prompt"] = text_field(raw, "prompt", index, required=True)
    context = text_field(raw, "context", index)
    if context:
        question["context"] = context
    choices = build_choices(raw, index)
    if choices:
        question["choices"] = choices
    source_ref = text_field(raw, "source_ref", index)
    if source_ref:
        question["source_ref"] = source_ref
    return question


def same_session(left, right):
    """Session ids are UUIDs: the app writes them in capitals, so compare the values."""
    try:
        return uuid.UUID(str(left)) == uuid.UUID(str(right))
    except ValueError:
        return False


def write_private(path, content):
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    descriptor = os.open(path, flags, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        handle.write(content)


def prepare(args):
    try:
        raw = json.loads(Path(args.questions).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read the questions file: {error}")
    if isinstance(raw, dict) and isinstance(raw.get("questions"), list):
        raw = raw["questions"]
    if not isinstance(raw, list) or not raw:
        fail("the questions file must hold a nonempty JSON list")
    if len(raw) > MAX_QUESTIONS:
        fail(f"at most {MAX_QUESTIONS} questions in one batch")

    questions = [build_question(number, item) for number, item in enumerate(raw, start=1)]
    ids = [question["id"] for question in questions]
    if len(ids) != len(set(ids)):
        fail("question ids must be unique")

    if args.dir:
        directory = Path(args.dir)
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    else:
        directory = Path(tempfile.mkdtemp(prefix="voice-questions.", dir=os.environ.get("TMPDIR") or None))
    os.chmod(directory, 0o700)
    input_path, output_path = directory / "input.json", directory / "answers.json"
    if output_path.exists():
        fail("answers.json already exists in that directory; use a new one")

    session_id = str(uuid.uuid4())
    payload = {"schema_version": SCHEMA_VERSION, "session_id": session_id,
               "locale": LOCALE, "questions": questions}
    write_private(input_path, json.dumps(payload, ensure_ascii=False, indent=2))
    print(json.dumps({"dir": str(directory), "session_id": session_id,
                      "input": str(input_path), "output": str(output_path),
                      "questions": len(questions)}, ensure_ascii=False))


def summarize(args):
    directory = Path(args.dir)
    try:
        source = json.loads((directory / "input.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read input.json: {error}")
    answers_path = directory / "answers.json"
    if not answers_path.exists():
        fail("answers.json does not exist: the interview was not sent yet")
    try:
        result = json.loads(answers_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as error:
        fail(f"answers.json is not valid JSON: {error}", 3)

    if result.get("schema_version") != SCHEMA_VERSION:
        fail("the result has an unsupported schema_version", 3)
    if not same_session(result.get("session_id"), source.get("session_id")):
        fail("the result belongs to another session", 3)
    status = result.get("status")
    if status not in ("submitted", "partial"):
        fail(f"unexpected result status {status!r}", 3)
    items = result.get("items")
    if not isinstance(items, list):
        fail("the result has no items", 3)
    expected = [question["id"] for question in source["questions"]]
    if [item.get("question", {}).get("id") for item in items] != expected:
        fail("the result items do not keep the input question ids and order", 3)

    counts = {"answered": 0, "skipped": 0, "unanswered": 0}
    summary = []
    for item in items:
        state = item.get("answer_state")
        if state not in counts:
            fail(f"unknown answer_state {state!r}", 3)
        text = item.get("answer_text")
        if (text is not None) != (state == "answered"):
            fail("answer_text must be present exactly for answered items", 3)
        counts[state] += 1
        question = item["question"]
        entry = {"id": question["id"], "title": question.get("title") or question["prompt"],
                 "state": state, "answer": text}
        if item.get("choice_id"):
            entry["choice_id"] = item["choice_id"]
        if question.get("source_ref"):
            entry["source_ref"] = question["source_ref"]
        summary.append(entry)
    print(json.dumps({"status": status, "counts": counts, "items": summary},
                     ensure_ascii=False, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    prepare_parser = sub.add_parser("prepare")
    prepare_parser.add_argument("questions")
    prepare_parser.add_argument("--dir")
    prepare_parser.set_defaults(run=prepare)
    summarize_parser = sub.add_parser("summarize")
    summarize_parser.add_argument("dir")
    summarize_parser.set_defaults(run=summarize)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
