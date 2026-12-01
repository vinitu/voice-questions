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

if errors:
    for error in errors:
        print(f"FAIL skill contract: {error}", file=os.sys.stderr)
    raise SystemExit(1)
print("skill contract: all checks green")
PY
