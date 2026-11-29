#!/bin/bash
# Hermetic CLI integration test: runs against a temporary store through
# VOICE_QUESTIONS_STORE_DIR with a stub app, so no user data is touched.
# Usage: scripts/integration-test.sh <path-to-voice-questions>
set -eu

CLI="$1"
[ -x "$CLI" ] || { echo "cli not executable: $CLI"; exit 1; }

BG_PID=""
WORK="$(mktemp -d -t vq-integration.XXXXXX)"
export WORK
trap '[ -z "$BG_PID" ] || { kill "$BG_PID" 2>/dev/null || true; }; rm -rf "$WORK"' EXIT
STORE="$WORK/store"
OUT="$WORK"
export VOICE_QUESTIONS_STORE_DIR="$STORE"

run_expect() { # expected-exit label command...
    local expected="$1"; shift
    local label="$1"; shift
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    if [ "$expected" != "$rc" ]; then
        echo "FAIL $label: expected exit $expected, got $rc" >&2
        exit 1
    fi
    echo "ok $label"
}

# stub app: a real Mach-O (LaunchServices refuses script bundles), compiled
# once per run. Consumes --session <id>, marks the session complete with a
# valid partial result.
STUB_APP="$WORK/stub.app"
STUB="$STUB_APP/Contents/MacOS/VoiceQuestions"
mkdir -p "$(dirname "$STUB")"
cat > "$WORK/stubmain.swift" <<'SWIFT'
import Foundation

let args = CommandLine.arguments
let idIndex = args.firstIndex(of: "--session").map { $0 + 1 } ?? 0
let sessionID = args.count > idIndex ? args[idIndex] : ""
let storeBase = ProcessInfo.processInfo.environment["STORE_BASE"] ?? ""
let directory = storeBase + "/" + sessionID

let inputURL = URL(fileURLWithPath: directory + "/input.json")
let inputData = try! Data(contentsOf: inputURL)
let input = try! JSONSerialization.jsonObject(with: inputData) as! [String: Any]
let questions = input["questions"] as! [[String: Any]]
let half = questions.count / 2

var items: [[String: Any]] = []
for (index, question) in questions.enumerated() {
    var item: [String: Any] = ["question": question]
    if index < half {
        item["answer_state"] = "answered"
        item["answer_text"] = "отвеченный \(index + 1)"
    } else {
        item["answer_state"] = "unanswered"
        item["answer_text"] = NSNull()
    }
    items.append(item)
}

let result: [String: Any] = [
    "schema_version": 1,
    "session_id": sessionID,
    "status": "partial",
    "items": items,
]
let resultData = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
try! resultData.write(to: URL(fileURLWithPath: directory + "/result.json"))

let recordURL = URL(fileURLWithPath: directory + "/session.json")
var record = try! JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as! [String: Any]
record["state"] = "complete"
record["result_status"] = "partial"
record["updated_at_unix"] = Date().timeIntervalSince1970
let recordData = try! JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted])
try! recordData.write(to: recordURL)
SWIFT
swiftc -suppress-warnings -o "$STUB" "$WORK/stubmain.swift" \
    || { echo "stub compile failed"; exit 1; }

export STORE_BASE="$STORE" VOICE_QUESTIONS_APP_BUNDLE="$WORK/stub.app"

python3 - "$WORK" <<'PYEOF'
import json, uuid, sys
work = sys.argv[1]
def question(i, kind):
    q = {"id": f"iq{i:02d}", "prompt": f"Интеграционный вопрос {i}"}
    if kind == "choice":
        q["choices"] = [{"id": "a", "label": "Первый"}, {"id": "b", "label": "Второй"}]
    if i % 3 == 0:
        q["source_ref"] = f"integration/{i}"
    return q
doc = {"schema_version": 1, "session_id": str(uuid.uuid4()), "locale": "ru-RU",
       "questions": [question(i, "choice") for i in range(1, 13)]}
json.dump(doc, open(f"{work}/questions.json", "w"), ensure_ascii=False)
PYEOF
SID="$(python3 -c "import json; print(json.load(open('$WORK/questions.json'))['session_id'])")"

run_expect 66 "status unknown session" "$CLI" status 00000000-0000-0000-0000-000000000000
run_expect 64 "status malformed id" "$CLI" status not-a-uuid
run_expect 66 "run missing input" "$CLI" run --input "$WORK/nope.json" --output "$OUT/a.json"

