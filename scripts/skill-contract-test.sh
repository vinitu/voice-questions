#!/usr/bin/env bash
# Static, synthetic contract checks for the shared agent skill. Live discovery
# and interview runs are separate acceptance checks because they need an agent
# CLI, a desktop, and user-reviewed answers.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR

python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

root = Path(os.environ["ROOT_DIR"])
skill_path = root / "skills/voice-questions/SKILL.md"
text = skill_path.read_text(encoding="utf-8")
readme = (root / "README.md").read_text(encoding="utf-8")

errors = []
def require(condition, message):
    if not condition:
        errors.append(message)

require(text.startswith("---\n"), "SKILL.md must start with YAML front matter")
parts = text.split("---\n", 2)
require(len(parts) == 3, "SKILL.md front matter must be closed")
if len(parts) == 3:
    metadata = {}
    for line in parts[1].splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            metadata[key.strip()] = value.strip()
    require(metadata.get("name") == "voice-questions", "skill name must be voice-questions")
    require(bool(metadata.get("description")), "skill description must be nonempty")
    require("explicitly" in metadata.get("description", ""),
            "description must limit invocation to an explicit user request")

required_skill_text = [
    "voice-questions run",
    "voice-questions resume",
    "voice-questions status",
    "schema_version",
    "session_id",
    "source_ref",
    "answer_state",
    "answer_text",
    "submitted",
    "interrupted",
    ".agents/skills/",
    ".claude/skills/",
]
# Discovery commands are documented in README; the skill itself links agents to
# the same installation contract through the required directories.
for needle in required_skill_text:
    require(needle in text or needle in readme, f"missing contract text: {needle}")

for needle in ["make check && make install", "~/.local/bin", "~/Applications",
               ".agents/skills/voice-questions", ".claude/skills/voice-questions"]:
    require(needle in readme, f"README installation is missing: {needle}")

require("/Users/" not in text, "skill must not hardcode a machine-specific home directory")
require("partial" in text and "unanswered" in text and "Do not act" in text,
        "skill must say that unanswered and skipped items are never acted on")
require("title" in text and "choice_id" in text,
        "skill must document the title and choice_id fields")
require("same task" in text, "skill must return answers to the initiating task")

questions = json.loads((root / "Examples/questions.json").read_text(encoding="utf-8"))
result = json.loads((root / "Examples/result.json").read_text(encoding="utf-8"))
require(questions["schema_version"] == 1, "example input schema must be version 1")
require(questions["locale"] == "ru-RU", "example locale must be ru-RU")
uuid.UUID(questions["session_id"])
ids = [question["id"] for question in questions["questions"]]
require(len(ids) == len(set(ids)) and all(ids), "example question IDs must be unique and nonempty")
require(result["session_id"] == questions["session_id"], "example result session must match")
require([item["question"]["id"] for item in result["items"]] == ids,
        "example result must preserve question order")
for item in result["items"]:
    require(item["question"] in questions["questions"],
            "example result must preserve the complete source question")
    require((item["answer_text"] is not None) == (item["answer_state"] == "answered"),
            "example answer_text must match answer_state")

# --- the helper script: prepare builds a valid input, summarize checks a result ---
helper = root / "skills/voice-questions/scripts/vq_batch.py"
require(helper.is_file(), "the skill must ship scripts/vq_batch.py")
require("scripts/vq_batch.py" in text, "SKILL.md must point at the helper script")

def run_helper(*args):
    return subprocess.run([sys.executable, str(helper), *args], capture_output=True, text=True)

