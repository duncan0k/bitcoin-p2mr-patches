#!/usr/bin/env python3
"""Exercise the deployed observer with temporary samples and mocked delivery.

Run on Linux: python3 contrib/k3s/ark0/test_observe_alerts.py
All fingerprints, outpoints and block hashes are synthetic. No network is used.
"""

import copy
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import types
import unittest
from unittest.mock import Mock, patch
import uuid


MANIFEST = Path(__file__).with_name("60-observe.yaml")


def script(name):
    """Read a ConfigMap literal block without a YAML package dependency."""
    lines = MANIFEST.read_text(encoding="utf-8").splitlines(keepends=True)
    start = lines.index("  " + name + ": |\n") + 1
    body = []
    for line in lines[start:]:
        if line.strip() and not line.startswith("    "):
            break
        body.append(line[4:] if line.startswith("    ") else line)
    return "".join(body)


def deployed(name, source):
    module = types.ModuleType(name)
    exec(compile(source, str(MANIFEST) + ":" + name, "exec"), module.__dict__)
    return module


def probe():
    source = script("observe.sh").split('python3 - "$ts" "$blockkey_run" <<\'PY\'', 1)[1].split("\n", 1)[1]
    return deployed("probe", source.split("collect(sys.argv[1], sys.argv[2])", 1)[0])


def digest(value):
    return "%064x" % value


def point(value):
    return digest(value) + ":0"


def algorithm(value):
    return {"k": 1, "n": 1, "keys": [{"sha256": digest(value)}]}


def entry():
    return {"anchor": point(3), "effective_height": 80000, "record_sha256": digest(10),
            "mldsa44_sha256": digest(11), "slhdsa128s_sha256": digest(12)}


def pending(intent=None):
    return {"effective_height": 80000, "record_sha256": digest(10), "intent": intent,
            "mldsa44": algorithm(11), "slhdsa128s": algorithm(12)}


def info(tip=74000, change=None, anchor=None):
    return {
        "height": 73000, "cold_key_sha256": digest(1), "anchor_script": "5220" + digest(1),
        "initial_anchor": point(2), "min_delay": 1920, "max_delay": 20160, "intent_bit": 6, "land_bit": 5,
        "tip_hash": digest(tip), "tip_height": tip,
        "anchor": {"outpoint": anchor or (point(3) if change is not None else point(2)),
                   "state": "unspent", "created_height": 73100 if change is not None or anchor else 72000},
        "next_block": {"height": tip + 1, "step": None,
                       "mldsa44": algorithm(4), "slhdsa128s": algorithm(5)},
        "pending": change, "last_change": None,
        "migration": {"validated": True, "since": 73900}, "blocked_on_intent": None,
    }


def completed(result):
    value = info(80001, anchor=point(3))
    value["last_change"] = {"height": 80000, "result": result, "block": digest(80000)}
    return value


def success(value=None):
    return {"result": info() if value is None else value}


def failure(code=-28):
    return {"error": {"code": code, "kind": "rpc", "exit_status": 1}}


class AlertTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.files = {name: self.root / name.lower() for name in
                      ("OBSERVE_LOG", "SOAK_LOG", "CURRENT", "PLAN", "STATE", "LOCK")}
        self.alert = deployed("alert", script("alert.py"))
        for name, path in self.files.items():
            setattr(self.alert, name, str(path))
        self.post = Mock(return_value=True)
        self.heartbeat = Mock()
        self.alert.post, self.alert.heartbeat = self.post, self.heartbeat
        self.alert.say = Mock()
        self.start = self.alert.parse_ts("2026-11-09T00:00:00Z")
        self.run_id = None

    def plan(self, changes=None):
        self.files["PLAN"].write_text(json.dumps(
            {"version": 2, "changes": [entry()] if changes is None else changes}), encoding="utf-8")

    def sample(self, offset=0, a=None, b=None, write=True):
        when = self.start + offset
        self.run_id = self.alert.iso(when) + "-" + uuid.uuid4().hex
        a = success() if a is None else a
        sample = {"run_id": self.run_id, "utc": self.alert.iso(when),
                  "A": a, "B": copy.deepcopy(a) if b is None else b}
        if write:
            self.files["CURRENT"].write_text(json.dumps(sample) + "\n", encoding="utf-8")
        return when

    def ordinary_faults(self, when):
        rows = []
        for ts, tips, restarts in ((when - 3600, "1", "0"), (when, "2", "1")):
            fields = [self.alert.iso(ts), "74000", "74000", "tip-a", "tip-b", "2", "2", tips, "0",
                      "Pending", "Pending", "Pending", "FAIL", "FAIL"]
            fields += ["ready:no restarts:" + restarts] * 3
            rows.append(" | ".join(fields))
        self.files["OBSERVE_LOG"].write_text("\n".join(rows) + "\n", encoding="utf-8")
        self.files["SOAK_LOG"].write_text(self.alert.iso(when) + " | 1 | 1 | 1 | FAIL\n", encoding="utf-8")

    def ordinary_sample(self, offset=0, tips=("tip-a", "tip-b"), heights=None):
        when = self.start + offset
        heights = [str(74000 + offset // 600)] * 2 if heights is None else heights
        fields = [self.alert.iso(when), *heights, *tips, "2", "2", "1", "0"] + ["Running"] * 3
        fields += ["FAIL" if height == "ERR" or tip == "ERR" else "ok" for height, tip in zip(heights, tips)]
        fields += ["ready:yes restarts:0"] * 3
        with self.files["OBSERVE_LOG"].open("a", encoding="utf-8") as handle:
            handle.write(" | ".join(fields) + "\n")
        self.files["SOAK_LOG"].write_text(self.alert.iso(when) + " | 1 | 1 | 1 | ok\n", encoding="utf-8")
        return when

    def evaluate(self, when, run_id=None):
        # Every scenario also exercises the unchanged ordinary alerts and heartbeat.
        self.ordinary_faults(when)
        expected = {"rpc-A", "rpc-B", "stall", "split", "tips", "soak"}
        expected.update("pod-" + pod for pod in self.alert.PODS)
        expected.update("restart-" + pod for pod in self.alert.PODS)
        before, beats = self.post.call_count, self.heartbeat.call_count
        self.assertEqual(self.alert.main(
            ["alert.py", "--blockkey-run", run_id or self.run_id], now=when), 0)
        messages = [call.args[0] for call in self.post.call_args_list[before:]]
        self.assertNotIn("alert.py failed", "\n".join(messages))
        self.assertEqual(self.heartbeat.call_count, beats + 1)
        actual = self.alert.problems(self.alert.observations(self.alert.tail(self.alert.OBSERVE_LOG)),
                                     self.alert.tail(self.alert.SOAK_LOG), when)
        self.assertEqual(set(actual), expected)
        if self.post.return_value is True:
            self.assertEqual(set(self.state()["firing"]), expected)
        return "\n".join(message for message in messages if message.startswith("*[ark0] block keys*"))

    def state(self):
        return json.loads(self.files["STATE"].read_text(encoding="utf-8"))

    def remembered(self, node="A"):
        return self.state()["blockkeys"]["alerts"]["blockkey-unplanned-" + node]

    def assert_not_resolved(self, text, key="blockkey-unplanned-A"):
        for line in text.splitlines():
            if line.startswith("resolved: "):
                self.assertNotIn(key, line[len("resolved: "):].split(", "))

    def restart(self):
        restarted = deployed("alert", script("alert.py"))
        for name, path in self.files.items():
            setattr(restarted, name, str(path))
        restarted.post, restarted.heartbeat, restarted.say = self.post, self.heartbeat, self.alert.say
        self.alert = restarted

    def test_unplanned_anchor_pending_landed_lapsed_or_null_change(self):
        values = [info(change=pending()), completed("landed"), completed("lapsed"), info(anchor=point(3))]
        for value in values:
            with self.subTest(value=value):
                self.files["STATE"].unlink(missing_ok=True)
                for offset in (0, 1):
                    text = self.evaluate(self.sample(offset, success(value)))
                    self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                    self.assertIn("blockkey-unplanned-B: CRITICAL", text)
                    self.assert_not_resolved(text)
                remembered = self.remembered()
                self.assertEqual(remembered["outpoint"], point(3))
                self.assertEqual(remembered["tip_height"], value["tip_height"])
                self.assertEqual(remembered["tip_hash"], value["tip_hash"])
                self.assertNotIn("\n", remembered["summary"])

    def test_planned_anchor_matching_mismatching_or_no_pending(self):
        self.plan()
        for value in (info(change=pending()), info(anchor=point(3)), completed("landed"), completed("lapsed")):
            with self.subTest(value=value):
                self.assertNotIn("blockkey-unplanned", self.evaluate(self.sample(a=success(value))))
        for field in ("effective_height", "record_sha256", "mldsa44", "slhdsa128s"):
            with self.subTest(field=field):
                change = pending()
                change[field] = 80002 if field == "effective_height" else (
                    digest(99) if field == "record_sha256" else algorithm(99))
                text = self.evaluate(self.sample(a=success(info(change=change))))
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertIn("pending differs", text)

    def test_missing_empty_and_invalid_plans_allow_only_initial_anchor(self):
        for plan in (None, {"version": 2, "changes": []}, {"version": 1, "changes": [entry()]}):
            for changed in (False, True):
                with self.subTest(plan=plan, changed=changed):
                    self.files["STATE"].unlink(missing_ok=True)
                    self.files["PLAN"].unlink(missing_ok=True)
                    if plan is not None:
                        self.files["PLAN"].write_text(json.dumps(plan), encoding="utf-8")
                    text = self.evaluate(self.sample(a=success(info(anchor=point(3) if changed else None))))
                    self.assertEqual("blockkey-unplanned-A: CRITICAL" in text, changed)
                    self.assertEqual("blockkey-plan: ERROR" in text, plan is not None and plan["version"] == 1)

    def test_missed_change_starts_at_intent_height_and_repeats(self):
        self.plan()
        self.assertNotIn("blockkey-missed", self.evaluate(self.sample(a=success(info(79998)))))
        for offset, tip in ((600, 79999), (1200, 80000), (1800, 90000), (2400, 90000)):
            with self.subTest(tip=tip, offset=offset):
                text = self.evaluate(self.sample(offset, success(info(tip))))
                for node in ("A", "B"):
                    self.assertIn("blockkey-missed-" + node + ": CRITICAL", text)
                    self.assertEqual(set(self.state()["blockkeys"]["alerts"]["blockkey-missed-" + node]),
                                     {"sent", "severity"})
                self.assertIn(point(3) + " (intent height 79999)", text)
                self.assertNotIn("blockkey-unplanned", text)

    def test_unplanned_anchor_after_landing_does_not_raise_missed(self):
        self.plan()
        landed = completed("landed")
        landed["next_block"].update(mldsa44=algorithm(11), slhdsa128s=algorithm(12))
        unplanned = info(83000, anchor=point(99))
        unplanned["anchor"]["created_height"] = 82900
        unplanned["next_block"].update(mldsa44=algorithm(11), slhdsa128s=algorithm(12))
        for observed in (False, True):
            with self.subTest(observed=observed):
                self.files["STATE"].unlink(missing_ok=True)
                if observed:
                    text = self.evaluate(self.sample(a=success(info(79999))))
                    self.assertIn("blockkey-missed-A: CRITICAL", text)
                    text = self.evaluate(self.sample(600, success(landed)))
                    self.assertIn("resolved: blockkey-missed-A, blockkey-missed-B", text)
                for offset in (1200, 1800):
                    text = self.evaluate(self.sample(offset, success(unplanned)))
                    for node in ("A", "B"):
                        self.assertIn("blockkey-unplanned-" + node + ": CRITICAL", text)
                    self.assertNotIn("blockkey-missed", text)
                    self.assertEqual(set(self.state()["blockkeys"]["alerts"]),
                                     {"blockkey-unplanned-A", "blockkey-unplanned-B"})

    def test_unplanned_anchor_neither_changes_nor_clears_an_existing_missed_alert(self):
        self.plan()
        text = self.evaluate(self.sample(a=success(info(80001))))
        for node in ("A", "B"):
            self.assertIn("blockkey-missed-" + node + ": CRITICAL", text)
        self.restart()
        unplanned = info(83000, anchor=point(99))
        unplanned["anchor"]["created_height"] = 82900
        for offset in (600, 1200):
            text = self.evaluate(self.sample(offset, success(unplanned)))
            for node in ("A", "B"):
                key = "blockkey-missed-" + node
                self.assertIn(key + ": CRITICAL node " + node
                              + " cannot check whether the planned change appeared: current anchor is unplanned", text)
                self.assert_not_resolved(text, key)
                self.assertEqual(set(self.state()["blockkeys"]["alerts"][key]), {"sent", "severity"})
                self.assertIn("blockkey-unplanned-" + node + ": CRITICAL", text)
            self.assertNotIn("shows no planned change for", text)
        landed = info(84000, anchor=point(3))
        landed["last_change"] = {"height": 80000, "result": "landed", "block": digest(80000)}
        landed["next_block"].update(mldsa44=algorithm(11), slhdsa128s=algorithm(12))
        text = self.evaluate(self.sample(1800, success(landed)))
        self.assertIn("resolved: blockkey-missed-A, blockkey-missed-B", text)
        self.assertNotIn("blockkey-missed-A:", text)
        self.assertNotIn("blockkey-missed-B:", text)
        self.assertEqual(self.state()["blockkeys"]["alerts"], {})

    def test_optional_item_is_not_missed(self):
        self.plan([{**entry(), "optional": True}])
        for offset, tip in ((0, 79999), (600, 90000), (1200, 90000)):
            with self.subTest(tip=tip, offset=offset):
                self.assertEqual(self.evaluate(self.sample(offset, success(info(tip)))), "")
        self.plan([{**entry(), "optional": False}])
        text = self.evaluate(self.sample(1800, success(info(90000))))
        for node in ("A", "B"):
            self.assertIn("blockkey-missed-" + node + ": CRITICAL", text)

    def test_optional_later_item_clears_missed_in_array_order(self):
        for effective in (79000, 80000, 82000):
            with self.subTest(effective=effective):
                self.files["STATE"].unlink(missing_ok=True)
                later = {**entry(), "anchor": point(6), "effective_height": effective,
                         "record_sha256": digest(20), "mldsa44_sha256": digest(21), "optional": True}
                self.plan([entry(), later])
                text = self.evaluate(self.sample(a=success(info(90000))))
                self.assertIn("blockkey-missed-A: CRITICAL", text)
                self.assertNotIn(point(6) + " (intent height", text)
                value = info(90000, anchor=point(6))
                value["last_change"] = {"height": effective, "result": "landed", "block": digest(effective)}
                value["next_block"]["mldsa44"] = algorithm(21)
                value["next_block"]["slhdsa128s"] = algorithm(12)
                text = self.evaluate(self.sample(600, success(value)))
                self.assertIn("resolved: blockkey-missed-A, blockkey-missed-B", text)
                self.assertNotIn("blockkey-unplanned", text)
                self.assertIn(" landed in block", text)
                for node in ("A", "B"):
                    self.assertNotIn("blockkey-missed-" + node, self.state()["blockkeys"]["alerts"])
                self.plan([later, entry()])
                text = self.evaluate(self.sample(1200, success(value)))
                for node in ("A", "B"):
                    self.assertIn("blockkey-missed-" + node + ": CRITICAL", text)
                self.assertIn(point(3) + " (intent height 79999)", text)

    def test_pending_landed_lapsed_and_null_changes_are_not_missed(self):
        self.plan()
        for value in (info(79999, pending(True)), info(79999, pending(False)),
                      completed("landed"), completed("lapsed"), info(90000, anchor=point(3))):
            with self.subTest(value=value):
                self.files["STATE"].unlink(missing_ok=True)
                text = self.evaluate(self.sample(a=success(value)))
                self.assertNotIn("blockkey-missed", text)
                self.assertNotIn("blockkey-unplanned", text)

    def test_later_plan_item_accounts_for_earlier_changes_in_array_order(self):
        for effective in (79000, 80000, 82000):
            with self.subTest(effective=effective):
                self.files["STATE"].unlink(missing_ok=True)
                later = {**entry(), "anchor": point(6), "effective_height": effective,
                         "record_sha256": digest(20), "mldsa44_sha256": digest(21)}
                self.plan([entry(), later])
                value = info(83000, anchor=point(6))
                value["last_change"] = {"height": effective, "result": "landed", "block": digest(effective)}
                value["next_block"]["mldsa44"] = algorithm(21)
                value["next_block"]["slhdsa128s"] = algorithm(12)
                text = self.evaluate(self.sample(a=success(value)))
                self.assertNotIn("blockkey-missed", text)
                self.assertIn(" landed in block", text)
                self.plan([later, entry()])
                text = self.evaluate(self.sample(600, success(value)))
                self.assertIn("blockkey-missed-A: CRITICAL", text)
                self.assertIn(point(3) + " (intent height 79999)", text)
                self.assertNotIn(point(6) + " (intent height", text)

    def test_another_items_pending_or_last_change_cannot_hide_a_missed_item(self):
        earlier = {**entry(), "anchor": point(6), "effective_height": 82000,
                   "record_sha256": digest(20), "mldsa44_sha256": digest(21)}
        self.plan([earlier, entry()])
        other_pending = {**pending(), "effective_height": 82000,
                         "record_sha256": digest(20), "mldsa44": algorithm(21)}
        waiting = info(79999, other_pending, anchor=point(6))
        landed = info(83000, anchor=point(6))
        landed["last_change"] = {"height": 82000, "result": "landed", "block": digest(82000)}
        for value in (waiting, landed):
            with self.subTest(value=value):
                self.files["STATE"].unlink(missing_ok=True)
                text = self.evaluate(self.sample(a=success(value)))
                self.assertIn("blockkey-missed-A: CRITICAL", text)
                self.assertIn(point(3) + " (intent height 79999)", text)
                self.assertNotIn(point(6) + " (intent height", text)
                self.assertNotIn("blockkey-unplanned", text)

    def test_cancellation_has_a_new_anchor_without_pending_or_last_change(self):
        cancellation = {**entry(), "anchor": point(6), "effective_height": 79000,
                        "record_sha256": digest(20), "mldsa44_sha256": digest(4),
                        "slhdsa128s_sha256": digest(5), "optional": True}
        self.plan([entry(), cancellation])
        self.assertIn("blockkey-missed-A: CRITICAL", self.evaluate(self.sample(a=success(info(80001)))))
        value = info(80001, anchor=point(6))
        self.assertIsNone(value["pending"])
        self.assertIsNone(value["last_change"])
        text = self.evaluate(self.sample(600, success(value)))
        self.assertIn("resolved: blockkey-missed-A, blockkey-missed-B", text)
        self.assertNotIn("blockkey-missed-A:", text)
        self.assertNotIn("blockkey-unplanned", text)
        self.assertNotIn("NOTICE", text)

    def test_trustworthy_pending_landing_or_lapse_clears_missed(self):
        self.plan()
        for value in (info(79999, pending(True)), info(79999, pending(False)),
                      completed("landed"), completed("lapsed")):
            with self.subTest(value=value):
                self.files["STATE"].unlink(missing_ok=True)
                self.evaluate(self.sample(a=success(info(79999))))
                text = self.evaluate(self.sample(600, success(value)))
                self.assertIn("resolved: blockkey-missed-A, blockkey-missed-B", text)
                for node in ("A", "B"):
                    self.assertNotIn("blockkey-missed-" + node, self.state()["blockkeys"]["alerts"])
                self.assertNotIn("blockkey-missed", self.evaluate(self.sample(1200, failure())))

    def test_untrustworthy_readings_neither_raise_nor_clear_missed(self):
        self.plan()
        rebuilding = info(80001)
        rebuilding["migration"]["validated"] = False
        missing = info(80001)
        missing["anchor"].update(state="missing", created_height=None)
        missing["next_block"] = None
        missing_height = info(80001)
        missing_height["anchor"]["created_height"] = None
        no_next = completed("landed")
        no_next["next_block"] = None
        incomplete = info(80001)
        del incomplete["pending"]
        for value in (failure(), failure(-32601), success(incomplete), success(rebuilding),
                      success(missing), success(missing_height), success(no_next)):
            with self.subTest(value=value):
                self.files["STATE"].unlink(missing_ok=True)
                self.assertNotIn("blockkey-missed", self.evaluate(self.sample(a=value)))
                self.evaluate(self.sample(600, success(info(80001))))
                self.restart()
                for offset in (1200, 1800):
                    text = self.evaluate(self.sample(offset, value))
                    for node in ("A", "B"):
                        key = "blockkey-missed-" + node
                        self.assertIn(key + ": CRITICAL", text)
                        self.assert_not_resolved(text, key)
                    self.assertIn("cannot check whether the planned change appeared", text)

    def test_missing_stale_and_malformed_samples_cannot_clear_missed(self):
        self.plan()
        for fault in ("missing", "stale", "malformed", "unreadable"):
            with self.subTest(fault=fault):
                self.files["STATE"].unlink(missing_ok=True)
                self.evaluate(self.sample(a=success(info(80001))))
                when = self.sample(600, write=False)
                if fault in ("missing", "unreadable"):
                    self.files["CURRENT"].unlink()
                if fault == "unreadable":
                    self.files["CURRENT"].mkdir()
                if fault == "malformed":
                    self.files["CURRENT"].write_text("{bad", encoding="utf-8")
                text = self.evaluate(when)
                self.assertIn("blockkey-collection: ERROR", text)
                for node in ("A", "B"):
                    key = "blockkey-missed-" + node
                    self.assertIn(key + ": CRITICAL", text)
                    self.assert_not_resolved(text, key)
                if fault == "unreadable":
                    self.files["CURRENT"].rmdir()

    def test_missed_landing_resolves_only_the_node_that_observed_it(self):
        self.plan()
        self.evaluate(self.sample(a=success(info(80001))))
        text = self.evaluate(self.sample(600, success(completed("landed")), failure()))
        self.assertIn("resolved: blockkey-missed-A", text)
        self.assertIn("blockkey-missed-B: CRITICAL", text)
        self.assert_not_resolved(text, "blockkey-missed-B")
        self.assertNotIn("blockkey-missed-A", self.state()["blockkeys"]["alerts"])
        text = self.evaluate(self.sample(1200, failure(), success(completed("landed"))))
        self.assertIn("resolved: blockkey-missed-B", text)
        self.assertNotIn("blockkey-missed-A", text)

    def test_missed_alert_survives_failed_delivery_without_extra_memory(self):
        self.plan()
        for delivered in (False, None):
            with self.subTest(delivered=delivered):
                self.files["STATE"].unlink(missing_ok=True)
                self.post.return_value = delivered
                self.evaluate(self.sample(a=success(info(80001))))
                self.assertEqual(self.state()["blockkeys"]["alerts"]["blockkey-missed-A"], {})
                self.restart()
                text = self.evaluate(self.sample(600, failure()))
                self.assertIn("blockkey-missed-A: CRITICAL", text)
                self.assert_not_resolved(text, "blockkey-missed-A")
                self.post.return_value = True
                self.evaluate(self.sample(1200, success(info(80001))))
                self.post.return_value = False
                text = self.evaluate(self.sample(1800, success(completed("landed"))))
                self.assertIn("resolved: blockkey-missed-A", text)
                self.post.return_value = True
                text = self.evaluate(self.sample(2400, failure()))
                self.assertIn("blockkey-missed-A: CRITICAL", text)
                self.assert_not_resolved(text, "blockkey-missed-A")
                text = self.evaluate(self.sample(3000, success(completed("landed"))))
                self.assertIn("resolved: blockkey-missed-A", text)

    def test_lost_state_raises_missed_again_on_the_next_trustworthy_reading(self):
        self.plan()
        self.evaluate(self.sample(a=success(info(80001))))
        self.files["STATE"].unlink()
        self.restart()
        self.assertNotIn("blockkey-missed", self.evaluate(self.sample(600, failure())))
        self.assertIn("blockkey-missed-A: CRITICAL", self.evaluate(self.sample(1200, success(info(80001)))))

    def test_absent_empty_invalid_or_removed_plan_has_no_missed_item(self):
        for plan in (None, {"version": 2, "changes": []}, {"version": 1, "changes": [entry()]}):
            for anchor in (None, point(3)):
                with self.subTest(plan=plan, anchor=anchor):
                    self.files["STATE"].unlink(missing_ok=True)
                    self.files["PLAN"].unlink(missing_ok=True)
                    if plan is not None:
                        self.files["PLAN"].write_text(json.dumps(plan), encoding="utf-8")
                    text = self.evaluate(self.sample(a=success(info(90000, anchor=anchor))))
                    self.assertNotIn("blockkey-missed", text)
                    self.assertEqual("blockkey-unplanned-A: CRITICAL" in text, anchor is not None)
        self.plan()
        self.evaluate(self.sample(a=success(info(90000))))
        self.plan([])
        text = self.evaluate(self.sample(600, failure()))
        self.assertIn("blockkey-missed-A: CRITICAL", text)
        self.assert_not_resolved(text, "blockkey-missed-A")
        text = self.evaluate(self.sample(1200, success(info(90000))))
        self.assertIn("resolved: blockkey-missed-A, blockkey-missed-B", text)

    def test_initial_anchor_with_pending_is_not_implicitly_approved(self):
        text = self.evaluate(self.sample(a=success(info(change=pending(), anchor=point(2)))))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_plan_is_strict(self):
        malformed = [{"version": version, "changes": []} for version in (1, 3, True, 2.0, "2", None)]
        malformed += [{}, {"version": 2}, {"version": 2, "changes": {}},
                      {"version": 2, "changes": [], "extra": 0}]
        for field, values in {
                "anchor": [None, 3, "bad", digest(3) + ":-1", digest(3) + ":4294967296",
                           digest(3) + ":00", point(0), "A" * 64 + ":0"],
                "effective_height": [0, -1, True, 80000.0, "80000", 2147483648],
                "record_sha256": ["a" * 63, "A" * 64, None, 3],
                "mldsa44_sha256": ["bad"], "slhdsa128s_sha256": [False],
                "optional": [None, 0, 1, 0.0, 1.0, "true", "false", [], {}],
                "note": [None, 3, "x" * 201]}.items():
            for value in values:
                malformed.append({"version": 2, "changes": [{**entry(), field: value}]})
        for field in entry():
            change = entry()
            del change[field]
            malformed.append({"version": 2, "changes": [change]})
        malformed += [{"version": 2, "changes": [None]},
                      {"version": 2, "changes": [{**entry(), "extra": 0}]},
                      {"version": 2, "changes": [entry(), {**entry(), "record_sha256": digest(20)}]},
                      {"version": 2, "changes": [entry(), {**entry(), "anchor": point(20)}]}]
        texts = [json.dumps(value) for value in malformed]
        texts += ['{"version":2,"version":2,"changes":[]}',
                  '{"version":2,"changes":[{"anchor":"x","anchor":"y"}]}',
                  '{"version":2,"changes":[],"extra":NaN}', "{broken"]
        for raw in texts:
            with self.subTest(raw=raw):
                self.files["PLAN"].write_text(raw, encoding="utf-8")
                with self.assertRaises(Exception):
                    self.alert.load_plan()
        self.plan([{**entry(), "note": "x" * 200}])
        self.assertEqual(self.alert.load_plan()[point(3)]["note"], "x" * 200)

    def test_plan_errors_are_isolated_even_when_both_methods_are_missing(self):
        self.files["PLAN"].write_text("[" * 2000 + "]" * 2000, encoding="utf-8")
        text = self.evaluate(self.sample(a=failure(-32601)))
        self.assertIn("blockkey-plan: ERROR", text)
        text = self.evaluate(self.sample(600, failure(-32601)))
        self.assertIn("blockkey-rpc-A: WARNING", text)
        with patch.object(self.alert, "load_plan", side_effect=RuntimeError("fixture")):
            text = self.evaluate(self.sample(6 * 3600 + 1, success(info(change=pending()))))
        self.assertIn("blockkey-plan: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_unreadable_plan_and_six_hour_repeat(self):
        self.files["PLAN"].mkdir()
        self.assertIn("blockkey-plan: ERROR", self.evaluate(self.sample()))
        self.assertNotIn("blockkey-plan:", self.evaluate(self.sample(600)))
        self.assertIn("blockkey-plan: ERROR", self.evaluate(self.sample(6 * 3600)))
        self.files["PLAN"].rmdir()
        self.assertIn("resolved: blockkey-plan", self.evaluate(self.sample(6 * 3600 + 1)))

    def test_firing_survives_every_untrustworthy_reading_and_restart(self):
        rebuilding = info()
        rebuilding["migration"]["validated"] = False
        missing = info()
        missing["anchor"].update(state="missing", created_height=None)
        missing["next_block"] = None
        missing_height = info()
        missing_height["anchor"]["created_height"] = None
        no_next = info()
        no_next["next_block"] = None
        incomplete = info()
        del incomplete["pending"]
        for value, reason in ((failure(), "failed"), (failure(-32601), "failed"),
                              (success(incomplete), "incomplete"), (success(rebuilding), "validated"),
                              (success(missing), "anchor.state"), (success(missing_height), "created_height"),
                              (success(no_next), "next_block")):
            with self.subTest(reason=reason):
                self.files["STATE"].unlink(missing_ok=True)
                self.evaluate(self.sample(a=success(info(change=pending()))))
                old = self.remembered()
                self.restart()
                for offset in (600, 1200):
                    text = self.evaluate(self.sample(offset, value))
                    self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                    self.assertIn("could not confirm the change gone", text)
                    self.assertIn(reason, text)
                    self.assertIn(old["summary"], text)
                    self.assert_not_resolved(text)
                    for field in ("outpoint", "tip_height", "tip_hash", "summary"):
                        self.assertEqual(self.remembered()[field], old[field])

    def test_lower_tip_keeps_highest_remembered_height_then_reorg_resolves(self):
        self.evaluate(self.sample(a=success(info(75000, pending()))))
        old = self.remembered()
        self.evaluate(self.sample(600, success(info(74000, pending()))))
        self.assertEqual(self.remembered()["tip_height"], 75000)
        for offset, tip in ((1200, 74000), (1800, 74999)):
            text = self.evaluate(self.sample(offset, success(info(tip))))
            self.assertIn("could not confirm the change gone", text)
            self.assertIn(old["summary"], text)
            self.assert_not_resolved(text)
        text = self.evaluate(self.sample(2400, success(info(75001))))
        self.assertIn("resolved: blockkey-unplanned-A, blockkey-unplanned-B", text)
        self.assertNotIn("blockkey-unplanned-A", self.state()["blockkeys"]["alerts"])
        self.assertNotIn("blockkey-unplanned", self.evaluate(self.sample(3000, failure())))

    def test_same_height_trustworthy_approval_can_resolve(self):
        self.evaluate(self.sample(a=success(info(change=pending()))))
        self.plan()
        text = self.evaluate(self.sample(600, success(info(change=pending()))))
        self.assertIn("resolved: blockkey-unplanned-A, blockkey-unplanned-B", text)

    def test_plan_edit_cannot_clear_an_unreadable_node_or_another_node(self):
        self.evaluate(self.sample(a=success(info(change=pending()))))
        self.plan()
        text = self.evaluate(self.sample(600, failure(), success(info())))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assert_not_resolved(text)
        self.assertIn("blockkey-unplanned-B", text.split("resolved: ")[1])

    def test_lost_or_unreadable_state_fires_again_when_readable(self):
        for corrupt in (False, True):
            with self.subTest(corrupt=corrupt):
                self.evaluate(self.sample(a=success(completed("lapsed"))))
                if corrupt:
                    self.files["STATE"].write_text("{bad", encoding="utf-8")
                else:
                    self.files["STATE"].unlink()
                self.restart()
                text = self.evaluate(self.sample(600, failure()))
                self.assert_not_resolved(text)
                text = self.evaluate(self.sample(1200, success(completed("lapsed"))))
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_failed_or_unconfigured_delivery_still_keeps_alert_memory(self):
        for result in (False, None):
            with self.subTest(result=result):
                self.files["STATE"].unlink(missing_ok=True)
                self.post.return_value = result
                self.evaluate(self.sample(a=success(info(change=pending()))))
                self.assertEqual(self.remembered()["outpoint"], point(3))
                self.restart()
                text = self.evaluate(self.sample(600, failure()))
                self.assertIn("could not confirm the change gone", text)
                self.assert_not_resolved(text)
                self.post.return_value = True

    def test_failed_resolution_is_retried_and_keeps_memory(self):
        self.evaluate(self.sample(a=success(info(change=pending()))))
        self.post.return_value = False
        self.assertIn("resolved: blockkey-unplanned-A", self.evaluate(self.sample(600)))
        self.assertEqual(self.remembered()["outpoint"], point(3))
        self.post.return_value = True
        text = self.evaluate(self.sample(1200, failure()))
        self.assertIn("could not confirm the change gone", text)
        self.assert_not_resolved(text)
        self.assertIn("resolved: blockkey-unplanned-A", self.evaluate(self.sample(1800)))

    def test_disagreement_requires_trustworthy_nodes_at_the_same_tip_and_repeats(self):
        self.plan()
        for a, b in ((info(), info(anchor=point(3))),
                     (info(change=pending()), info(change=pending(False)))):
            with self.subTest(a=a, b=b):
                for offset in (0, 1):
                    text = self.evaluate(self.sample(offset, success(a), success(b)))
                    self.assertIn("blockkey-disagreement: CRITICAL", text)
        b = info(74001, anchor=point(3))
        self.assertNotIn("blockkey-disagreement:", self.evaluate(self.sample(600, success(), success(b))))
        b = info(anchor=point(3))
        b["migration"]["validated"] = False
        self.assertNotIn("blockkey-disagreement:", self.evaluate(self.sample(1200, success(), success(b))))

    def test_counter_thresholds_and_cooldowns(self):
        before_h5 = info(72999)
        before_h5["anchor"].update(state="missing", created_height=None)
        before_h5["next_block"] = None
        at_h5 = copy.deepcopy(before_h5)
        at_h5.update(tip_height=73000, tip_hash=digest(73000))
        rebuilding = info()
        rebuilding["migration"]["validated"] = False
        blocked = info()
        blocked["blocked_on_intent"] = {"hash": digest(77), "height": 73999}
        cases = [("anchor", success(before_h5), 2, "WARNING", 24 * 3600),
                 ("anchor", success(at_h5), 2, "CRITICAL", 6 * 3600),
                 ("migration", success(rebuilding), 12, "WARNING", 6 * 3600),
                 ("blocked", success(blocked), 2, "WARNING", 6 * 3600),
                 ("rpc", failure(), 2, "WARNING", 6 * 3600),
                 ("rpc", failure(-32601), 2, "WARNING", 6 * 3600)]
        for kind, value, threshold, severity, repeat in cases:
            with self.subTest(kind=kind, severity=severity, value=value):
                self.files["STATE"].unlink(missing_ok=True)
                key = "blockkey-" + kind + "-A:"
                for run in range(threshold):
                    text = self.evaluate(self.sample(run * 600, value))
                    self.assertEqual(key in text, run == threshold - 1)
                self.assertIn(key + " " + severity, text)
                fired = (threshold - 1) * 600
                self.restart()
                self.assertNotIn(key, self.evaluate(self.sample(fired + repeat - 1, value)))
                self.assertIn(key, self.evaluate(self.sample(fired + repeat, value)))
                self.assertIn("blockkey-" + kind + "-A",
                              self.evaluate(self.sample(fired + repeat + 600)).split("resolved: ")[1])

    def test_anchor_warning_escalates_at_h5_without_cooldown_delay(self):
        value = info(72999)
        value["anchor"].update(state="spent", created_height=None)
        value["next_block"] = None
        self.evaluate(self.sample(a=success(value)))
        self.assertIn("blockkey-anchor-A: WARNING", self.evaluate(self.sample(600, success(value))))
        value.update(tip_height=73000, tip_hash=digest(73000))
        self.assertIn("blockkey-anchor-A: CRITICAL", self.evaluate(self.sample(1200, success(value))))

    def test_counters_reset_on_good_missing_and_stale_runs(self):
        value = info()
        value["migration"]["validated"] = False
        for gap in ("good", "missing", "stale"):
            with self.subTest(gap=gap):
                self.files["STATE"].unlink(missing_ok=True)
                for run in range(11):
                    self.assertNotIn("blockkey-migration-A:", self.evaluate(self.sample(run, success(value))))
                if gap == "good":
                    self.evaluate(self.sample(11))
                else:
                    when = self.sample(11, write=False)
                    if gap == "missing":
                        self.files["CURRENT"].unlink()
                    self.assertIn("blockkey-collection: ERROR", self.evaluate(when))
                for run in range(11):
                    self.assertNotIn("blockkey-migration-A:", self.evaluate(self.sample(12 + run, success(value))))
                self.assertIn("blockkey-migration-A:", self.evaluate(self.sample(23, success(value))))

    def test_good_unavailable_and_lost_state_break_two_run_counts(self):
        missing = info()
        missing["anchor"].update(state="missing", created_height=None)
        missing["next_block"] = None
        for kind, value in (("anchor", success(missing)), ("rpc", failure())):
            for gap in ("good", "missing", "lost-state"):
                with self.subTest(kind=kind, gap=gap):
                    self.files["STATE"].unlink(missing_ok=True)
                    key = "blockkey-" + kind + "-A:"
                    self.assertNotIn(key, self.evaluate(self.sample(a=value)))
                    if gap == "good":
                        self.evaluate(self.sample(600))
                    elif gap == "missing":
                        self.files["CURRENT"].unlink()
                        self.evaluate(self.sample(600, write=False))
                    else:
                        self.files["STATE"].unlink()
                    self.assertNotIn(key, self.evaluate(self.sample(1200, value)))
                    self.assertIn(key, self.evaluate(self.sample(1800, value)))

    def test_counters_survive_runs_without_delivery_or_a_webhook(self):
        value = info()
        value["migration"]["validated"] = False
        self.post.return_value = None
        for run in range(11):
            self.evaluate(self.sample(run, success(value)))
            self.restart()
        self.post.return_value = True
        self.assertIn("blockkey-migration-A:", self.evaluate(self.sample(11, success(value))))

    def test_blocked_counter_requires_the_same_block_without_a_gap(self):
        a, b = info(), info()
        a["blocked_on_intent"] = {"hash": digest(77), "height": 73999}
        b["blocked_on_intent"] = {"hash": digest(78), "height": 73999}
        self.assertNotIn("blockkey-blocked-A:", self.evaluate(self.sample(a=success(a))))
        self.assertNotIn("blockkey-blocked-A:", self.evaluate(self.sample(600, success(b))))
        self.evaluate(self.sample(1200, failure()))
        self.assertNotIn("blockkey-blocked-A:", self.evaluate(self.sample(1800, success(b))))
        self.assertIn("blockkey-blocked-A:", self.evaluate(self.sample(2400, success(b))))

    def test_incomplete_rpc_results_use_the_rpc_counter(self):
        for field in info():
            with self.subTest(field=field):
                self.files["STATE"].unlink(missing_ok=True)
                value = info()
                del value[field]
                self.assertNotIn("blockkey-rpc-A:", self.evaluate(self.sample(a=success(value))))
                self.assertIn("blockkey-rpc-A: WARNING", self.evaluate(self.sample(600, success(value))))

    def test_missing_stale_and_malformed_current_samples_keep_firing(self):
        for fault in ("missing", "stale", "malformed", "unreadable"):
            with self.subTest(fault=fault):
                self.files["STATE"].unlink(missing_ok=True)
                self.evaluate(self.sample(a=success(info(change=pending()))))
                when = self.sample(600, write=False)
                if fault in ("missing", "unreadable"):
                    self.files["CURRENT"].unlink()
                if fault == "unreadable":
                    self.files["CURRENT"].mkdir()
                if fault == "malformed":
                    self.files["CURRENT"].write_text("{bad", encoding="utf-8")
                text = self.evaluate(when)
                self.assertIn("blockkey-collection: ERROR", text)
                self.assertIn("could not confirm the change gone", text)
                self.assert_not_resolved(text)
                if fault == "unreadable":
                    self.files["CURRENT"].rmdir()

    def test_current_sample_is_the_only_block_key_input(self):
        (self.root / "blockkeys.log").mkdir()
        (self.root / "blockkeys.log.1").write_text("{bad", encoding="utf-8")
        self.assertEqual(self.evaluate(self.sample()), "")
        self.evaluate(self.sample(600, success(info(change=pending()))))
        self.assertIn("resolved: blockkey-unplanned-A", self.evaluate(self.sample(1200)))
        (self.root / "blockkeys.log.1").write_text(json.dumps(success(info(change=pending()))), encoding="utf-8")
        self.assertNotIn("blockkey-unplanned", self.evaluate(self.sample(1800, failure())))

    def test_collection_error_repeats_after_six_hours(self):
        self.sample(write=False)
        self.assertIn("blockkey-collection: ERROR", self.evaluate(self.start))
        self.assertNotIn("blockkey-collection:", self.evaluate(self.start + 600))
        self.assertIn("blockkey-collection: ERROR", self.evaluate(self.start + 6 * 3600))
        self.assertIn("resolved: blockkey-collection", self.evaluate(self.sample(6 * 3600 + 1)))

    def test_lifecycle_notices_are_once_each_per_anchor(self):
        self.plan()
        for decision in (True, False):
            with self.subTest(decision=decision):
                self.files["STATE"].unlink(missing_ok=True)
                text = self.evaluate(self.sample(a=success(info(change=pending()))))
                self.assertEqual(text.count(" is pending"), 1)
                self.assertIn("(nodes A, B)", text)
                text = self.evaluate(self.sample(600, success(info(79999, pending(decision)))))
                self.assertEqual(text.count(": intent " + str(decision).lower()), 1)
                self.assertEqual(self.evaluate(self.sample(601, success(info(79999, pending(not decision))))), "")
                result = "landed" if decision else "lapsed"
                self.assertIn(" " + result + " in block", self.evaluate(self.sample(1200, success(completed(result)))))
                self.assertEqual(self.evaluate(self.sample(1201, success(completed(result)))), "")
                self.restart()
                self.assertEqual(self.evaluate(self.sample(1202, success(completed(result)))), "")

    def test_disagreeing_notices_name_only_the_node_that_reported_the_message(self):
        self.plan()
        text = self.evaluate(self.sample(a=success(info(79999, pending(True))),
                                         b=success(info(79999, pending(False)))))
        self.assertIn("blockkey-disagreement: CRITICAL", text)
        notices = [line for line in text.splitlines() if ": intent " in line]
        self.assertEqual(len(notices), 1)
        self.assertIn("intent true (nodes A)", notices[0])

    def test_first_observation_after_completion_needs_no_pending_history(self):
        self.plan()
        text = self.evaluate(self.sample(a=success(completed("lapsed"))))
        self.assertIn(" lapsed in block", text)
        self.assertNotIn(": intent ", text)
        self.assertNotIn(" is pending", text)

    def test_notices_need_trustworthy_readings_and_matching_pending(self):
        self.plan()
        value = info(change=pending(True))
        value["migration"]["validated"] = False
        self.assertNotIn("NOTICE", self.evaluate(self.sample(a=success(value))))
        value["migration"]["validated"] = True
        value["pending"]["record_sha256"] = digest(99)
        self.assertNotIn("NOTICE", self.evaluate(self.sample(600, success(value))))

    def test_failed_notices_retry_and_state_loss_can_repeat_notices(self):
        self.plan()
        self.post.return_value = False
        self.assertIn(" is pending", self.evaluate(self.sample(a=success(info(change=pending())))))
        self.post.return_value = True
        self.assertIn(" is pending", self.evaluate(self.sample(600, success(info(change=pending())))))
        self.files["STATE"].unlink()
        self.assertIn(" is pending", self.evaluate(self.sample(1200, success(info(change=pending())))))

    def test_ordinary_recovery_and_stale_alerts_still_work(self):
        self.ordinary_faults(self.start)
        self.alert.main(["alert.py", "--ordinary-only"], now=self.start)
        when = self.start + 600
        fields = [self.alert.iso(when), "74001", "74001", "tip", "tip", "2", "2", "1", "0",
                  "Running", "Running", "Running", "ok", "ok"] + ["ready:yes restarts:0"] * 3
        self.files["OBSERVE_LOG"].write_text(" | ".join(fields) + "\n", encoding="utf-8")
        self.files["SOAK_LOG"].write_text(self.alert.iso(when) + " | 1 | 1 | 1 | ok\n", encoding="utf-8")
        self.alert.main(["alert.py", "--ordinary-only"], now=when)
        self.assertIn("observation problems cleared", self.post.call_args.args[0])
        self.assertEqual(self.state()["firing"], {})
        self.alert.main(["alert.py", "--ordinary-only"], now=when + self.alert.SOAK_STALE + 1)
        self.assertIn("NEW observe:", self.post.call_args.args[0])
        self.assertIn("NEW soak-stale:", self.post.call_args.args[0])
        self.assertEqual(self.heartbeat.call_count, 3)

    def test_split_ignores_samples_with_unreadable_tips(self):
        self.ordinary_faults(self.start)
        good = [line.split(" | ") for line in self.files["OBSERVE_LOG"].read_text().splitlines()]
        for tips in (("ERR", "tip-b"), ("tip-a", "ERR"), ("ERR", "ERR")):
            for missing in ((0,), (1,), (0, 1)):
                with self.subTest(tips=tips, missing=missing):
                    rows = copy.deepcopy(good)
                    for index in missing:
                        rows[index][3:5] = tips
                    obs = self.alert.observations([" | ".join(row) for row in rows])
                    self.assertEqual(len(obs), 2)
                    self.assertTrue(all(o["hA"] == 74000 and o["hB"] == 74000 for o in obs))
                    self.assertNotIn("split", self.alert.problems(obs, None, self.start))

    def test_split_still_requires_two_samples_with_different_readable_tips(self):
        self.ordinary_faults(self.start)
        rows = self.files["OBSERVE_LOG"].read_text().splitlines()
        obs = self.alert.observations(rows)
        self.assertIn("split", self.alert.problems(obs, None, self.start))
        fields = rows[0].split(" | ")
        fields[4] = fields[3]
        obs = self.alert.observations([" | ".join(fields), rows[1]])
        self.assertNotIn("split", self.alert.problems(obs, None, self.start))

    def test_split_stays_firing_through_unreadable_samples_until_agreement(self):
        gaps = [(("ERR", "tip-b"), None), (("tip-a", "ERR"), None), (("ERR", "ERR"), None),
                (("tip", "tip"), ("ERR", "74002")), (("tip", "tip"), ("74002", "ERR")),
                (("tip", "tip"), ("ERR", "ERR"))]
        for tips, heights in gaps:
            with self.subTest(tips=tips, heights=heights):
                self.files["STATE"].unlink(missing_ok=True)
                self.files["OBSERVE_LOG"].unlink(missing_ok=True)
                self.post.reset_mock()
                self.heartbeat.reset_mock()
                for offset in (0, 600):
                    when = self.ordinary_sample(offset)
                    self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
                self.assertEqual(self.post.call_count, 1)
                self.assertIn("NEW split:", self.post.call_args.args[0])
                self.assertEqual(set(self.state()["firing"]), {"split"})

                self.restart()
                when = self.ordinary_sample(1200, tips, heights)
                self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
                self.assertEqual(set(self.state()["firing"]), {"split"})
                self.assertEqual(self.post.call_count, 1)
                self.assertNotIn("observation problems cleared", self.post.call_args.args[0])

                when = self.ordinary_sample(1800, ("tip", "tip"))
                self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
                self.assertEqual(self.post.call_count, 2)
                self.assertIn("observation problems cleared", self.post.call_args.args[0])
                self.assertIn("resolved: split", self.post.call_args.args[0])
                self.assertEqual(self.state()["firing"], {})

                when = self.ordinary_sample(2400, ("ERR", "tip-b"))
                self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
                self.assertEqual(self.post.call_count, 2)
                self.assertEqual(self.state()["firing"], {})
                self.assertEqual(self.heartbeat.call_count, 5)

    def test_split_is_detected_across_alternating_unreadable_samples(self):
        samples = [("tip-a", "tip-b"), ("ERR", "tip-b"), ("tip-a", "tip-b"),
                   ("tip-a", "ERR"), ("tip-a", "tip-b"), ("ERR", "ERR")]
        for run, tips in enumerate(samples):
            with self.subTest(run=run):
                when = self.ordinary_sample(run * 600, tips)
                self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
                obs = self.alert.observations(self.alert.tail(self.alert.OBSERVE_LOG))
                found = self.alert.problems(obs, self.alert.tail(self.alert.SOAK_LOG), when)
                self.assertEqual(set(found), {"split"} if run >= 2 else set())
                self.assertEqual(self.post.call_count, 1 if run >= 2 else 0)
                if run >= 2:
                    self.assertEqual(set(self.state()["firing"]), {"split"})
        self.assertIn("NEW split:", self.post.call_args.args[0])
        for offset in (0, 1200):
            self.assertIn(self.alert.iso(self.start + offset), self.post.call_args.args[0])
        when = self.ordinary_sample(3600, ("tip", "tip"))
        self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
        self.assertEqual(self.post.call_count, 2)
        self.assertIn("observation problems cleared", self.post.call_args.args[0])
        self.assertIn("resolved: split", self.post.call_args.args[0])
        self.assertEqual(self.state()["firing"], {})
        self.assertEqual(self.heartbeat.call_count, 7)

    def test_split_uses_and_dates_readable_samples_even_when_old(self):
        first = self.ordinary_sample()
        second = self.ordinary_sample(600)
        when = self.ordinary_sample(24 * 3600, ("ERR", "tip-new"))
        obs = self.alert.observations(self.alert.tail(self.alert.OBSERVE_LOG))
        found = self.alert.problems(obs, self.alert.tail(self.alert.SOAK_LOG), when)
        self.assertEqual(set(found), {"split"})
        self.assertIn(self.alert.iso(first), found["split"])
        self.assertIn(self.alert.iso(second), found["split"])
        self.assertNotIn(self.alert.iso(when), found["split"])
        self.assertIn("A 74001 tip-a, B 74001 tip-b", found["split"])
        self.assertNotIn("ERR", found["split"])
        self.assertFalse(self.files["STATE"].exists())
        self.assertEqual(self.alert.main(["alert.py", "--ordinary-only"], now=when), 0)
        self.assertEqual(self.post.call_count, 1)
        self.assertIn("NEW split: " + found["split"], self.post.call_args.args[0])
        self.assertEqual(set(self.state()["firing"]), {"split"})
        self.assertEqual(self.heartbeat.call_count, 1)

    def test_ordinary_delivery_and_heartbeat_precede_block_key_failure(self):
        order = []
        self.alert.post = lambda message: order.append("post") or True
        self.alert.heartbeat = lambda: order.append("heartbeat")
        with patch.object(self.alert, "decide", side_effect=RuntimeError("fixture")):
            self.ordinary_faults(self.start)
            self.assertEqual(self.alert.main(["alert.py"], now=self.start), 0)
        self.assertEqual(order, ["post", "heartbeat", "post"])


class ObserveTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.a_reads = ["wait", "getblockcount", "getbestblockhash", "getconnectioncount",
                        "getchaintips", "getmempoolinfo", "uptime"]
        self.b_reads = ["wait", "getblockcount", "getbestblockhash", "getconnectioncount", "uptime"]
        self.a_fields = [1, 3, 5, 7, 8, 12]
        self.b_fields = [2, 4, 6, 13]
        self.good = ["utc", "74000", "74000", "a" * 16, "a" * 16, "8", "6", "2", "3",
                     "ERR", "ERR", "ERR", "ok", "ok"] + ["ready:ERR restarts:ERR"] * 3
        self.responses = {}
        for node, peers, reads in (("A", "8", self.a_reads), ("B", "6", self.b_reads)):
            values = {"wait": "12345", "getblockcount": "74000", "getbestblockhash": "a" * 64,
                      "getconnectioncount": peers, "uptime": "12345",
                      "getchaintips": json.dumps([{"hash": digest(1)}, {"hash": digest(2)}], indent=2),
                      "getmempoolinfo": json.dumps({"size": 3})}
            for method in reads:
                self.responses[node + ":" + method] = {"stdout": values[method] + "\n", "status": 0}

        # The manifest's inline command is JSON as well as YAML. Keep its
        # interpreter and flags, replacing only the script path for this run.
        job = MANIFEST.read_text(encoding="utf-8").split("kind: CronJob\n", 1)[1]
        command = next(line.strip()[len("command: "):] for line in job.splitlines()
                       if line.strip().startswith("command: "))
        self.command = json.loads(command)
        self.assertEqual(self.command[-1], "/script/observe.sh")
        source = script("observe.sh")
        begin, end = "# BEGIN OBSERVE READS\n", "# END OBSERVE READS\n"
        self.assertEqual(source.count(begin), 1)
        self.assertEqual(source.count(end), 1)
        source = source.split(begin, 1)[1].split(end, 1)[0]
        for node in ("a", "b"):
            source = source.replace("/tmp/" + node + ".conf", shlex.quote(str(self.root / (node + ".conf"))))
        source = source.replace("-datadir=/tmp", "-datadir=" + shlex.quote(str(self.root)))
        source = source.replace("/observe/observe.log", shlex.quote(str(self.root / "observe.log")))
        # A missing temporary token makes the API's existing error path local.
        base = '"/var/run/secrets/kubernetes.io/serviceaccount"'
        self.assertIn(base, source)
        source = source.replace(base, repr(str(self.root / "serviceaccount")))
        self.shell = self.root / "observe.sh"
        self.shell.write_text("set -u\n" + source, encoding="utf-8")

        fake = self.bin / "bitcoin-cli"
        fake.write_text(r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

root = Path(os.environ["OBSERVE_TEST_ROOT"])
args = sys.argv[1:]
node = next(Path(arg.split("=", 1)[1]).stem.upper() for arg in args if arg.startswith("-conf="))
method = "wait" if "-rpcwait" in args else args[-1]
with (root / "calls.jsonl").open("a") as handle:
    handle.write(json.dumps({"node": node, "method": method, "args": args}) + "\n")
response = json.loads((root / "control.json").read_text())[node + ":" + method]
print(response["stdout"], end="")
if response["status"]:
    print("synthetic RPC failure", file=sys.stderr)
sys.exit(response["status"])
''', encoding="utf-8")
        fake.chmod(0o755)
        # Record the outer limit, then use coreutils itself. The fake client
        # never sleeps; status 137 models expiry with --signal=KILL.
        wrapper = self.bin / "timeout"
        wrapper.write_text('''#!/bin/sh
printf '%s %s\\n' "$1" "$2" >> "$OBSERVE_TEST_ROOT/timeouts"
exec "$OBSERVE_TEST_TIMEOUT" "$@"
''', encoding="utf-8")
        wrapper.chmod(0o755)
        real_timeout = shutil.which("timeout")
        self.assertIsNotNone(real_timeout, "coreutils timeout is required")
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                        OBSERVE_TEST_ROOT=str(self.root), OBSERVE_TEST_TIMEOUT=real_timeout)

    def observe(self, failures=None, outputs=None):
        responses = copy.deepcopy(self.responses)
        for key, status in (failures or {}).items():
            responses[key]["status"] = status
        for key, stdout in (outputs or {}).items():
            responses[key]["stdout"] = stdout
        (self.root / "control.json").write_text(json.dumps(responses), encoding="utf-8")
        for name in ("observe.log", "calls.jsonl", "timeouts"):
            (self.root / name).write_text("", encoding="utf-8")
        result = subprocess.run([*self.command[:-1], str(self.shell)], env=self.env, cwd=self.root,
                                capture_output=True, text=True, check=False, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        lines = (self.root / "observe.log").read_text().splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(result.stdout, lines[0] + "\n")
        fields = lines[0].split(" | ")
        self.assertEqual(len(fields), 17)
        self.assertRegex(fields[0], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
        calls = [json.loads(line) for line in (self.root / "calls.jsonl").read_text().splitlines()]
        limits = (self.root / "timeouts").read_text().splitlines()
        self.assertEqual(len(limits), len(calls))
        for call, limit in zip(calls, limits):
            args = call["args"]
            self.assertEqual(args.count("-rpcclienttimeout=10"), 1)
            self.assertIn("-conf=" + str(self.root / (call["node"].lower() + ".conf")), args)
            self.assertIn("-datadir=" + str(self.root), args)
            self.assertEqual(limit, "--signal=KILL " + ("32" if call["method"] == "wait" else "12"))
            if call["method"] == "wait":
                self.assertIn("-rpcwait", args)
                self.assertIn("-rpcwaittimeout=20", args)
                self.assertEqual(args[-1], "uptime")
            else:
                self.assertNotIn("-rpcwait", args)
                self.assertEqual(args[-1], call["method"])
        return fields, calls

    def assert_line(self, fields, failed=()):
        expected = self.good.copy()
        for index in failed:
            expected[index] = "FAIL" if index in (12, 13) else "ERR"
        self.assertEqual(fields[1:], expected[1:])

    def assert_reads(self, calls, node, expected):
        self.assertEqual([call["method"] for call in calls if call["node"] == node], expected)

    def test_both_nodes_answer_with_bounded_calls_and_the_same_line(self):
        fields, calls = self.observe()
        self.assert_line(fields)
        self.assert_reads(calls, "A", self.a_reads)
        self.assert_reads(calls, "B", self.b_reads)
        self.assertEqual([(call["node"], call["method"]) for call in calls], [
            ("A", "wait"), ("B", "wait"), ("A", "getblockcount"), ("B", "getblockcount"),
            ("A", "getbestblockhash"), ("B", "getbestblockhash"), ("A", "getconnectioncount"),
            ("B", "getconnectioncount"), ("A", "getchaintips"), ("A", "getmempoolinfo"),
            ("A", "uptime"), ("B", "uptime")])

    def test_a_fails_first_wait_and_b_is_read_in_full(self):
        for status in (1, 137):
            with self.subTest(status=status):
                fields, calls = self.observe({"A:wait": status})
                self.assert_line(fields, self.a_fields)
                self.assert_reads(calls, "A", ["wait"])
                self.assert_reads(calls, "B", self.b_reads)

    def test_b_fails_at_each_read_and_keeps_earlier_fields(self):
        for index, method in enumerate(self.b_reads):
            for status in (1, 137):
                with self.subTest(method=method, status=status):
                    fields, calls = self.observe({"B:" + method: status})
                    self.assert_line(fields, self.b_fields[max(0, index - 1):])
                    self.assert_reads(calls, "A", self.a_reads)
                    self.assert_reads(calls, "B", self.b_reads[:index + 1])

    def test_a_fails_at_each_read_and_keeps_earlier_fields(self):
        for index, method in enumerate(self.a_reads[1:]):
            for status in (1, 137):
                with self.subTest(method=method, status=status):
                    fields, calls = self.observe({"A:" + method: status})
                    self.assert_line(fields, self.a_fields[index:])
                    self.assert_reads(calls, "A", self.a_reads[:index + 2])
                    self.assert_reads(calls, "B", self.b_reads)

    def test_both_fail_at_the_wait_or_after_it(self):
        for method in ("wait", "getblockcount"):
            for status in (1, 137):
                with self.subTest(method=method, status=status):
                    fields, calls = self.observe({"A:" + method: status, "B:" + method: status})
                    self.assert_line(fields, self.a_fields + self.b_fields)
                    expected = ["wait"] if method == "wait" else ["wait", "getblockcount"]
                    self.assert_reads(calls, "A", expected)
                    self.assert_reads(calls, "B", expected)

    def test_failed_mempool_read_with_valid_json_is_err_and_skips_uptime(self):
        for status in (1, 137):
            with self.subTest(status=status):
                fields, calls = self.observe({"A:getmempoolinfo": status})
                self.assert_line(fields, [8, 12])
                self.assert_reads(calls, "A", self.a_reads[:-1])
                self.assert_reads(calls, "B", self.b_reads)

    def test_unreadable_mempool_json_is_err_and_skips_uptime(self):
        fields, calls = self.observe(outputs={"A:getmempoolinfo": "{bad"})
        self.assert_line(fields, [8, 12])
        self.assert_reads(calls, "A", self.a_reads[:-1])
        self.assert_reads(calls, "B", self.b_reads)


class ProbeTests(unittest.TestCase):
    def setUp(self):
        self.probe = probe()
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.probe.CURRENT = str(self.root / "blockkeys-current.json")
        self.probe.BLOCKKEY_LOG = str(self.root / "blockkeys.log")

    def test_one_bounded_rpc_per_node_and_atomic_matching_sample(self):
        response = types.SimpleNamespace(returncode=0, stdout=json.dumps(info()), stderr="")
        with patch.object(self.probe.subprocess, "run", return_value=response) as rpc:
            with patch.object(self.probe.os, "replace", wraps=self.probe.os.replace) as replace:
                self.probe.collect("2026-11-09T00:00:00Z", "2026-11-09T00:00:00Z-random")
        self.assertEqual(rpc.call_count, 2)
        for node, call in zip(("a", "b"), rpc.call_args_list):
            self.assertEqual(call.args[0], ["bitcoin-cli", "-conf=/tmp/%s.conf" % node, "-datadir=/tmp",
                                            "-rpcclienttimeout=10", "getblockkeyinfo"])
            self.assertEqual(call.kwargs["timeout"], 10)
            self.assertTrue(call.kwargs["capture_output"])
        current = Path(self.probe.CURRENT).read_bytes()
        self.assertEqual(current, Path(self.probe.BLOCKKEY_LOG).read_bytes())
        self.assertEqual(json.loads(current)["run_id"], "2026-11-09T00:00:00Z-random")
        replace.assert_called_once_with(self.probe.CURRENT + ".next", self.probe.CURRENT)

    def test_rpc_errors_timeouts_and_invalid_json_are_redacted(self):
        responses = [types.SimpleNamespace(returncode=1, stdout="", stderr="private-stderr-marker\nerror code: -32601\n"),
                     types.SimpleNamespace(returncode=0, stdout="{bad", stderr="private-stderr-marker")]
        with patch.object(self.probe.subprocess, "run", side_effect=responses):
            self.probe.collect("2026-11-09T00:00:00Z", "run")
        sample = json.loads(Path(self.probe.CURRENT).read_bytes())
        self.assertEqual(sample["A"]["error"]["code"], -32601)
        self.assertEqual(sample["B"]["error"]["kind"], "invalid-result")
        self.assertNotIn("private-stderr-marker", Path(self.probe.BLOCKKEY_LOG).read_text())
        for error, kind in ((OSError("fixture"), "client"),
                            (subprocess.TimeoutExpired("bitcoin-cli", 10), "timeout")):
            with self.subTest(kind=kind), patch.object(self.probe.subprocess, "run", side_effect=error):
                self.assertEqual(self.probe.result("a")["error"]["kind"], kind)

    def test_rotation_keeps_one_previous_file_with_a_two_mib_limit(self):
        self.assertEqual(self.probe.BLOCKKEY_LOG_MAX, 2 * 1024 * 1024)
        response = types.SimpleNamespace(returncode=0, stdout=json.dumps(info()), stderr="")
        with patch.object(self.probe.subprocess, "run", return_value=response):
            self.probe.collect("2026-11-09T00:00:00Z", "one")
            first = Path(self.probe.BLOCKKEY_LOG).read_bytes()
            self.probe.BLOCKKEY_LOG_MAX = len(first) + 10
            self.probe.collect("2026-11-09T00:00:00Z", "two")
            self.assertEqual(Path(self.probe.BLOCKKEY_LOG + ".1").read_bytes(), first)
            second = Path(self.probe.BLOCKKEY_LOG).read_bytes()
            self.probe.collect("2026-11-09T00:00:00Z", "six")
            self.assertEqual(Path(self.probe.BLOCKKEY_LOG + ".1").read_bytes(), second)
            self.assertLessEqual(Path(self.probe.BLOCKKEY_LOG).stat().st_size, self.probe.BLOCKKEY_LOG_MAX)
            self.assertEqual(Path(self.probe.CURRENT).read_bytes(), Path(self.probe.BLOCKKEY_LOG).read_bytes())
            self.assertEqual(len(list(self.root.glob("blockkeys.log*"))), 2)

    def test_failed_publication_keeps_the_previous_sample(self):
        Path(self.probe.CURRENT).write_text("previous\n", encoding="utf-8")
        with patch.object(self.probe, "result", return_value=success()):
            with patch.object(self.probe.os, "replace", side_effect=OSError("fixture")):
                with self.assertRaises(OSError):
                    self.probe.collect("2026-11-09T00:00:00Z", "run")
        self.assertEqual(Path(self.probe.CURRENT).read_text(), "previous\n")
        self.assertFalse(Path(self.probe.BLOCKKEY_LOG).exists())

    def test_shell_orders_ordinary_work_before_collection(self):
        shell = script("observe.sh")
        self.assertLess(shell.index("alert.py --ordinary-only"), shell.index('python3 - "$ts" "$blockkey_run"'))
        self.assertLess(shell.index('collect(sys.argv[1], sys.argv[2])'), shell.index("alert.py --blockkeys-only"))
        self.assertIn("uuid.uuid4().hex", shell)
        self.assertIn('|| echo "block key collection failed" >&2', shell)


if __name__ == "__main__":
    unittest.main()
