"""A card never outlives its session: each way a session can end, move on or come back."""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
import hub_life as life
from hub_cards import Cards
from hub_facts import facts

NOW, HOUR, DAY = 1_800_000_000, 3600, 86400


def iso(at):
    return datetime.fromtimestamp(at, timezone.utc).isoformat()


def card(state="gone", last=NOW - 6 * DAY, said=0, asked=NOW - 5 * DAY, **more):
    p = {"id": "s1", "name": "Old name", "status": "building", "pct": 40, "next": "Ship", "reportedAt": iso(min(last, NOW - HOUR)),
         "orchestrators": [{"id": "s1", "state": state, "lastAt": last, "saidAt": said, "name": "New name"}],
         "decisions": [{"id": "D1", "q": "Go?", "askedAt": iso(asked)}],
         "lanes": [{"id": "a", "status": "Building"}, {"id": "b", "status": "Done", "attention": "finished"}]}
    return dict(p, **more)


class Life(unittest.TestCase):
    def left(self, p):
        return life.settle(p, NOW)["decisions"][0].get("left")

    def test_ended_session_takes_its_question_and_rows_along(self):
        p = life.settle(card(), NOW)
        self.assertEqual((p["life"], p["decisions"][0]["left"]), ("left", "ended"))
        self.assertEqual([r["attention"] for r in p["lanes"]], ["waiting", "finished"])

    def test_a_crash_keeps_the_question_for_a_day(self):
        p = life.settle(card(last=NOW - 3 * HOUR, asked=NOW - 4 * HOUR), NOW)
        self.assertEqual((p["life"], p["decisions"][0].get("left")), ("closed", None))

    def test_talking_settles_a_question_until_it_is_asked_again(self):
        live = dict(state="idle", last=NOW - HOUR, asked=NOW - 5 * HOUR)
        self.assertEqual(self.left(card(said=NOW - 2 * HOUR, **live)), "talked")
        self.assertIsNone(self.left(card(said=NOW - HOUR // 2, **live)))      # its hour to ask again
        self.assertIsNone(self.left(card(said=NOW - 6 * HOUR, **live)))       # asked after the talk
        again = card(said=NOW - 2 * HOUR, **live)
        again["decisions"][0]["confirmedAt"] = iso(NOW - HOUR)
        self.assertIsNone(self.left(again))

    def test_more_talk_does_not_reopen_a_settled_question(self):
        live = dict(state="idle", last=NOW, asked=NOW - 5 * HOUR)
        p = card(said=NOW - 10, **live)
        p["decisions"][0]["saidAt"] = NOW - 2 * HOUR
        self.assertEqual(self.left(p), "talked")
        self.assertEqual(life.settle(p, NOW)["decisions"][0]["leftAt"], NOW - 2 * HOUR)

    def test_a_crash_right_after_talking_keeps_the_hour(self):
        self.assertIsNone(self.left(card(last=NOW - 10, asked=NOW - HOUR, said=NOW - 10)))
        self.assertEqual(self.left(card(last=NOW - 2 * HOUR, asked=NOW - 3 * HOUR, said=NOW - 2 * HOUR)), "talked")

    def test_a_waiting_prompt_outlives_its_session(self):
        prompt = {"id": "w", "attention": "approval", "ask": "owner", "activeAt": NOW - 7 * DAY, "session": "w"}
        p = life.settle(card(last=NOW - 8 * DAY, lanes=[prompt, {"id": "a", "status": "Building"}]), NOW)
        self.assertEqual((p["life"], p["lanes"][0], p["lanes"][1]["attention"]), ("closed", prompt, "waiting"))
        for over in (dict(prompt, ended=True), dict(prompt, ask="lead")):
            self.assertIsNone(life.settle(card(last=NOW - 8 * DAY, lanes=[over]), NOW))
        self.assertIsNone(life.settle(card(last=NOW - 20 * DAY, lanes=[dict(prompt, activeAt=NOW - 19 * DAY)],
                                           status="shipped", shippedAt=iso(NOW - 18 * DAY)), NOW))

    def test_a_resumed_session_brings_its_question_back(self):
        old = life.settle(card(), NOW)
        old["orchestrators"][0].update(state="idle", lastAt=NOW)
        back = life.settle(old, NOW)
        self.assertEqual((back["life"], back["decisions"][0].get("left")), ("live", None))

    def test_a_session_that_moved_on_drops_its_old_plan(self):
        p = life.settle(card("working", NOW, reportedAt=iso(NOW - 3 * DAY)), NOW)
        self.assertTrue(p["movedOn"])
        self.assertEqual(p["name"], "New name")
        self.assertFalse({"pct", "next", "eta"} & set(p))

    def test_leaves_the_page_after_a_week(self):
        self.assertIsNone(life.settle(card(last=NOW - 8 * DAY), NOW))
        self.assertIsNotNone(life.settle(card(last=NOW - 8 * DAY, exportError="unreadable"), NOW))

    def test_moving_a_card_back_keeps_it_for_a_week(self):
        old = card(last=NOW - 8 * DAY)
        self.assertIsNotNone(life.settle(dict(old, restoredAt=iso(NOW - DAY)), NOW))
        self.assertIsNone(life.settle(dict(old, restoredAt=iso(NOW - 8 * DAY)), NOW))

    def test_a_report_is_a_sign_of_life(self):
        p = life.settle(card(last=0, reportedAt=iso(NOW - HOUR)), NOW)
        self.assertEqual((p["life"], p["decisions"][0].get("left")), ("closed", None))

    def test_a_session_without_a_trace_is_as_recent_as_its_work(self):
        row = {"id": "a", "status": "Done", "attention": "finished"}
        fresh = card(last=0, reportedAt=None, lanes=[dict(row, activeAt=NOW - HOUR)])
        self.assertEqual(life.settle(fresh, NOW)["life"], "closed")
        self.assertNotIn("life", life.settle(card(last=0, reportedAt=None, lanes=[row]), NOW))
        self.assertIsNone(life.settle(card(last=0, reportedAt=None, lanes=[dict(row, activeAt=NOW - 8 * DAY)]), NOW))

    def test_running_job_keeps_a_card_live(self):
        self.assertEqual(life.settle(card(liveLanes=1), NOW)["life"], "live")

    def test_an_unknown_session_changes_nothing(self):
        p = card(orchestrators=[])
        self.assertEqual(life.settle(p, NOW), p)

    def test_no_clock_cannot_end_a_question(self):
        p = card(last=0, reportedAt=None, lanes=[], asked=NOW - 60)
        self.assertEqual(life.life(p, NOW), "")
        with tempfile.TemporaryDirectory() as home:
            deck = Cards(home).deck({"projects": [p]})
            self.assertEqual(facts(deck, NOW)["projects"][0]["counts"]["decide"], 1)

    def test_reminder_uses_first_reply_after_waking_across_exports(self):
        now = int(time.time())
        with tempfile.TemporaryDirectory() as home:
            cards = Cards(home)
            cards.folder.mkdir(parents=True)
            cards.path("cards", "s1").write_text(json.dumps({"reminders": {
                "D1": {"thread": "go?", "until": iso(now - 3 * HOUR)}}}), encoding="utf-8")
            os.mkdir(os.path.join(home, "project"))
            path = os.path.join(home, "project", "s1.jsonl")
            def export(asked):
                doc = dict(generated_at=now, projects=[card("idle", now, asked=asked)])
                cmd = [sys.executable, "-IB", os.path.join(os.path.dirname(life.__file__), "hub_facts.py"), home]
                env = dict(os.environ, OSRC_CLAUDE_PROJECTS_DIR=home, OSRC_CLAUDE_SESSIONS_DIR=home)
                return json.loads(subprocess.check_output(cmd, input=json.dumps(doc).encode(), env=env))

            for when in (now - 4 * HOUR, now - 2 * HOUR, now - 10):
                with open(path, "a", encoding="utf-8") as f:
                    print(json.dumps(dict(type="user", timestamp=iso(when), message=dict(content="reply"))), file=f)
                doc = export(now - 5 * HOUR)
                for name, shown in (("deck", cards.deck(doc)), ("export", doc)):
                    with self.subTest(view=name, reply=when):
                        row = shown["projects"][0]["decisions"][0]
                        self.assertEqual(row.get("leftAt"), None if when == now - 4 * HOUR else now - 2 * HOUR)
            fresh = export(now - HOUR)
            self.assertEqual(fresh["projects"][0]["counts"]["decide"], 1)

    def test_chat_beyond_eight_megabytes_keeps_the_first_reply(self):
        with tempfile.TemporaryDirectory() as home:
            os.mkdir(os.path.join(home, "project"))
            with open(os.path.join(home, "project", "s1.jsonl"), "w", encoding="utf-8") as f:
                for when in (NOW - 2 * HOUR, NOW - 10):
                    print(json.dumps(dict(type="user", timestamp=iso(when), message=dict(content="yes"))), file=f)
                    if when != NOW - 10:
                        for _ in range(9):
                            print(json.dumps(dict(type="assistant", text="x" * life.CHUNK)), file=f)
            p = card("idle", NOW)
            life.observe({"projects": [p]}, home, home)
            self.assertEqual(self.left(p), "talked")

    def test_shipped_report_clears_old_prompts_even_when_status_changed(self):
        prompt = dict(attention="approval", ask="owner", activeAt=NOW - 12 * DAY)
        p = card(last=NOW - 10 * DAY, reported={"status": "shipped"}, shippedAt=iso(NOW - 9 * DAY),
                 jobsWaiting=[prompt])
        self.assertIsNone(life.settle(p, NOW))
        self.assertEqual(life.settle(dict(p, restoredAt=iso(NOW - DAY)), NOW)["life"], "closed")

    def test_running_work_does_not_reopen_pre_shipment_approvals(self):
        p = card(liveLanes=1, reported={"status": "shipped"}, shippedAt=iso(NOW - DAY), decisions=[],
                 jobsWaiting=[dict(attention="approval", ask="owner", activeAt=NOW - DAY + delta)
                              for delta in (-1, 0, 1)])
        shown = facts({"projects": [p]}, NOW)["projects"][0]
        self.assertEqual(shown["counts"]["decide"], 1)
        self.assertEqual([r["ask"] for r in shown["jobsWaiting"]], ["lead", "lead", "owner"])
        restored = dict(shown, restoredAt=iso(NOW - 30))
        self.assertEqual(facts({"projects": [restored]}, NOW)["projects"][0]["counts"]["decide"], 3)

    def test_millisecond_prompt_is_kept_and_counted_after_shipment(self):
        p = card(last=NOW - 10 * DAY, reported={"status": "shipped"}, shippedAt=iso(NOW - 9 * DAY),
                 jobsWaiting=[dict(attention="approval", ask="owner", activeAt=(NOW - 8 * DAY) * 1000)])
        shown = facts({"projects": [p]}, NOW)["projects"][0]
        self.assertEqual((shown["life"], shown["counts"]["decide"]), ("closed", 1))

    def test_loose_runs_leave_after_a_day(self):
        run = {"id": "j", "state": "question", "attention": "question", "activeAt": NOW - 2 * DAY}
        self.assertIsNone(life.settle({"id": "unowned", "lanes": [run]}, NOW))
        self.assertIsNone(life.settle({"id": "unowned", "lanes": [dict(run, activeAt=NOW - HOUR)]}, NOW))   # no lead to answer it
        for kept in (dict(run, state="limit", attention="limit", activeAt=NOW - HOUR), dict(run, state="approval", attention="approval")):
            self.assertEqual(life.settle({"id": "unowned", "lanes": [kept]}, NOW)["lanes"], [kept])

    def test_new_session_after_shipping_gets_its_own_card(self):
        p = card(status="shipped", shippedAt=iso(NOW - 9 * DAY), decisions=[{"id": "D1", "owner": "s1"}, {"id": "D1", "owner": "s2"}],
                 lanes=[{"id": "a", "orch": "s1"}, {"id": "b", "orch": "s2", "state": "working"}])
        p["orchestrators"].append({"id": "s2", "state": "working", "lastAt": NOW, "startedAt": NOW - DAY, "name": "Next"})
        new, old = life.split(p)
        self.assertEqual((new["id"], new["name"], new["sessionsNow"], old["sessionsNow"]), ("s2", "Next", 1, 0))
        self.assertEqual([[r["id"] for r in c["lanes"]] for c in (new, old)], [["b"], ["a"]])
        self.assertEqual([c["decisions"][0]["owner"] for c in (new, old)], ["s2", "s1"])
        # A running job turns the shared status into "building" before the cards are split.
        busy = dict(p, status="building", source="live", summary="1 running", reported={"status": "shipped", "summary": "Out"})
        new, old = life.split(busy)
        self.assertEqual((new["id"], old["status"], old["summary"]), ("s2", "shipped", "Out"))
        self.assertEqual(len(life.split(dict(busy, restoredAt=iso(NOW - DAY)))), 1)
        # A job of the old session that went quiet still runs: its card must not read shipped or leave.
        quiet = dict(busy, lanes=[{"id": "a", "orch": "s1", "state": "working", "attention": "stalled"}, busy["lanes"][1]])
        old = life.split(quiet)[1]
        self.assertEqual((old["status"], old["liveLanes"], old["sessionsNow"]), ("building", 1, 0))
        self.assertEqual(life.settle(old, NOW)["life"], "live")
        p["orchestrators"][1]["startedAt"] = NOW - 20 * DAY
        self.assertEqual(len(life.split(p)), 1)

    def test_only_typed_words_count_as_talking(self):
        def line(at, text, **more):
            return json.dumps(dict({"type": "user", "timestamp": iso(at), "message": {"content": text}}, **more)) + "\n"
        with tempfile.TemporaryDirectory() as home:
            path = os.path.join(home, "s.jsonl")
            with open(path, "w", encoding="utf-8") as f:
                f.write(line(NOW - 90, "first") + line(NOW - 50, "yes, go") + json.dumps({"type": "assistant", "x": "y" * life.CHUNK}) + "\n")
                f.write(line(NOW - 9, "<task-notification>") + line(NOW - 8, "wake", promptSource="system") + line(NOW - 7, "x", isMeta=True))
                f.write(line(NOW - 6, [{"type": "tool_result", "content": "ok"}]) + '{"type":"user","mess')
            self.assertEqual(life.said_since(path, 0), [NOW - 50, NOW - 90])
            self.assertEqual(life.said_since(path, NOW - 90), [NOW - 50])
            self.assertEqual(life.said_since(path + ".missing", 0), [])
            os.makedirs(os.path.join(home, "t", "x"))
            os.rename(path, os.path.join(home, "t", "x", "s1.jsonl"))
            doc = {"projects": [card("idle", NOW, asked=NOW - 100)]}
            life.observe(doc, os.path.join(home, "none"), os.path.join(home, "t"))
            p = doc["projects"][0]
            self.assertEqual((p["decisions"][0]["saidAt"], p["orchestrators"][0]["saidAt"]), (NOW - 90, NOW - 50))


if __name__ == "__main__":
    unittest.main()
