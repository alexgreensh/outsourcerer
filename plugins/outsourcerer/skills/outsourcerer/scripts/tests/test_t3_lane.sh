#!/usr/bin/env bash
# One fake server and one isolated job store. No live clients, accounts or network.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eu -o pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../outsourcerer.sh"
root="$(mktemp -d "${TMPDIR%/}/osrc-t3.XXXXXX")"
trap 'rm -rf "$root"' EXIT
export HOME="$root/home" OSRC_HOME="$root/state" PATH="$root/bin:$PATH"
export OSRC_NOTIFY=0 OSRC_MC_AUTO_OPEN=0 OSRC_HUB_NO_OPEN=1 OSRC_HEARTBEAT_DISABLED=1 OSRC_POLL=1
mkdir -p "$HOME" "$OSRC_HOME/disk-policy" "$root/bin" "$root/work"
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
cp "$here/t3_fake.py" "$root/bin/t3"
chmod +x "$root/bin/t3"
cd "$root/work"
echo ok > "$HOME/mode"
refuse() {
  if "$@" > "$root/reply" 2>&1 </dev/null; then echo "FAIL unexpected acceptance"; exit 1; fi
  if grep -q 'thread start \. ' "$HOME/calls" 2>/dev/null; then echo "FAIL dispatched"; exit 1; fi
}
for verb in run explore research edit; do
  refuse "$src" --provider t3 --spend-ok "$verb" -m codex/agent/one test
  grep -q 'only yolo' "$root/reply"
