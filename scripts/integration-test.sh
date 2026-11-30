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
STORE="$WORK/store"
OUT="$WORK"
export VOICE_QUESTIONS_STORE_DIR="$STORE"
cleanup() {
    [ -z "$BG_PID" ] || { kill "$BG_PID" 2>/dev/null || true; }
    for pid_file in "$WORK/stale-app.pid" "$WORK/attach-app.pid" "$WORK/delayed-app.pid"; do
        [ ! -f "$pid_file" ] || kill "$(cat "$pid_file")" 2>/dev/null || true
    done
    find "$STORE" -name test-app.pid -type f -exec sh -c 'kill "$(cat "$1")" 2>/dev/null || true' _ {} \; 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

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
cat > "$STUB_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>VoiceQuestions</string>
<key>CFBundleIdentifier</key><string>com.example.voicequestions.integration</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleName</key><string>Voice Questions Integration Stub</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
cat > "$WORK/stubmain.swift" <<'SWIFT'
import Foundation

let args = CommandLine.arguments
if !args.contains("--session") {
    let marker = Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("stale-app.pid")
    try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(to: marker)
    Thread.sleep(forTimeInterval: 120)
    exit(0)
}
let idIndex = args.firstIndex(of: "--session").map { $0 + 1 } ?? 0
let sessionID = args.count > idIndex ? args[idIndex] : ""
let storeBase = ProcessInfo.processInfo.environment["VOICE_QUESTIONS_STORE_DIR"] ?? ""
let directory = storeBase + "/" + sessionID
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    .write(to: URL(fileURLWithPath: directory + "/app.lock"))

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
if questions.contains(where: { ($0["source_ref"] as? String) == "integration/delayed-exit" }) {
    let workDirectory = Bundle.main.bundleURL.deletingLastPathComponent()
    let marker = workDirectory.appendingPathComponent("delayed-app.pid")
    let release = workDirectory.appendingPathComponent("delayed-app-release")
    try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(to: marker)
    while !FileManager.default.fileExists(atPath: release.path) {
        Thread.sleep(forTimeInterval: 0.05)
    }
}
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
run_expect 64 "resume rejects an invalid timeout" "$CLI" resume "$SID" --timeout nope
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

# A successful run can return before the just-submitted app process exits.
# Starting another run during that short window should wait for termination.
SID_DELAY="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); d['questions'][0]['source_ref']='integration/delayed-exit'; json.dump(d, open('$WORK/delayed-exit.json','w')); print(d['session_id'])")"
run_expect 0 "run with delayed app exit" "$CLI" run --input "$WORK/delayed-exit.json" --output "$OUT/delayed-first.json"
DELAY_PID="$(cat "$WORK/delayed-app.pid")"
kill -0 "$DELAY_PID" || { echo "FAIL app exited before immediate next run" >&2; exit 1; }
SID_NEXT="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); json.dump(d, open('$WORK/next-run.json','w')); print(d['session_id'])")"
NEXT_LOG="$WORK/next-run.log"
"$CLI" run --input "$WORK/next-run.json" --output "$OUT/next-answers.json" >"$NEXT_LOG" 2>&1 &
NEXT_PID="$!"
BG_PID="$NEXT_PID"
sleep 0.2
if ! kill -0 "$NEXT_PID" 2>/dev/null; then
    cat "$NEXT_LOG" >&2
    echo "FAIL back-to-back run exited before the previous app was released" >&2
    exit 1
fi
NEXT_STATE="$("$CLI" status "$SID_NEXT" | python3 -c "import json,sys; print(json.load(sys.stdin)['state'])")"
if [ "$NEXT_STATE" != "waiting" ]; then
    cat "$NEXT_LOG" >&2
    echo "FAIL back-to-back run did not wait for the previous app: $NEXT_STATE" >&2
    exit 1
fi
touch "$WORK/delayed-app-release"
if ! wait "$NEXT_PID"; then
    BG_PID=""
    cat "$NEXT_LOG" >&2
    echo "FAIL back-to-back run failed after previous app exited" >&2
    exit 1
fi
BG_PID=""
echo "ok run while previous app exits"
echo "ok back-to-back run waits for app termination"

run_expect 73 "repeat run refused" "$CLI" run --input "$WORK/questions.json" --output "$OUT/x.json"
run_expect 73 "resume with existing output refused" "$CLI" resume "$SID"

rm "$OUT/final.json"
run_expect 0 "resume re-exports committed result" "$CLI" resume "$SID"
[ -f "$OUT/final.json" ] || { echo "FAIL resume exported nothing" >&2; exit 1; }
echo "ok resume re-export wrote the file"

# A stale process with the same bundle identifier cannot accept a new
# --session argument from LaunchServices. The CLI must detect it before open.
open -a "$STUB_APP"
for _ in $(seq 1 100); do
    [ -f "$WORK/stale-app.pid" ] && break
    sleep 0.1