printf '{"schema_version":9}' > "$WORK/bad.json"
run_expect 65 "run unsupported schema" "$CLI" run --input "$WORK/bad.json" --output "$OUT/b.json"

echo stale > "$OUT/c.json"
run_expect 73 "run refuses existing output" "$CLI" run --input "$WORK/questions.json" --output "$OUT/c.json"
rm "$OUT/c.json"

run_expect 69 "run without app" env VOICE_QUESTIONS_APP_BUNDLE=/nonexistent.app "$CLI" run --input "$WORK/questions.json" --output "$OUT/d.json"
COUNT="$(find "$STORE" -name session.json 2>/dev/null | wc -l | tr -d ' ')"
if [ "$COUNT" != "0" ]; then echo "FAIL launch failure left $COUNT sessions" >&2; exit 1; fi
echo "ok launch failure leaves no session"

run_expect 0 "run happy path" "$CLI" run --input "$WORK/questions.json" --output "$OUT/final.json"
python3 - "$OUT/final.json" <<'PYEOF'
import json, sys
result = json.load(open(sys.argv[1]))
items = result["items"]
assert result["status"] == "partial", result["status"]
assert len(items) == 12
assert items[0]["answer_text"].startswith("отвеченный"), items[0]["answer_text"]
assert items[0]["answer_state"] == "answered"
assert items[-1]["answer_state"] == "unanswered" and items[-1]["answer_text"] is None
assert items[2]["question"].get("source_ref") == "integration/3"
print("ok result binding preserved")
PYEOF

run_expect 73 "repeat run refused" "$CLI" run --input "$WORK/questions.json" --output "$OUT/x.json"
run_expect 73 "resume with existing output refused" "$CLI" resume "$SID"

rm "$OUT/final.json"
run_expect 0 "resume re-exports committed result" "$CLI" resume "$SID"
[ -f "$OUT/final.json" ] || { echo "FAIL resume exported nothing" >&2; exit 1; }
echo "ok resume re-export wrote the file"

# fresh session: timeout path
SID2="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); json.dump(d, open('$WORK/q2.json','w')); print(d['session_id'])")"
SLOW_APP="$WORK/slow.app/Contents/MacOS/VoiceQuestions"
mkdir -p "$(dirname "$SLOW_APP")"
printf '#!/bin/sh\nsleep 30\n' > "$SLOW_APP"; chmod +x "$SLOW_APP"

run_expect 75 "run timeout" env VOICE_QUESTIONS_APP_BUNDLE="$WORK/slow.app" "$CLI" run --input "$WORK/q2.json" --output "$OUT/slow.json" --timeout 2
run_expect 0 "status after timeout exists" "$CLI" status "$SID2"
STATE="$(VOICE_QUESTIONS_STORE_DIR="$STORE" "$CLI" status "$SID2" | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")"
if [ "$STATE" != "waiting" ]; then echo "FAIL state after timeout: $STATE" >&2; exit 1; fi
echo "ok status waiting after timeout"

# second writer guard and cancel recovery on a live session
SID3="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); json.dump(d, open('$WORK/q3.json','w')); print(d['session_id'])")"
VOICE_QUESTIONS_APP_BUNDLE="$WORK/slow.app" "$CLI" run \
    --input "$WORK/q3.json" --output "$OUT/live.json" --timeout 60 >/dev/null 2>&1 &
BG_PID="$!"
sleep 2
run_expect 73 "second writer refused on live session" "$CLI" run --input "$WORK/q3.json" --output "$OUT/other2.json"
kill -INT "$BG_PID"
wait "$BG_PID" 2>/dev/null || RC=$?
RC="${RC:-0}"
if [ "$RC" != "130" ]; then echo "FAIL cancel: expected 130, got $RC" >&2; exit 1; fi
echo "ok launcher cancel leaves the session resumable"
STATE="$(VOICE_QUESTIONS_STORE_DIR="$STORE" "$CLI" status "$SID3" | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")"
if [ "$STATE" != "waiting" ]; then echo "FAIL state after cancel: $STATE" >&2; exit 1; fi
echo "ok cancelled session still resumable"

echo "integration: all scenarios green"