done
refuse "$src" --provider t3 yolo -m codex/agent/one test
grep -q 'spend-ok' "$root/reply"
refuse "$src" --provider t3 --spend-ok yolo -m codex/agent/one test
grep -q 'CLOUD GATE' "$root/reply"
export OSRC_CLOUD_ACK=1
refuse "$src" --provider t3 --spend-ok yolo -m missing-provider test
refuse "$src" --provider t3 --spend-ok yolo -m codex/agent/one --wait 'sk-0123456789abcdef0123456789'
grep -q 'secret' "$root/reply" || grep -qi secret "$OSRC_HOME"/jobs/*/out.log
refuse env OUTSOURCERER_DEPTH=1 "$src" --provider t3 --spend-ok yolo -m codex/agent/one test
grep -q 'recursion' "$root/reply"
"$src" exclude add agent/one >/dev/null
refuse "$src" --provider t3 --spend-ok yolo -m codex/agent/one test
grep -qi excluded "$root/reply"
"$src" exclude rm agent/one >/dev/null
echo 'PASS permissions, nesting, model, billing, cloud, secret and exclusion gates'

# Direct observations keep the slow, missing and ambiguous cases deterministic.
python3 -I - "$here/../lib" <<'PY'
from pathlib import Path
import json
import os
import sys
sys.path.insert(0, sys.argv[1])
import t3
from hub_answers import answer as save, waiting
from hub_cards import Cards, read

root = Path.home()
home = Path(os.environ["OSRC_HOME"])
cards = Cards(home)
def mode(name):
    (root / "mode").write_text(name)
def calls(prefix):
    return sum(s.startswith(prefix) for s in (root / "calls").read_text().splitlines())
def job(name, start):
    mode(start)
    path = home / "jobs" / name
    path.mkdir(parents=True)
    return path, t3.launch(path, "codex/agent/one", "private prompt")
def reply(owner):
    row = next(r for r in waiting(cards) if r["owner"] == owner)
    assert row["question"] == "Which colour?"
    save(cards, "terminal", "yes", [owner, row["id"], "--revision", row["revision"],
                                    "--note", "Blue", "--said", "Blue"])

for name, expected in [("old", "version too old"), ("offline", "no server"), ("ok", "ready")]:
    mode(name)
    assert expected in t3.doctor()
p, info = job("lost", "lost")
assert info["id"] == "owned"
assert [x["session_id"] for x in t3.external(home / "jobs")] == ["t3:foreign"]
p, info = job("unclear", "ambiguous")
assert info["phase"] == "uncertain" and "id" not in info
n = calls("thread start .")
t3.recover(p, info)
assert "id" not in info and calls("thread start .") == n
mode("steered")
t3.recover(p, info)
t3.observe(p, info, cards)
assert info["steered"] and info["phase"] == "watching"
for name in ("missing", "offline"):
    mode(name)
    t3.observe(p, info, cards)
    assert info["phase"] == "unknown"
mode("unverified")
t3.observe(p, info, cards)
assert info["phase"] == "checking" and "old turn" not in (p / "last.txt").read_text()
assert "steered in T3" in (p / "last.txt").read_text()
print("PASS doctor, uncertain launch, recovery, steering, deletion and server loss")

p, info = job("ask", "ask")
t3.observe(p, info, cards)
reply(p.name)
t3.observe(p, info, cards)
assert (root / "answer").read_text() == "Blue" and calls("thread send") == 1
t3.observe(p, info, cards)
assert info["phase"] == "checking" and not waiting(cards)
p, info = job("elsewhere", "ask")
t3.observe(p, info, cards)
reply(p.name)
mode("elsewhere")
t3.answer(p, info, cards, info["question"])
t3.observe(p, info, cards)
assert not waiting(cards) and calls("thread send") == 1
p, info = job("uncertainanswer", "send-lost")
t3.observe(p, info, cards)
reply(p.name)
t3.observe(p, info, cards)
info = read(p / "t3.json", {})
t3.observe(p, info, cards)
assert calls("thread send") == 2
t3.request_stop(p)
t3.observe(p, info, cards)
assert info["phase"] == "stop_requested"
mode("stopped")
t3.observe(p, info, cards)
assert info["phase"] == "failed" and calls("thread send") == 2
assert "Blue" not in (root / "calls").read_text()
assert "private prompt" not in (root / "calls").read_text()
print("PASS question, answer elsewhere, no replay on lost reply, stop awaits confirmation")
PY

# Exercise real job plumbing, including the normal finalizer and one receipt.
echo unverified > "$HOME/mode"
id="$("$src" --provider t3 --spend-ok bg yolo -m codex/agent/one 'private handoff')"
jd="$OSRC_HOME/jobs/$id"
for i in {1..100}; do
  if [ -s "$jd/last.txt" ] && grep -q "$id" "$OSRC_HOME/ledger.jsonl" 2>/dev/null; then break; fi
  sleep 0.2
done
[ "$(cat "$jd/status")" = 'done?' ]
grep -q 'Do not delegate through T3, Outsourcerer' "$HOME/prompt"
grep -q 'private handoff' "$HOME/prompt"
if grep -q 'private handoff' "$HOME/calls"; then exit 1; fi
"$src" status "$id" --json | jq -e '.provider == "t3" and .t3.threadId == "owned"'
got="$("$src" result "$id")"; grep -q 'T3 Code owned' <<<"$got"
got="$("$src" resume "$id")"; grep -q 'no proof' <<<"$got"
[ "$(grep -c "$id" "$OSRC_HOME/ledger.jsonl")" = 1 ]
# A deleted thread must have a way out, with a live watcher and with a dead one.
for watcher in live dead; do
  echo steered > "$HOME/mode"
  id="$("$src" --provider t3 --spend-ok bg yolo -m codex/agent/one 'left behind')"; jd="$OSRC_HOME/jobs/$id"
  for i in {1..60}; do [ "$(jq -r .phase "$jd/t3.json" 2>/dev/null)" != watching ] || break; sleep 0.5; done
  if "$src" cancel "$id" --let-go; then echo "FAIL let go of a live thread"; exit 1; fi
  [ ! -e "$jd/t3-let-go" ]
  echo missing > "$HOME/mode"
  if "$src" cancel "$id"; then echo "FAIL claimed a stop"; exit 1; fi
  if [ "$watcher" = dead ]; then
    kill -TERM "$(cat "$jd/supervisor_pid")"
    for i in {1..40}; do kill -0 "$(cat "$jd/supervisor_pid")" 2>/dev/null || break; sleep 0.25; done
  fi
  got="$("$src" cancel "$id" --let-go)"; grep -q 'may have kept running' <<<"$got"
  [ "$(cat "$jd/status")" = failed ] && grep -q t3-let-go "$jd/reason"
done
echo 'PASS let go: refused while live, honest failure with and without a watcher'
echo 'PASS supervised job, attribution, unverified completion and single receipt'