done
if [ ! -f "$WORK/stale-app.pid" ]; then
    echo "FAIL stale app process did not start" >&2
    exit 1
fi
SID_STALE="$(python3 - "$WORK/questions.json" "$WORK/stale.json" <<'PYEOF'
import json, sys, uuid
doc = json.load(open(sys.argv[1]))
doc["session_id"] = str(uuid.uuid4())
json.dump(doc, open(sys.argv[2], "w"))
print(doc["session_id"])
PYEOF
)"
run_expect 69 "stale running app rejected before launch" \
    "$CLI" run --input "$WORK/stale.json" --output "$OUT/stale-answers.json"
run_expect 66 "stale app rejection removes empty session" "$CLI" status "$SID_STALE"
kill "$(cat "$WORK/stale-app.pid")" 2>/dev/null || true
rm -f "$WORK/stale-app.pid"
echo "ok stale app does not swallow session arguments"

# fresh session: timeout path; the test app attaches and then waits without submitting.
SID2="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); json.dump(d, open('$WORK/q2.json','w')); print(d['session_id'])")"
SLOW_APP_BUNDLE="$WORK/slow.app"
SLOW_APP="$SLOW_APP_BUNDLE/Contents/MacOS/VoiceQuestions"
mkdir -p "$(dirname "$SLOW_APP")"
cp "$STUB_APP/Contents/Info.plist" "$SLOW_APP_BUNDLE/Contents/Info.plist"
python3 - "$SLOW_APP_BUNDLE/Contents/Info.plist" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("com.example.voicequestions.integration", "com.example.voicequestions.integration.slow"))
PYEOF
cat > "$WORK/slowmain.swift" <<'SWIFT'
import Foundation
let args = CommandLine.arguments
let i = args.firstIndex(of: "--session")! + 1
let id = args[i]
let base = ProcessInfo.processInfo.environment["VOICE_QUESTIONS_STORE_DIR"]!
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    .write(to: URL(fileURLWithPath: base + "/" + id + "/app.lock"))
let directory = URL(fileURLWithPath: base + "/" + id)
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    .write(to: directory.appendingPathComponent("test-app.pid"))
Thread.sleep(forTimeInterval: 120)
SWIFT
swiftc -suppress-warnings -o "$SLOW_APP" "$WORK/slowmain.swift"

run_expect 75 "run timeout" env VOICE_QUESTIONS_APP_BUNDLE="$SLOW_APP_BUNDLE" "$CLI" run --input "$WORK/q2.json" --output "$OUT/slow.json" --timeout 2
run_expect 0 "status after timeout exists" "$CLI" status "$SID2"
STATE="$(VOICE_QUESTIONS_STORE_DIR="$STORE" "$CLI" status "$SID2" | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")"
if [ "$STATE" != "drafting" ]; then echo "FAIL state after timeout: $STATE" >&2; exit 1; fi
echo "ok status reports the attached app after timeout"
APP_PID="$(cat "$STORE/$SID2/test-app.pid")"
kill -0 "$APP_PID" || { echo "FAIL synthetic app exited before the cancel check" >&2; exit 1; }

# A second waiter attaches to the already-open app without launching another
# process. Its signal handler must preserve the resumable session.
"$CLI" resume "$SID2" --timeout 60 >"$WORK/resume-live.log" 2>&1 &
BG_PID="$!"
for _ in $(seq 1 350); do
    [ -f "$STORE/$SID2/wait.lock" ] \
        && [ "$(cat "$STORE/$SID2/wait.lock")" = "$BG_PID" ] && break
    sleep 0.1
done
if [ ! -f "$STORE/$SID2/wait.lock" ] \
    || [ "$(cat "$STORE/$SID2/wait.lock")" != "$BG_PID" ]; then
    echo "FAIL resume did not attach to the existing app" >&2
    cat "$WORK/resume-live.log" >&2
    exit 1
fi
sleep 0.2
run_expect 73 "parallel resume waiter refused" "$CLI" resume "$SID2" --timeout 1
kill -TERM "$BG_PID"
wait "$BG_PID" 2>/dev/null || RC=$?
BG_PID=""
RC="${RC:-0}"
if [ "$RC" != "130" ]; then echo "FAIL cancel: expected 130, got $RC" >&2; exit 1; fi
echo "ok launcher cancel leaves the session resumable"
kill "$(cat "$STORE/$SID2/test-app.pid")" 2>/dev/null || true
STATE="$(VOICE_QUESTIONS_STORE_DIR="$STORE" "$CLI" status "$SID2" | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")"
if [ "$STATE" != "waiting" ]; then echo "FAIL state after cancel: $STATE" >&2; exit 1; fi
echo "ok cancelled session still resumable"