if helper.is_file():
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        sample = [
            {"title": "Склад: продление", "prompt": "Продлить хранение?",
             "context": "Срок сегодня.", "choices": ["Продлить", "Не продлевать"],
             "source_ref": "synthetic:one"},
            {"prompt": "Нужен ли ключ?"},
            {"id": "own-id", "prompt": "Третий вопрос?"},
        ]
        (scratch / "questions.json").write_text(json.dumps(sample, ensure_ascii=False), encoding="utf-8")
        done = run_helper("prepare", str(scratch / "questions.json"), "--dir", str(scratch / "batch"))
        require(done.returncode == 0, f"prepare failed: {done.stderr}")
        if done.returncode == 0:
            info = json.loads(done.stdout)
            made = json.loads((scratch / "batch/input.json").read_text(encoding="utf-8"))
            uuid.UUID(made["session_id"])
            require(made["schema_version"] == 1 and made["locale"] == "ru-RU", "prepared input header")
            require([q["id"] for q in made["questions"]] == ["q01", "q02", "own-id"], "generated ids")
            require(made["questions"][0]["choices"] == [{"id": "c1", "label": "Продлить"},
                                                         {"id": "c2", "label": "Не продлевать"}],
                    "string choices become id and label objects")
            require(oct((scratch / "batch").stat().st_mode & 0o777) == "0o700", "batch dir is private")
            require(oct((scratch / "batch/input.json").stat().st_mode & 0o777) == "0o600", "input is private")
            require(info["session_id"] == made["session_id"], "prepare reports the session id")

            # a result: one answered from a choice, one unanswered, one cancelled
            items = [
                {"question": made["questions"][0], "answer_state": "answered",
                 "answer_text": "Продлить", "choice_id": "c1"},
                {"question": made["questions"][1], "answer_state": "unanswered", "answer_text": None},
                {"question": made["questions"][2], "answer_state": "skipped", "answer_text": None},
            ]
            result = {"schema_version": 1, "session_id": made["session_id"],
                      "status": "partial", "items": items}
            answers = scratch / "batch/answers.json"
            answers.write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")
            summary = run_helper("summarize", str(scratch / "batch"))
            require(summary.returncode == 0, f"summarize failed: {summary.stderr}")
            if summary.returncode == 0:
                report = json.loads(summary.stdout)
                require(report["status"] == "partial"
                        and report["counts"] == {"answered": 1, "skipped": 1, "unanswered": 1},
                        "summarize counts")
                require(report["items"][0]["choice_id"] == "c1"
                        and report["items"][0]["source_ref"] == "synthetic:one",
                        "summarize keeps choice_id and source_ref")

            # the app writes the session id in capitals; it is the same session
            result["session_id"] = made["session_id"].upper()
            answers.write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")
            require(run_helper("summarize", str(scratch / "batch")).returncode == 0,
                    "summarize must accept the session id in capitals")
            result["session_id"] = str(uuid.uuid4())
            answers.write_text(json.dumps(result), encoding="utf-8")
            require(run_helper("summarize", str(scratch / "batch")).returncode == 3,
                    "summarize must reject a result of another session")
            result["session_id"] = made["session_id"]
            result["items"] = [items[1], items[0], items[2]]
            answers.write_text(json.dumps(result), encoding="utf-8")
            require(run_helper("summarize", str(scratch / "batch")).returncode == 3,
                    "summarize must reject changed question order")

        for bad, why in (
            ([{"prompt": "  "}], "blank prompt"),
            ([{"prompt": "x", "title": "н" * 61}], "long title"),
            ([{"prompt": "x", "surprise": 1}], "unknown field"),
            ([{"id": "a", "prompt": "x"}, {"id": "a", "prompt": "y"}], "duplicate ids"),
            ([{"prompt": "x", "choices": ["a", ""]}], "blank choice"),
            ([], "empty list"),
        ):
            (scratch / "bad.json").write_text(json.dumps(bad), encoding="utf-8")
            require(run_helper("prepare", str(scratch / "bad.json"), "--dir", str(scratch / "bad")).returncode == 2,
                    f"prepare must reject: {why}")

if errors:
    for error in errors:
        print(f"FAIL skill contract: {error}", file=os.sys.stderr)
    raise SystemExit(1)
print("skill contract: all checks green")
PY