# A drafting record with only a dead app lock represents a closed interview.
# resume must reclaim it, reopen the app, and preserve the original destination.
python3 - "$STORE/$SID2" <<'PYEOF'
import json, pathlib, sys
directory = pathlib.Path(sys.argv[1])
record_path = directory / "session.json"
record = json.loads(record_path.read_text())
record["state"] = "drafting"
record_path.write_text(json.dumps(record))
(directory / "app.lock").write_text("99999999\n")
PYEOF
run_expect 69 "resume launch failure keeps the draft" \
    env VOICE_QUESTIONS_APP_BUNDLE=/nonexistent.app \
    "$CLI" resume "$SID2" --timeout 1
[ -f "$STORE/$SID2/draft.json" ] || { echo "FAIL closed draft was lost after launch failure" >&2; exit 1; }
[ ! -e "$OUT/slow.json" ] || { echo "FAIL launch failure wrote an output file" >&2; exit 1; }
echo "ok resume launch failure preserves state without output"
run_expect 0 "resume reopens a closed drafting session" \
    env VOICE_QUESTIONS_APP_BUNDLE="$WORK/stub.app" \
    "$CLI" resume "$SID2" --timeout 10
python3 - "$OUT/slow.json" <<'PYEOF'
import json, sys
result = json.load(open(sys.argv[1]))
assert result["status"] == "partial", result["status"]
assert len(result["items"]) == 12
print("ok closed draft resumes to original output")
PYEOF

# Cancel while LaunchServices has opened an app that never attaches. The
# signal handler must be active before the attach poll and release wait.lock.
ATTACH_APP_BUNDLE="$WORK/attach.app"
ATTACH_APP="$ATTACH_APP_BUNDLE/Contents/MacOS/VoiceQuestions"
mkdir -p "$(dirname "$ATTACH_APP")"
cp "$STUB_APP/Contents/Info.plist" "$ATTACH_APP_BUNDLE/Contents/Info.plist"
python3 - "$ATTACH_APP_BUNDLE/Contents/Info.plist" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("com.example.voicequestions.integration", "com.example.voicequestions.integration.attach"))
PYEOF
cat > "$WORK/attachmain.swift" <<'SWIFT'
import Foundation
let marker = Bundle.main.bundleURL.deletingLastPathComponent()
    .appendingPathComponent("attach-app.pid")
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(to: marker)
Thread.sleep(forTimeInterval: 120)
SWIFT
swiftc -suppress-warnings -o "$ATTACH_APP" "$WORK/attachmain.swift"
SID_ATTACH="$(python3 - "$WORK/questions.json" "$WORK/attach.json" <<'PYEOF'
import json, sys, uuid
doc = json.load(open(sys.argv[1]))
doc["session_id"] = str(uuid.uuid4())
json.dump(doc, open(sys.argv[2], "w"))
print(doc["session_id"])
PYEOF
)"
env VOICE_QUESTIONS_APP_BUNDLE="$ATTACH_APP_BUNDLE" \
    "$CLI" run --input "$WORK/attach.json" --output "$OUT/attach-answers.json" --timeout 60 \
    >"$WORK/attach-cancel.log" 2>&1 &
BG_PID="$!"
for _ in $(seq 1 350); do
    [ -f "$WORK/attach-app.pid" ] \
        && [ -f "$STORE/$SID_ATTACH/wait.lock" ] \
        && [ "$(cat "$STORE/$SID_ATTACH/wait.lock")" = "$BG_PID" ] && break
    sleep 0.1
done
if [ ! -f "$WORK/attach-app.pid" ] \
    || [ ! -f "$STORE/$SID_ATTACH/wait.lock" ] \
    || [ "$(cat "$STORE/$SID_ATTACH/wait.lock")" != "$BG_PID" ]; then
    echo "FAIL CLI did not reach the LaunchServices attachment wait" >&2
    cat "$WORK/attach-cancel.log" >&2
    exit 1
fi
kill -TERM "$BG_PID"
RC=0
wait "$BG_PID" 2>/dev/null || RC=$?
BG_PID=""
if [ "$RC" != "130" ]; then
    echo "FAIL attach cancel: expected 130, got $RC" >&2
    cat "$WORK/attach-cancel.log" >&2
    exit 1
fi
grep -q "Cancelled before the session" "$WORK/attach-cancel.log" \
    || { echo "FAIL attach cancellation message missing" >&2; cat "$WORK/attach-cancel.log" >&2; exit 1; }
[ -f "$STORE/$SID_ATTACH/session.json" ] \
    || { echo "FAIL attach cancellation discarded the session" >&2; exit 1; }
[ ! -e "$STORE/$SID_ATTACH/wait.lock" ] \
    || { echo "FAIL attach cancellation kept the wait lock" >&2; exit 1; }
[ ! -e "$OUT/attach-answers.json" ] \
    || { echo "FAIL attach cancellation wrote an output file" >&2; exit 1; }
kill "$(cat "$WORK/attach-app.pid")" 2>/dev/null || true
rm -f "$WORK/attach-app.pid"
echo "ok cancel during app attachment preserves the session and releases waiter"

echo "integration: all scenarios green"
