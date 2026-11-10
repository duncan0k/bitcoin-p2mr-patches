#!/usr/bin/env python3
# Copyright (c) 2026 The Bitcoin Core developers
# Distributed under the MIT software license, see the accompanying
# file COPYING or http://www.opensource.org/licenses/mit-license.php.
"""Exercise the deployed alert.py with fixture logs, no nodes or network.

Run on Linux: python3 contrib/k3s/ark0/test_observe_alerts.py
All fingerprints and block hashes below are synthetic; there are no keys.
"""

import copy
import json
from pathlib import Path
import stat
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch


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


def probe():
    """Load the helper definitions from the deployed shell's Python heredoc."""
    source = script("observe.sh").split('blockkey_sequence="$(python3 - "$ts" <<\'PY\'\n', 1)[1]
    source = source.split("print(collect(sys.argv[1]))", 1)[0]
    module = types.ModuleType("deployed_probe")
    exec(compile(source, str(MANIFEST) + ":observe.sh", "exec"), module.__dict__)
    return module


def digest(value):
    return "%064x" % value


def algorithm(value):
    return {"k": 1, "n": 1, "keys": [{"sha256": digest(value)}]}


def entry():
    return {"effective_height": 80000, "record_sha256": digest(10),
            "mldsa44_sha256": digest(11), "slhdsa128s_sha256": digest(12)}


def pending(intent=None):
    return {"effective_height": 80000, "record_sha256": digest(10), "intent": intent,
            "mldsa44": algorithm(11), "slhdsa128s": algorithm(12)}


def info(tip=74000, change=None):
    return {
        "height": 73000, "cold_key_sha256": digest(1), "initial_anchor": digest(2) + ":0",
        "min_delay": 1920, "max_delay": 20160, "intent_bit": 6, "land_bit": 5,
        "tip_hash": digest(tip), "tip_height": tip,
        "anchor": {"outpoint": digest(3) + ":0", "state": "unspent", "created_height": 73100},
        "next_block": {"height": tip + 1, "step": None,
                       "mldsa44": algorithm(4), "slhdsa128s": algorithm(5)},
        "pending": change, "last_change": None,
        "migration": {"validated": True, "since": 73900}, "blocked_on_intent": None,
    }


def success(value=None, decided=None, intent_error=None, orphaned=None, branch_error=None):
    out = {"result": info() if value is None else value}
    if decided is not None:
        out["decided_intent"] = {"hash": digest(79999), "height": 79999, "value": decided}
    if intent_error is not None:
        out["intent_error"] = intent_error
    anchor = out["result"]["anchor"]
    if (branch_error is None and out["result"]["pending"] is not None
            and anchor["state"] == "unspent" and anchor["created_height"] is not None):
        out["anchor_block"] = {"hash": digest(anchor["created_height"]), "height": anchor["created_height"]}
    if orphaned is not None:
        out["orphaned_block"] = orphaned
    if branch_error is not None:
        out["branch_error"] = branch_error
    return out


def failure(code=-32601):
    return {"error": {"code": code, "kind": "rpc" if code is not None else "client", "exit_status": 1}}


class AlertTests(unittest.TestCase):
    def setUp(self):
        self.alert = types.ModuleType("deployed_alert")
        exec(compile(script("alert.py"), str(MANIFEST) + ":alert.py", "exec"), self.alert.__dict__)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        paths = {name: str(self.root / name.lower()) for name in
                 ("OBSERVE_LOG", "SOAK_LOG", "BLOCKKEY_LOG", "SEQUENCE", "EVIDENCE", "PLAN", "STATE", "LOCK")}
        self.files = {name: Path(path) for name, path in paths.items()}
        replacement = patch.multiple(self.alert, **paths)
        replacement.start()
        self.addCleanup(replacement.stop)
        replacement = patch.object(self.alert, "post", return_value=True)
        self.post = replacement.start()
        self.addCleanup(replacement.stop)
        replacement = patch.object(self.alert, "heartbeat")
        self.heartbeat = replacement.start()
        self.addCleanup(replacement.stop)
        replacement = patch.object(self.alert, "say")
        self.say = replacement.start()
        self.addCleanup(replacement.stop)
        self.start = self.alert.parse_ts("2026-11-09T00:00:00Z")
        self.sequence = 0
        self.files["EVIDENCE"].write_text(json.dumps(self.alert.empty_evidence()), encoding="utf-8")

    def plan(self, changes=None):
        self.files["PLAN"].write_text(json.dumps({"version": 1, "changes": [entry()] if changes is None else changes}),
                                      encoding="utf-8")

    def sample(self, offset, a=None, b=None, collect=True):
        when = self.start + offset
        self.sequence += 1
        self.files["SEQUENCE"].write_text(json.dumps(self.sequence), encoding="utf-8")
        a = success(info(74000 + offset // 600)) if a is None else a
        b = copy.deepcopy(a) if b is None else b
        if collect:
            with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
                handle.write(json.dumps({"sequence": self.sequence, "utc": self.alert.iso(when),
                                         "A": a, "B": b}) + "\n")
        height = str(74000 + offset // 600)
        fields = [self.alert.iso(when), height, height, "same-tip", "same-tip", "2", "2", "1", "0",
                  "Running", "Running", "Running", "ok", "ok"] + ["ready:yes restarts:0"] * 3
        with self.files["OBSERVE_LOG"].open("a", encoding="utf-8") as handle:
            handle.write(" | ".join(fields) + "\n")
        self.files["SOAK_LOG"].write_text(self.alert.iso(when) + " | 1 | 1 | 1 | ok\n", encoding="utf-8")
        return when

    def evaluate(self, when, status=0, run_utc=None, run_sequence=None):
        before = len(self.post.call_args_list)
        argv = ["alert.py", "--blockkey-run", self.alert.iso(when) if run_utc is None else run_utc,
                "--blockkey-sequence", str(self.sequence if run_sequence is None else run_sequence),
                "--blockkey-status", str(status)]
        self.assertEqual(self.alert.main(argv, now=when), 0)
        messages = "\n".join(call.args[0] for call in self.post.call_args_list[before:])
        self.assertNotIn("alert.py failed", messages)
        return messages

    def state(self):
        return json.loads(self.files["STATE"].read_text(encoding="utf-8"))

    def evidence(self):
        return json.loads(self.files["EVIDENCE"].read_text(encoding="utf-8"))

    def node_evidence(self, node="A"):
        samples = [entry["samples"][node] for entry in self.evidence()["entries"].values()
                   if node in entry["samples"]]
        self.assertEqual(len(samples), 1)
        return samples[0]

    def reset_evidence(self):
        """Use the deployed reset handler before reserving the next run."""
        collector = probe()
        collector.SEQUENCE = str(self.files["SEQUENCE"])
        collector.EVIDENCE = str(self.files["EVIDENCE"])
        collector.ALERT_LOCK = str(self.files["LOCK"])
        collector.EVIDENCE_RESET = str(self.root / "evidence-reset")
        Path(collector.EVIDENCE_RESET).write_text(json.dumps(self.sequence), encoding="utf-8")
        collector.prepare_evidence(self.sequence)
        self.assertFalse(Path(collector.EVIDENCE_RESET).exists())

    def restart(self):
        """A new process must recover evidence from the persisted files."""
        restarted = types.ModuleType("deployed_alert")
        exec(compile(script("alert.py"), str(MANIFEST) + ":alert.py", "exec"), restarted.__dict__)
        for name, path in self.files.items():
            setattr(restarted, name, str(path))
        restarted.post, restarted.heartbeat, restarted.say = self.post, self.heartbeat, self.say
        self.alert = restarted

    def ordinary_faults(self, when):
        rows = []
        for ts, tips, restarts in ((when - 3600, "1", "0"), (when, "2", "1")):
            fields = [self.alert.iso(ts), "74000", "74000", "tip-a", "tip-b", "2", "2", tips, "0",
                      "Pending", "Pending", "Pending", "FAIL", "FAIL"]
            fields += ["ready:no restarts:" + restarts] * 3
            rows.append(" | ".join(fields))
        self.files["OBSERVE_LOG"].write_text("\n".join(rows) + "\n", encoding="utf-8")
        self.files["SOAK_LOG"].write_text(self.alert.iso(when) + " | 1 | 1 | 1 | FAIL\n", encoding="utf-8")

    def assert_ordinary_faults(self, text):
        keys = ["rpc-A", "rpc-B", "stall", "split", "tips", "soak"]
        keys += ["pod-" + pod for pod in self.alert.PODS]
        keys += ["restart-" + pod for pod in self.alert.PODS]
        for key in keys:
            self.assertIn("NEW " + key + ":", text)

    def test_pre_m5_is_silent_even_with_a_bad_plan(self):
        self.files["PLAN"].write_text("{broken", encoding="utf-8")
        for offset in range(0, 8400, 600):
            self.assertEqual(self.evaluate(self.sample(offset, failure())), "")
        self.say.assert_not_called()
        self.assertFalse(self.files["STATE"].exists())
        self.assertEqual(self.heartbeat.call_count, 14)

    def test_optional_plan_missing_and_empty_approve_nothing(self):
        self.assertEqual(self.alert.load_plan(), [])
        self.plan([])
        self.assertEqual(self.alert.load_plan(), [])
        text = self.evaluate(self.sample(0, success(info(change=pending()))))
        self.assertIn("CRITICAL", text)
        self.assertIn("blockkey-unplanned-A", text)
        self.assertIn("blockkey-unplanned-B", text)

    def test_plan_is_strict(self):
        valid = {"version": 1, "changes": [entry()]}
        invalid = [[], {}, {**valid, "extra": 1}, {**valid, "version": True},
                   {**valid, "version": 1.0}, {**valid, "version": 2}, {**valid, "changes": {}},
                   {"version": 1, "changes": [entry(), entry()]}]
        for field in entry():
            missing = entry()
            del missing[field]
            invalid.append({"version": 1, "changes": [missing]})
        for field, value in [("extra", 1), ("effective_height", True), ("effective_height", 80000.0),
                             ("effective_height", 0), ("effective_height", -1),
                             ("effective_height", 2147483648), ("record_sha256", "A" * 64),
                             ("record_sha256", "g" * 64), ("mldsa44_sha256", "0" * 63),
                             ("slhdsa128s_sha256", None)]:
            invalid.append({"version": 1, "changes": [{**entry(), field: value}]})
        raw_invalid = ["{broken", '{"version":1,"version":1,"changes":[]}',
                       '{"version":1,"changes":[],"number":NaN}',
                       json.dumps(valid).replace('"effective_height": 80000',
                                                 '"effective_height": 80000, "effective_height": 80000')]
        for raw in [json.dumps(value) for value in invalid] + raw_invalid:
            with self.subTest(raw=raw):
                self.files["PLAN"].write_text(raw, encoding="utf-8")
                with self.assertRaises(ValueError):
                    self.alert.load_plan()
        self.plan()
        self.assertEqual(self.alert.load_plan(), [entry()])

    def test_malformed_plan_alerts_and_does_not_approve_pending(self):
        self.files["PLAN"].write_text("{broken", encoding="utf-8")
        text = self.evaluate(self.sample(0, success(info(change=pending()))))
        self.assertIn("blockkey-plan: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("NOTICE", text)
        text = self.evaluate(self.sample(600, success(info(change=pending()))))
        self.assertNotIn("blockkey-plan: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_plan_error_has_six_hour_cooldown_and_recovery(self):
        self.files["PLAN"].write_text("{broken", encoding="utf-8")
        self.assertIn("blockkey-plan: ERROR", self.evaluate(self.sample(0)))
        self.assertEqual(self.evaluate(self.sample(600)), "")
        self.assertIn("blockkey-plan: ERROR", self.evaluate(self.sample(21600)))
        self.plan([])
        self.assertIn("resolved: blockkey-plan", self.evaluate(self.sample(22200)))

    def test_pending_must_match_every_field(self):
        for index, field in enumerate(entry()):
            with self.subTest(field=field):
                changed = entry()
                changed[field] = 80001 if field == "effective_height" else digest(99)
                self.plan([changed])
                text = self.evaluate(self.sample(index * 600, success(info(change=pending()))))
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertNotIn("NOTICE", text)

    def test_pending_requires_both_algorithms_to_be_one_of_one(self):
        self.plan()
        value = info(change=pending())
        value["pending"]["mldsa44"]["k"] = 2
        text = self.evaluate(self.sample(0, success(value)))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_unplanned_repeats_every_run_and_clears(self):
        for offset in (0, 600, 1200):
            text = self.evaluate(self.sample(offset, success(info(change=pending()))))
            self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        text = self.evaluate(self.sample(1800))
        self.assertIn("resolved: blockkey-unplanned-A, blockkey-unplanned-B", text)
        self.assertEqual(self.evaluate(self.sample(2400)), "")

    def lifecycle(self, decision, result):
        self.plan()
        text = self.evaluate(self.sample(0, success(info(change=pending()))))
        self.assertEqual(text.count("appeared"), 1)
        self.assertIn("nodes A, B", text)
        self.assertEqual(self.evaluate(self.sample(600, success(info(change=pending())))), "")
        value = info(79999, pending(decision))
        text = self.evaluate(self.sample(1200, success(value)))
        self.assertEqual(text.count("intent " + str(decision).lower()), 1)
        self.assertNotIn("appeared", text)
        value = info(80000)
        value["last_change"] = {"height": 80000, "result": result, "block": digest(80000)}
        text = self.evaluate(self.sample(1800, success(value, decided=decision)))
        self.assertEqual(text.count(result + " in block"), 1)
        self.assertNotIn("intent " + str(decision).lower(), text)
        self.assertEqual(self.evaluate(self.sample(2400, success(value, decided=decision))), "")

    def test_planned_change_lands(self):
        self.lifecycle(True, "landed")

    def test_planned_change_lapses_without_intent(self):
        self.lifecycle(False, "lapsed")

    def test_planned_change_lapses_after_intent(self):
        self.lifecycle(True, "lapsed")

    def test_missed_intent_is_recovered_before_completion(self):
        self.plan()
        self.evaluate(self.sample(0, success(info(change=pending()))))
        for index, decision in enumerate((True, False)):
            value = info(80000)
            result = "landed" if decision else "lapsed"
            value["last_change"] = {"height": 80000, "result": result, "block": digest(80000 + index)}
            text = self.evaluate(self.sample((index + 1) * 600, success(value, decided=decision)))
            self.assertIn("intent " + str(decision).lower(), text)
            self.assertIn(result + " in block", text)
            self.assertLess(text.index("intent " + str(decision).lower()), text.index(result + " in block"))

    def test_delivered_pending_identifies_completion_after_log_rotation(self):
        self.plan()
        self.evaluate(self.sample(0, success(info(change=pending()))))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        value = info(80000)
        value["last_change"] = {"height": 80000, "result": "landed", "block": digest(80000)}
        text = self.evaluate(self.sample(600, success(value, decided=True)))
        self.assertIn("landed in block", text)
        self.assertNotIn("appeared", text)

    def test_completion_is_not_matched_by_height_alone(self):
        self.plan()
        self.evaluate(self.sample(0, success(info(change=pending()))))
        value = info(80000)
        value["anchor"]["outpoint"] = digest(90) + ":0"
        value["last_change"] = {"height": 80000, "result": "landed", "block": digest(80000)}
        self.assertEqual(self.evaluate(self.sample(600, success(value, decided=True))), "")

    def test_starting_after_completion_does_not_invent_a_record_hash(self):
        self.plan()
        value = info(80000)
        value["last_change"] = {"height": 80000, "result": "landed", "block": digest(80000)}
        self.assertEqual(self.evaluate(self.sample(0, success(value, decided=True))), "")

    def test_failed_and_unconfigured_webhooks_do_not_acknowledge_notices(self):
        self.plan()
        for index, outcome in enumerate((False, None, True)):
            self.post.return_value = outcome
            text = self.evaluate(self.sample(index * 600, success(info(change=pending()))))
            self.assertIn("appeared", text)
            self.assertEqual(self.files["STATE"].exists(), outcome is True)
        self.assertEqual(self.evaluate(self.sample(1800, success(info(change=pending())))), "")

    def test_anchor_before_h5_warns_only_every_24_hours(self):
        for offset, expected in ((0, True), (21600, False), (86400, True)):
            value = info(72000 + offset // 600)
            value["anchor"].update(state="missing", created_height=None)
            value["next_block"] = None
            text = self.evaluate(self.sample(offset, success(value)))
            self.assertEqual("blockkey-anchor-before-H5-A: WARNING" in text, expected)
            self.assertNotIn("CRITICAL", text)

    def test_anchor_becomes_critical_at_h5_without_waiting_for_warning_cooldown(self):
        value = info(72999)
        value["anchor"].update(state="missing", created_height=None)
        self.assertIn("WARNING", self.evaluate(self.sample(0, success(value))))
        value["tip_height"] = 73000
        value["tip_hash"] = digest(73000)
        text = self.evaluate(self.sample(600, success(value)))
        self.assertIn("blockkey-anchor-A: CRITICAL", text)
        self.assertNotIn("blockkey-anchor-before-H5-A: WARNING", text)
        self.assertEqual(self.evaluate(self.sample(1200, success(value))), "")
        self.assertIn("blockkey-anchor-A: CRITICAL", self.evaluate(self.sample(22200, success(value))))

    def test_any_non_unspent_anchor_is_critical_after_h5(self):
        value = info()
        value["anchor"]["state"] = "spent"
        self.assertIn("blockkey-anchor-A: CRITICAL", self.evaluate(self.sample(0, success(value))))

    def test_migration_grace_reminder_and_reset(self):
        value = info()
        value["migration"] = {"validated": False, "since": None}
        for offset in (0, 3600, 7200):
            self.assertEqual(self.evaluate(self.sample(offset, success(value))), "")
        self.assertIn("blockkey-migration-A: WARNING", self.evaluate(self.sample(7800, success(value))))
        self.assertEqual(self.evaluate(self.sample(8400, success(value))), "")
        self.assertIn("blockkey-migration-A: WARNING", self.evaluate(self.sample(29400, success(value))))
        self.assertIn("resolved: blockkey-migration-A", self.evaluate(self.sample(30000)))
        self.assertEqual(self.evaluate(self.sample(30600, success(value))), "")

    def test_transient_error_does_not_erase_migration_time(self):
        value = info()
        value["migration"]["validated"] = False
        self.evaluate(self.sample(0, success(value)))
        self.assertEqual(self.evaluate(self.sample(3600, failure(-28))), "")
        self.assertIn("blockkey-migration-A: WARNING", self.evaluate(self.sample(7800, success(value))))

    def test_blocked_intent_needs_same_hash_on_consecutive_runs(self):
        value = info()
        value["blocked_on_intent"] = {"hash": digest(50), "height": 79999}
        self.assertEqual(self.evaluate(self.sample(0, success(value))), "")
        self.assertIn("blockkey-blocked-A: WARNING", self.evaluate(self.sample(600, success(value))))
        self.assertEqual(self.evaluate(self.sample(1200, success(value))), "")
        value["blocked_on_intent"]["hash"] = digest(51)
        text = self.evaluate(self.sample(1800, success(value)))
        self.assertIn("resolved: blockkey-blocked-A", text)
        self.assertNotIn("blockkey-blocked-A: WARNING", text)
        self.assertIn("blockkey-blocked-A: WARNING", self.evaluate(self.sample(2400, success(value))))
        self.assertIn("resolved: blockkey-blocked-A", self.evaluate(self.sample(3000)))

    def test_failed_sample_breaks_blocked_intent_consecutiveness(self):
        value = info()
        value["blocked_on_intent"] = {"hash": digest(50), "height": 79999}
        self.assertEqual(self.evaluate(self.sample(0, success(value))), "")
        self.assertEqual(self.evaluate(self.sample(600, failure(-28))), "")
        self.assertEqual(self.evaluate(self.sample(1200, success(value))), "")

    def test_nodes_disagree_on_anchor_at_same_tip(self):
        a, b = info(), info()
        b["anchor"]["outpoint"] = digest(90) + ":0"
        text = self.evaluate(self.sample(0, success(a), success(b)))
        self.assertIn("blockkey-disagreement: CRITICAL", text)
        self.assertIn("disagree on anchor", text)

    def test_nodes_disagree_on_pending_at_same_tip(self):
        self.plan()
        a, b = info(change=pending(True)), info(change=pending(False))
        text = self.evaluate(self.sample(0, success(a), success(b)))
        self.assertIn("blockkey-disagreement: CRITICAL", text)
        self.assertIn("disagree on pending", text)
        self.assertNotIn("blockkey-unplanned", text)

    def test_different_tips_do_not_report_state_disagreement(self):
        a, b = info(), info(74001)
        b["anchor"]["outpoint"] = digest(90) + ":0"
        self.assertEqual(self.evaluate(self.sample(0, success(a), success(b))), "")
        b["tip_hash"] = a["tip_hash"]
        self.assertEqual(self.evaluate(self.sample(600, success(a), success(b))), "")

    def test_half_roll_grace_and_reset_in_both_directions(self):
        for offset in (0, 7200):
            self.assertEqual(self.evaluate(self.sample(offset, success(), failure())), "")
        self.assertIn("blockkey-roll: WARNING", self.evaluate(self.sample(7800, success(), failure())))
        self.assertEqual(self.evaluate(self.sample(8400, success(), failure())), "")
        self.assertIn("resolved: blockkey-roll", self.evaluate(self.sample(9000)))
        self.assertEqual(self.evaluate(self.sample(9600, failure(), success())), "")
        self.assertEqual(self.evaluate(self.sample(16800, failure(), success())), "")
        text = self.evaluate(self.sample(17400, failure(), success()))
        self.assertIn("blockkey-roll: WARNING", text)
        self.assertIn("only on node B", text)

    def test_other_rpc_errors_follow_existing_two_sample_rule(self):
        for index, code in enumerate((-1, -28, None)):
            with self.subTest(code=code):
                offset = index * 1800
                self.assertEqual(self.evaluate(self.sample(offset, failure(code))), "")
                text = self.evaluate(self.sample(offset + 600, failure(code)))
                self.assertIn("blockkey-rpc-A: WARNING", text)
                self.assertIn("blockkey-rpc-B: WARNING", text)
                self.assertIn("resolved: blockkey-rpc-A", self.evaluate(self.sample(offset + 1200)))

    def test_malformed_rpc_result_is_not_absent(self):
        self.assertEqual(self.evaluate(self.sample(0, {"result": {}})), "")
        text = self.evaluate(self.sample(600, {"result": {}}))
        self.assertIn("blockkey-rpc-A: WARNING", text)

    def test_intent_header_error_keeps_primary_state_and_retries(self):
        self.plan()
        self.evaluate(self.sample(0, success(info(change=pending()))))
        value = info(80000)
        value["last_change"] = {"height": 80000, "result": "lapsed", "block": digest(80000)}
        text = self.evaluate(self.sample(600, success(value, intent_error={"code": -1})))
        self.assertIn("lapsed in block", text)
        self.assertNotIn("blockkey-rpc-A: WARNING", text)
        text = self.evaluate(self.sample(1200, success(value, intent_error={"code": -1})))
        self.assertIn("blockkey-rpc-A: WARNING", text)
        text = self.evaluate(self.sample(1800, success(value, decided=False)))
        self.assertIn("intent false", text)
        self.assertIn("resolved: blockkey-rpc-A", text)
        self.assertNotIn("lapsed in block", text)

    def test_rpc_failure_does_not_resolve_an_unplanned_change(self):
        self.evaluate(self.sample(0, success(info(change=pending()))))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        for offset in (600, 1200):
            text = self.evaluate(self.sample(offset, failure(-28)))
            self.assertIn("blockkey-unplanned-A: CRITICAL", text)
            self.assertNotIn("resolved: blockkey-unplanned", text)
        self.assertIn("resolved:", self.evaluate(self.sample(1800)))
        self.assertEqual(self.evidence()["entries"], {})

    def retain_unplanned(self, unreadable):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        original = self.node_evidence()
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.restart()
        text = self.evaluate(self.sample(600, unreadable, failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)
        self.assertEqual(self.node_evidence(), original)
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.restart()
        for offset in (1200, 1800):
            text = self.evaluate(self.sample(offset, failure(-28), failure()))
            self.assertIn("blockkey-unplanned-A: CRITICAL", text)
            self.assertNotIn("resolved: blockkey-unplanned", text)
        text = self.evaluate(self.sample(2400, success(info(75001)), failure()))
        self.assertIn("resolved:", text)
        self.assertIn("blockkey-unplanned-A", text.partition("resolved:")[2])
        self.assertEqual(self.evidence()["entries"], {})

    def test_unreadable_anchor_null_does_not_resolve_unplanned(self):
        value = info(75001)
        value["anchor"].update(state="missing", created_height=None)
        value["next_block"] = None
        self.retain_unplanned(success(value))

    def test_rebuilding_null_does_not_resolve_unplanned(self):
        value = info(75001)
        value["migration"] = {"validated": False, "since": None}
        self.retain_unplanned(success(value))

    def test_lower_validated_tip_null_does_not_resolve_unplanned(self):
        self.retain_unplanned(success(info(74999)))

    def test_missing_rpc_does_not_resolve_unplanned_after_restart(self):
        self.retain_unplanned(failure())

    def test_rpc_failure_keeps_tip_evidence_after_restart(self):
        self.retain_unplanned(failure(-28))

    def test_same_tip_cannot_contradict_its_own_pending_state(self):
        self.retain_unplanned(success(info(75000)))

    def test_clock_step_back_still_records_a_higher_unplanned_tip(self):
        self.evaluate(self.sample(600, success(info(75000, pending())), failure()))
        self.evaluate(self.sample(300, success(info(75001, pending())), failure()))
        self.assertEqual(self.node_evidence()["tip_height"], 75001)
        self.restart()
        text = self.evaluate(self.sample(900, success(info(75000)), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_lower_pending_does_not_reduce_the_recovery_height(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.evaluate(self.sample(600, success(info(74000, pending())), failure()))
        evidence = self.node_evidence()
        self.assertEqual(evidence["tip_height"], 75000)
        self.assertEqual(evidence["tip_hash"], digest(75000))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.restart()
        text = self.evaluate(self.sample(1200, success(info(74001)), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_old_high_healthy_history_cannot_clear_newer_evidence(self):
        self.sample(0, success(info(76000)), failure())
        self.evaluate(self.sample(600, success(info(75000, pending())), failure()))
        self.restart()
        text = self.evaluate(self.sample(1200, success(info(74999)), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertEqual(self.node_evidence()["tip_height"], 75000)

    def test_real_reorg_removing_unplanned_change_resolves_once(self):
        changed = info(75000, pending())
        changed["anchor"].update(outpoint=digest(90) + ":0", created_height=74900)
        self.evaluate(self.sample(0, success(changed), failure()))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.restart()
        reorganized = info(75000)
        reorganized["tip_hash"] = digest(99)
        text = self.evaluate(self.sample(600, success(reorganized), failure()))
        self.assertIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(self.evidence()["entries"], {})
        self.assertEqual(self.evaluate(self.sample(1200, success(reorganized), failure())), "")

    def test_full_plan_can_resolve_at_the_same_validated_tip(self):
        changed = info(75000, pending())
        self.evaluate(self.sample(0, success(changed), failure()))
        self.plan()
        text = self.evaluate(self.sample(600, success(changed), failure()))
        self.assertIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(self.evidence()["entries"], {})

    def test_new_plan_cannot_use_old_state_to_clear_an_unreadable_node(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.plan()
        unreadable = info(75001)
        unreadable["anchor"].update(state="missing", created_height=None)
        unreadable["next_block"] = None
        text = self.evaluate(self.sample(600, success(unreadable), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_undelivered_unplanned_evidence_survives_both_rpcs_disappearing(self):
        self.post.return_value = False
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.assertFalse(self.files["STATE"].exists())
        self.restart()
        text = self.evaluate(self.sample(600, failure(), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.post.return_value = True
        text = self.evaluate(self.sample(1200, failure(), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertEqual(self.node_evidence()["tip_height"], 75000)

    def test_delivery_state_loss_cannot_reclassify_evidence_using_a_new_plan(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        original = self.node_evidence()
        self.plan()
        for offset, damage in ((600, None), (1200, "{broken"), (1800, "[" * 2000 + "0" + "]" * 2000)):
            with self.subTest(damage=damage):
                if damage is None:
                    self.files["STATE"].unlink()
                else:
                    self.files["STATE"].write_text(damage, encoding="utf-8")
                self.restart()
                text = self.evaluate(self.sample(offset, failure(), failure()))
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertNotIn("resolved: blockkey-unplanned", text)
                self.assertNotIn("blockkey-evidence: ERROR", text)
                self.assertEqual(self.node_evidence(), original)
                self.assertNotIn("unplanned", self.state()["blockkeys"])

    def test_evidence_loss_rebuilds_pending_even_if_the_current_plan_approves_it(self):
        self.plan()
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.assertEqual(self.evidence()["entries"], {})
        for offset, damage in ((600, None), (1200, "{broken"), (1800, "[" * 2000 + "0" + "]" * 2000)):
            with self.subTest(damage=damage is None):
                self.files["STATE"].unlink(missing_ok=True)
                if damage is None:
                    self.files["EVIDENCE"].unlink()
                else:
                    self.files["EVIDENCE"].write_text(damage, encoding="utf-8")
                self.restart()
                text = self.evaluate(self.sample(offset, failure(), failure()))
                self.assertIn("blockkey-evidence: ERROR", text)
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertNotIn("resolved: blockkey-unplanned", text)
                self.assertEqual(self.node_evidence()["sequence"], 1)
        self.reset_evidence()
        text = self.evaluate(self.sample(2400, success(info(74000, pending())), failure()))
        self.assertIn("blockkey-unplanned-A", text.partition("resolved:")[2])
        self.assertEqual(self.evidence()["entries"], {})

    def test_unreadable_evidence_rebuilds_without_suppressing_other_alerts(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.plan()
        when = self.sample(3600, failure(), failure())
        self.ordinary_faults(when)
        original_open = open

        def unreadable(path, *args, **kwargs):
            if str(path) == self.alert.EVIDENCE:
                raise PermissionError("unreadable evidence")
            return original_open(path, *args, **kwargs)

        with patch("builtins.open", side_effect=unreadable):
            text = self.evaluate(when)
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assert_ordinary_faults(text)

    def test_missing_evidence_and_log_are_reported_and_recovery_is_not_invented(self):
        self.files["EVIDENCE"].unlink()
        when = self.sample(0, collect=False)
        text = self.evaluate(when, status=1)
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertEqual(self.evidence()["entries"], {})

    def test_unreadable_log_commits_incomplete_recovery_without_claiming_coverage(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.files["EVIDENCE"].unlink()
        when = self.sample(600, failure(), failure())
        with patch.object(self.alert, "read_blockkeys", side_effect=PermissionError("unreadable log")):
            text = self.evaluate(when)
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertTrue(self.evidence()["recovery_incomplete"])
        text = self.evaluate(self.sample(1200, failure(), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertEqual(self.node_evidence()["sequence"], 1)

    def test_rebuild_reads_evidence_outside_the_old_log_tail(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.plan()
        with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
            for index in range(12):
                self.sequence += 1
                sample = {"sequence": self.sequence, "utc": self.alert.iso(self.start + (index + 1) * 600),
                          "A": failure(), "B": failure(), "padding": "x" * 100000}
                handle.write(json.dumps(sample) + "\n")
        self.assertGreater(self.files["BLOCKKEY_LOG"].stat().st_size, 1024 * 1024)
        self.files["EVIDENCE"].unlink()
        self.files["STATE"].unlink()
        text = self.evaluate(self.sample(7800, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertEqual(self.node_evidence()["sequence"], 1)

    def test_healthy_history_does_not_clear_a_surviving_ledger(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.sample(600, success(info(75001)), failure())
        self.restart()
        text = self.evaluate(self.sample(1200, failure(-28), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_clock_rollback_recovery_survives_restart_rpc_failure_and_ledger_loss(self):
        self.evaluate(self.sample(600, success(info(75000, pending())), failure()))
        text = self.evaluate(self.sample(300, success(info(75001)), failure()))
        self.assertIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(self.evidence()["entries"], {})
        self.assertEqual(self.evidence()["sequence"], 2)
        self.restart()
        text = self.evaluate(self.sample(900, failure(-28), failure()))
        self.assertNotIn("blockkey-unplanned", text)
        self.assertEqual(self.evidence()["entries"], {})
        self.files["EVIDENCE"].unlink()
        self.files["STATE"].unlink()
        self.restart()
        text = self.evaluate(self.sample(1200, failure(-28), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertNotIn("blockkey-unplanned", text)
        self.assertEqual(self.evidence()["entries"], {})

    def test_current_approval_has_no_tip_height_condition(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.plan()
        text = self.evaluate(self.sample(600, success(info(74000, pending())), failure()))
        self.assertIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(self.evidence()["entries"], {})

    def test_current_plan_approval_still_requires_a_readable_validated_node(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        original = self.node_evidence()
        self.plan()
        for index, fault in enumerate(("state", "height", "error", "migration")):
            with self.subTest(fault=fault):
                value = info(74000, pending())
                if fault == "state":
                    value["anchor"]["state"] = "missing"
                elif fault == "height":
                    value["anchor"]["created_height"] = None
                elif fault == "error":
                    value["anchor"]["error"] = "anchor unreadable"
                else:
                    value["migration"]["validated"] = False
                text = self.evaluate(self.sample((index + 1) * 600, success(value), failure()))
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertNotIn("resolved: blockkey-unplanned", text)
                self.assertEqual(self.node_evidence(), original)

    def test_new_plan_cannot_replay_an_old_pending_to_approve_it(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.sample(600, success(info(75000, pending())), failure())
        self.plan()
        self.restart()
        text = self.evaluate(self.sample(1200, failure(), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_another_node_cannot_clear_the_nodes_evidence(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.plan()
        text = self.evaluate(self.sample(600, failure(), success(info(75001))))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(self.node_evidence()["tip_height"], 75000)

    def test_lower_reorganization_retains_evidence_until_a_same_height_replacement(self):
        changed = info(75000, pending())
        changed["anchor"].update(outpoint=digest(90) + ":0", created_height=74900)
        self.evaluate(self.sample(0, success(changed), failure()))
        reorganized = info(74950)
        reorganized["tip_hash"] = digest(99)
        text = self.evaluate(self.sample(600, success(reorganized), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertEqual(self.node_evidence()["tip_height"], 75000)
        self.restart()
        text = self.evaluate(self.sample(1200, failure(-28), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        reorganized = info(75000)
        reorganized["tip_hash"] = digest(100)
        text = self.evaluate(self.sample(1800, success(reorganized), failure()))
        self.assertIn("blockkey-unplanned-A", text.partition("resolved:")[2])
        self.assertEqual(self.evidence()["entries"], {})

    def test_records_and_anchors_have_independent_entries(self):
        first = info(75000, pending())
        self.evaluate(self.sample(0, success(first), failure()))
        second = copy.deepcopy(first)
        second["pending"]["record_sha256"] = digest(20)
        second["tip_height"], second["tip_hash"] = 75001, digest(75001)
        self.evaluate(self.sample(600, success(second), failure()))
        third = copy.deepcopy(second)
        third["anchor"]["outpoint"] = digest(90) + ":0"
        third["tip_height"], third["tip_hash"] = 75002, digest(75002)
        self.evaluate(self.sample(1200, success(third), failure()))
        self.assertEqual(len(self.evidence()["entries"]), 3)
        self.plan([{**entry(), "record_sha256": digest(20)}])
        text = self.evaluate(self.sample(1800, success(third), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(len(self.evidence()["entries"]), 2)
        self.assertTrue(all(item["anchor"] == first["anchor"]["outpoint"]
                            for item in self.evidence()["entries"].values()))

    def test_node_approval_does_not_clear_the_other_nodes_evidence(self):
        self.evaluate(self.sample(0, success(info(75000, pending()))))
        self.plan()
        text = self.evaluate(self.sample(600, success(info(74000, pending())), failure()))
        self.assertIn("blockkey-unplanned-B: CRITICAL", text)
        self.assertIn("blockkey-unplanned-A", text.partition("resolved:")[2])
        remaining = next(iter(self.evidence()["entries"].values()))
        self.assertEqual(set(remaining["samples"]), {"B"})

    def test_evidence_is_saved_even_when_no_webhook_is_configured(self):
        self.post.return_value = None
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.assertFalse(self.files["STATE"].exists())
        self.assertEqual(self.node_evidence()["sequence"], 1)
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.plan()
        self.restart()
        text = self.evaluate(self.sample(600, failure(), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_failed_evidence_commit_cannot_announce_recovery(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        original = self.evidence()
        self.plan()
        original_replace = self.alert.os.replace

        def fail_evidence(source, target):
            if target == self.alert.EVIDENCE:
                raise OSError("cannot commit evidence")
            return original_replace(source, target)

        with patch.object(self.alert.os, "replace", side_effect=fail_evidence):
            text = self.evaluate(self.sample(600, success(info(74000, pending())), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)
        self.assertEqual(self.evidence(), original)

    def test_evidence_commit_syncs_file_then_renames_then_syncs_directory(self):
        calls = []
        original_sync, original_replace = self.alert.os.fsync, self.alert.os.replace

        def sync(fd):
            calls.append("directory" if stat.S_ISDIR(self.alert.os.fstat(fd).st_mode) else "file")
            original_sync(fd)

        def replace(source, target):
            calls.append("replace")
            original_replace(source, target)

        with patch.object(self.alert.os, "fsync", side_effect=sync), \
                patch.object(self.alert.os, "replace", side_effect=replace):
            self.assertTrue(self.alert.save_evidence(self.alert.empty_evidence()))
        self.assertEqual(calls, ["file", "replace", "directory"])

    def test_deeply_nested_plan_is_isolated_and_other_alerts_still_work(self):
        self.files["PLAN"].write_text("[" * 2000 + "0" + "]" * 2000, encoding="utf-8")
        when = self.sample(0, success(info(change=pending())))
        self.ordinary_faults(when)
        text = self.evaluate(when)
        self.assertIn("blockkey-plan: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assert_ordinary_faults(text)
        self.assertEqual(self.heartbeat.call_count, 1)

    def test_deeply_nested_plan_stays_silent_without_either_rpc(self):
        self.files["PLAN"].write_text("[" * 2000 + "0" + "]" * 2000, encoding="utf-8")
        when = self.sample(0, failure(), failure())
        self.ordinary_faults(when)
        with patch.object(self.alert, "load_plan", side_effect=AssertionError("must not read a plan")):
            text = self.evaluate(when)
        self.assertNotIn("blockkey-", text)
        self.assert_ordinary_faults(text)
        self.assertEqual(self.heartbeat.call_count, 1)

    def test_every_plan_read_exception_is_isolated(self):
        for index, error in enumerate((PermissionError, RecursionError, RuntimeError, MemoryError)):
            with self.subTest(error=error.__name__):
                self.files["STATE"].unlink(missing_ok=True)
                when = self.sample(index * 600)
                self.ordinary_faults(when)
                with patch.object(self.alert, "load_plan", side_effect=error("plan failed")):
                    text = self.evaluate(when)
                self.assertIn("blockkey-plan: ERROR", text)
                self.assert_ordinary_faults(text)

    def test_sequence_gap_breaks_consecutive_rules(self):
        blocked = info()
        blocked["blocked_on_intent"] = {"hash": digest(50), "height": 79999}
        self.evaluate(self.sample(0, success(blocked)))
        self.sequence += 1
        text = self.evaluate(self.sample(600, success(blocked)))
        self.assertNotIn("blockkey-blocked-", text)
        text = self.evaluate(self.sample(1200, success(blocked)))
        self.assertIn("blockkey-blocked-A: WARNING", text)

    def test_current_sample_requires_its_exact_sequence(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        when = self.sample(600, success(info(75001)), failure())
        text = self.evaluate(when, run_sequence=self.sequence - 1)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_duplicate_or_regressing_sequence_cannot_clear_evidence(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.sequence = 0
        text = self.evaluate(self.sample(600, success(info(75001)), failure()))
        self.assertIn("blockkey-data: ERROR", text)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_failed_collection_is_visible_and_ordinary_alerts_work(self):
        self.assertEqual(self.evaluate(self.sample(0)), "")
        when = self.sample(3600, collect=False)
        self.ordinary_faults(when)
        text = self.evaluate(when, status=1)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assert_ordinary_faults(text)
        self.assertTrue(self.state()["blockkeys"]["collection_failed"])
        self.assertEqual(self.heartbeat.call_count, 2)
        text = self.evaluate(self.sample(4200))
        self.assertIn("blockkey-collection", text.partition("resolved:")[2])
        self.assertFalse(self.state()["blockkeys"]["collection_failed"])

    def test_collection_failure_cooldown_does_not_hide_ordinary_recovery(self):
        when = self.sample(0, collect=False)
        self.ordinary_faults(when)
        self.assertIn("blockkey-collection: ERROR", self.evaluate(when, status=1))
        text = self.evaluate(self.sample(600, collect=False), status=1)
        self.assertIn("resolved:", text)
        self.assertNotIn("blockkey-collection: ERROR", text)
        self.assertIn("blockkey-collection: ERROR",
                      self.evaluate(self.sample(21600, collect=False), status=1))

    def test_collection_success_requires_matching_fresh_sample(self):
        self.sample(0)
        for offset, run_utc in ((600, self.alert.iso(self.start + 600)),
                                (1800, self.alert.iso(self.start))):
            with self.subTest(offset=offset):
                text = self.evaluate(self.sample(offset, collect=False), run_utc=run_utc)
                self.assertIn("blockkey-collection", self.state()["blockkeys"]["sent"])
                self.assertNotIn("blockkey-anchor-", text)

    def test_no_explicit_collection_status_is_a_collection_failure(self):
        self.sample(0)
        self.assertEqual(self.alert.main(["alert.py"], now=self.start), 0)
        self.assertIn("blockkey-collection: ERROR", self.post.call_args.args[0])

    def test_unreadable_blockkey_log_does_not_stop_ordinary_alerts(self):
        when = self.sample(0)
        self.ordinary_faults(when)
        with patch.object(self.alert, "read_blockkeys", side_effect=PermissionError("unreadable block key log")):
            text = self.evaluate(when)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assert_ordinary_faults(text)

    def test_collection_and_data_faults_keep_stale_log_alerts_working(self):
        self.sample(0)
        self.files["BLOCKKEY_LOG"].write_text("{broken\n", encoding="utf-8")
        text = self.evaluate(self.start + 40000, status=1)
        for key in ("observe", "soak-stale"):
            self.assertIn("NEW " + key + ":", text)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertIn("blockkey-data: ERROR", text)

    def test_failed_writer_cannot_acknowledge_a_matching_recovery_line(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        text = self.evaluate(self.sample(600, success(info(75001)), failure()), status=1)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_failed_append_breaks_consecutive_runs_after_restart(self):
        blocked = info()
        blocked["blocked_on_intent"] = {"hash": digest(50), "height": 79999}
        self.evaluate(self.sample(0, success(blocked)))
        self.evaluate(self.sample(600, collect=False), status=1)
        self.restart()
        text = self.evaluate(self.sample(1200, success(blocked)))
        self.assertNotIn("blockkey-blocked-", text)
        text = self.evaluate(self.sample(1800, success(blocked)))
        self.assertIn("blockkey-blocked-A: WARNING", text)

    def test_malformed_lines_are_data_faults_and_other_alerts_work(self):
        self.sample(-600)
        malformed = ["{broken", "[]", "{}", '{"utc":7,"A":{},"B":{}}',
                     '{"utc":"bad","A":{},"B":{}}', '{"utc":"bad","utc":"bad","A":{},"B":{}}',
                     '{"utc":NaN,"A":{},"B":{}}', "[" * 2000 + "0" + "]" * 2000]
        with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
            handle.write("\n".join(malformed) + "\n")
        when = self.sample(0, success(info(change=pending())))
        self.ordinary_faults(when)
        text = self.evaluate(when)
        self.assertIn("blockkey-data: ERROR", text)
        self.assertIn("8 malformed line(s)", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("blockkey-collection", text)
        self.assert_ordinary_faults(text)
        text = self.evaluate(self.sample(600, success(info(change=pending()))))
        self.assertNotIn("blockkey-data: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_malformed_latest_keeps_evidence_across_restart_and_rpc_failure(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        original = self.node_evidence()
        self.files["BLOCKKEY_LOG"].write_text('{"utc":', encoding="utf-8")
        self.restart()
        text = self.evaluate(self.sample(600, collect=False))
        self.assertIn("blockkey-data: ERROR", text)
        self.assertIn("blockkey-collection: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertEqual(self.node_evidence(), original)
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.restart()
        text = self.evaluate(self.sample(1200, failure(-28), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_malformed_line_breaks_blocked_intent_consecutiveness(self):
        value = info()
        value["blocked_on_intent"] = {"hash": digest(50), "height": 79999}
        self.evaluate(self.sample(0, success(value)))
        with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
            handle.write("{broken\n")
        text = self.evaluate(self.sample(600, success(value)))
        self.assertIn("blockkey-data: ERROR", text)
        self.assertNotIn("blockkey-blocked-", text)
        self.assertIn("blockkey-blocked-A: WARNING", self.evaluate(self.sample(1200, success(value))))

    def test_malformed_line_breaks_rpc_error_consecutiveness(self):
        self.evaluate(self.sample(0, failure(-28)))
        with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
            handle.write("{broken\n")
        text = self.evaluate(self.sample(600, failure(-28)))
        self.assertIn("blockkey-data: ERROR", text)
        self.assertNotIn("blockkey-rpc-", text)
        self.assertIn("blockkey-rpc-A: WARNING", self.evaluate(self.sample(1200, failure(-28))))

    def test_unplanned_also_repeats_after_a_small_clock_step_back(self):
        self.evaluate(self.sample(600, success(info(change=pending()))))
        text = self.evaluate(self.sample(300, success(info(change=pending()))))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)

    def test_new_intent_block_after_reorg_gets_its_own_notice(self):
        self.plan()
        self.evaluate(self.sample(0, success(info(change=pending()))))
        value = info(79999, pending(True))
        self.assertIn("intent true", self.evaluate(self.sample(600, success(value))))
        value["tip_hash"] = digest(90)
        text = self.evaluate(self.sample(1200, success(value)))
        self.assertIn("intent true", text)
        self.assertNotIn("appeared", text)

    def test_old_state_format_still_works(self):
        self.files["STATE"].write_text(json.dumps({"firing": {}, "sent": 0}), encoding="utf-8")
        self.assertEqual(self.evaluate(self.sample(0)), "")
        self.assertIn("blockkey-unplanned-A: CRITICAL",
                      self.evaluate(self.sample(600, success(info(change=pending())))))

    def test_ordinary_rpc_alert_and_recovery_still_work(self):
        self.sample(0)
        self.sample(600)
        self.files["OBSERVE_LOG"].write_text(self.files["OBSERVE_LOG"].read_text().replace(" | ok | ok | ",
                                                                                       " | FAIL | ok | "),
                                             encoding="utf-8")
        text = self.evaluate(self.start + 600)
        self.assertIn("NEW rpc-A", text)
        self.assertNotIn("blockkey-", text)
        self.assertIn("resolved: rpc-A", self.evaluate(self.sample(1200)))

    def test_no_all_clear_while_a_block_key_problem_is_still_firing(self):
        value = info()
        value["anchor"].update(state="missing", created_height=None)
        self.evaluate(self.sample(0, success(value)))
        self.files["STATE"].write_text(json.dumps({**self.state(), "firing": {"rpc-A": "earlier"}}), encoding="utf-8")
        text = self.evaluate(self.sample(600, success(value)))
        self.assertIn("resolved: rpc-A", text)
        self.assertNotIn("all clear", text)


    def test_lost_evidence_after_rotation_stays_incomplete_until_restored(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        backup = self.files["EVIDENCE"].read_text(encoding="utf-8")
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.files["EVIDENCE"].unlink()
        self.plan()
        for offset, current in ((600, failure()), (1200, failure(-28)),
                                (1800, success(info(75001))), (2400, success(info(75000, pending())))):
            with self.subTest(offset=offset):
                self.restart()
                text = self.evaluate(self.sample(offset, current, failure()))
                self.assertIn("blockkey-evidence: ERROR", text)
                self.assertIn("evidence recovery incomplete", text)
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertNotIn("resolved: blockkey-unplanned", text)
                self.assertTrue(self.evidence()["recovery_incomplete"])
        self.files["EVIDENCE"].write_text(backup, encoding="utf-8")
        self.restart()
        text = self.evaluate(self.sample(3000, failure(), failure()))
        self.assertNotIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("recovery_incomplete", self.evidence())
        text = self.evaluate(self.sample(3600, success(info(75001)), failure()))
        self.assertIn("blockkey-unplanned-A", text.partition("resolved:")[2])

    def test_incomplete_recovery_survives_delivery_state_loss_until_reset(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.files["EVIDENCE"].unlink()
        text = self.evaluate(self.sample(600, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)
        self.files["STATE"].unlink()
        self.restart()
        text = self.evaluate(self.sample(1200, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertTrue(self.evidence()["recovery_incomplete"])
        self.reset_evidence()
        checkpoint = self.sequence
        self.assertEqual(self.evidence()["sequence"], checkpoint)
        self.restart()
        text = self.evaluate(self.sample(1800, failure(), failure()))
        self.assertNotIn("blockkey-evidence: ERROR", text)
        self.assertNotIn("recovery_incomplete", self.evidence())

    def test_counter_exists_without_evidence_is_never_a_silent_first_start(self):
        self.files["EVIDENCE"].unlink()
        text = self.evaluate(self.sample(0, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertTrue(self.evidence()["recovery_incomplete"])
        self.restart()
        self.assertIn("blockkey-evidence: ERROR", self.evaluate(self.sample(600, failure(), failure())))

    def test_unreadable_evidence_keeps_recovery_incomplete_on_later_runs(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        original_open = open

        def unreadable(path, *args, **kwargs):
            if str(path) == self.alert.EVIDENCE:
                raise PermissionError("unreadable evidence")
            return original_open(path, *args, **kwargs)

        with patch("builtins.open", side_effect=unreadable):
            text = self.evaluate(self.sample(600, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)
        self.assertTrue(self.evidence()["recovery_incomplete"])
        self.restart()
        text = self.evaluate(self.sample(1200, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_lower_reorganization_resolves_with_current_orphan_proof(self):
        changed = info(75000, pending())
        changed["anchor"].update(outpoint=digest(90) + ":0", created_height=74900)
        self.evaluate(self.sample(0, success(changed), failure()))
        self.assertEqual(self.node_evidence()["created_block"], digest(74900))
        self.files["BLOCKKEY_LOG"].write_text("", encoding="utf-8")
        self.restart()
        orphaned = {"hash": digest(74900), "height": 74900, "confirmations": -1}
        text = self.evaluate(self.sample(600, success(info(74950), orphaned=orphaned), failure()))
        self.assertIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual(self.evidence()["entries"], {})
        self.assertEqual(self.evaluate(self.sample(1200, success(info(74950)), failure())), "")

    def test_orphaned_change_clears_even_when_another_change_is_pending(self):
        changed = info(75000, pending())
        changed["anchor"].update(outpoint=digest(90) + ":0", created_height=74900)
        self.evaluate(self.sample(0, success(changed), failure()))
        replacement = info(74950, pending())
        replacement["pending"]["record_sha256"] = digest(20)
        orphaned = {"hash": digest(74900), "height": 74900, "confirmations": -1}
        text = self.evaluate(self.sample(600, success(replacement, orphaned=orphaned), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned-A", text)
        self.assertEqual({value["record_sha256"] for value in self.evidence()["entries"].values()}, {digest(20)})

    def test_lower_reorganization_requires_matching_current_trustworthy_proof(self):
        changed = info(75000, pending())
        changed["anchor"].update(outpoint=digest(90) + ":0", created_height=74900)
        self.evaluate(self.sample(0, success(changed), failure()))
        original = self.node_evidence()
        orphaned = {"hash": digest(74900), "height": 74900, "confirmations": -1}
        same = info(74950)
        same["anchor"]["outpoint"] = changed["anchor"]["outpoint"]
        missing = info(74950)
        missing["anchor"].update(state="missing", created_height=None)
        rebuilding = info(74950)
        rebuilding["migration"]["validated"] = False
        cases = [
            (success(info(74950), orphaned={**orphaned, "confirmations": 1}), failure(), 0),
            (success(info(74950), orphaned={**orphaned, "hash": digest(99)}), failure(), 0),
            (success(info(74950), orphaned={**orphaned, "height": 74899}), failure(), 0),
            (success(same, orphaned=orphaned), failure(), 0),
            (success(missing, orphaned=orphaned), failure(), 0),
            (success(rebuilding, orphaned=orphaned), failure(), 0),
            (failure(), success(info(74950), orphaned=orphaned), 0),
            (success(info(74950), orphaned=orphaned), failure(), 1),
            (success(info(74950), branch_error={"code": None, "kind": "client"}), failure(), 0),
        ]
        for index, (a, b, status) in enumerate(cases):
            with self.subTest(index=index):
                text = self.evaluate(self.sample((index + 1) * 600, a, b), status=status)
                self.assertIn("blockkey-unplanned-A: CRITICAL", text)
                self.assertNotIn("resolved: blockkey-unplanned-A", text)
                self.assertEqual(self.node_evidence(), original)

    def test_historical_orphan_proof_cannot_clear_a_surviving_ledger(self):
        changed = info(75000, pending())
        changed["anchor"].update(outpoint=digest(90) + ":0", created_height=74900)
        self.evaluate(self.sample(0, success(changed), failure()))
        orphaned = {"hash": digest(74900), "height": 74900, "confirmations": -1}
        self.sample(600, success(info(74950), orphaned=orphaned), failure())
        self.restart()
        text = self.evaluate(self.sample(1200, failure(-28), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_older_evidence_without_creation_hash_keeps_existing_clearing_rules(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        evidence = self.evidence()
        for entry_value in evidence["entries"].values():
            for seen in entry_value["samples"].values():
                del seen["created_block"]
                del seen["created_height"]
        self.files["EVIDENCE"].write_text(json.dumps(evidence), encoding="utf-8")
        self.restart()
        orphaned = {"hash": digest(73100), "height": 73100, "confirmations": -1}
        value = info(74950)
        value["anchor"]["outpoint"] = digest(90) + ":0"
        text = self.evaluate(self.sample(600, success(value, orphaned=orphaned), failure()))
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("blockkey-evidence: ERROR", text)
        text = self.evaluate(self.sample(1200, success(info(75001)), failure()))
        self.assertIn("resolved: blockkey-unplanned-A", text)

    def test_huge_sequence_is_a_gap_and_normal_samples_still_advance(self):
        blocked = info()
        blocked["blocked_on_intent"] = {"hash": digest(50), "height": 79999}
        self.evaluate(self.sample(0, success(blocked)))
        corrupt = {"sequence": 1000000000, "utc": self.alert.iso(self.start + 600),
                   "A": success(info(75000, pending())), "B": failure()}
        with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(corrupt) + "\n")
        text = self.evaluate(self.sample(600, success(blocked)))
        self.assertIn("blockkey-data: ERROR", text)
        self.assertNotIn("blockkey-collection: ERROR", text)
        self.assertNotIn("blockkey-blocked-A: WARNING", text)
        self.assertEqual(self.evidence()["sequence"], 2)
        self.assertEqual(self.evidence()["entries"], {})
        text = self.evaluate(self.sample(1200, success(blocked)))
        self.assertIn("blockkey-blocked-A: WARNING", text)
        self.assertEqual(self.evidence()["sequence"], 3)
        rows = self.files["BLOCKKEY_LOG"].read_text(encoding="utf-8").splitlines()
        self.files["BLOCKKEY_LOG"].write_text("\n".join(
            row for row in rows if json.loads(row)["sequence"] != 1000000000) + "\n", encoding="utf-8")
        self.restart()
        text = self.evaluate(self.sample(1800, success(blocked)))
        self.assertNotIn("blockkey-collection: ERROR", text)
        self.assertEqual(self.evidence()["sequence"], 4)

    def test_rebuild_uses_only_current_and_one_previous_log(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        log = self.files["BLOCKKEY_LOG"]
        log.rename(str(log) + ".2")
        other = info(75001, pending())
        other["pending"]["record_sha256"] = digest(20)
        self.sample(600, success(other), failure())
        log.rename(str(log) + ".1")
        self.files["EVIDENCE"].unlink()
        self.files["STATE"].unlink()
        text = self.evaluate(self.sample(1200, failure(), failure()))
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertTrue(self.evidence()["recovery_incomplete"])
        self.assertEqual({value["record_sha256"] for value in self.evidence()["entries"].values()}, {digest(20)})

    def test_oversized_retained_logs_are_bounded_even_before_collector_rotation(self):
        self.evaluate(self.sample(0, success(info(75000, pending())), failure()))
        log = self.files["BLOCKKEY_LOG"]
        old = log.read_text(encoding="utf-8")
        oversized = old + " " * (self.alert.BLOCKKEY_LOG_MAX + 100) + "\n"
        log.write_text(oversized, encoding="utf-8")
        Path(str(log) + ".1").write_text(oversized, encoding="utf-8")
        self.files["EVIDENCE"].unlink()
        when = self.sample(600, failure(), failure())
        with patch.object(self.alert, "tail", wraps=self.alert.tail) as reads:
            text = self.evaluate(when)
        key_reads = [call.args for call in reads.call_args_list if call.args[0].startswith(str(log))]
        self.assertEqual(key_reads, [(str(log) + ".1", 2 * 1024 * 1024), (str(log), 2 * 1024 * 1024)])
        self.assertTrue(self.evidence()["recovery_incomplete"])
        self.assertEqual(self.evidence()["entries"], {})
        self.assertIn("blockkey-evidence: ERROR", text)
        self.assertIn("blockkey-unplanned-A: CRITICAL", text)
        self.assertNotIn("resolved: blockkey-unplanned", text)

    def test_ordinary_delivery_and_heartbeat_precede_failed_blockkey_evaluation(self):
        when = self.sample(0)
        self.ordinary_faults(when)
        calls = []

        def post(text):
            calls.append("ordinary" if "NEW rpc-A:" in text else "blockkeys")
            return True

        def read(*args):
            calls.append("read-blockkeys")
            raise RuntimeError("block key evaluation failed")

        with patch.object(self.alert, "post", side_effect=post), \
                patch.object(self.alert, "heartbeat", side_effect=lambda: calls.append("heartbeat")), \
                patch.object(self.alert, "read_blockkeys", side_effect=read):
            self.assertEqual(self.alert.main(["alert.py", "--blockkey-run", self.alert.iso(when),
                                             "--blockkey-sequence", str(self.sequence), "--blockkey-status", "0"],
                                            now=when), 0)
        self.assertEqual(calls, ["ordinary", "heartbeat", "read-blockkeys", "blockkeys"])


class ProbeTests(unittest.TestCase):
    def setUp(self):
        self.probe = probe()
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for name in ("BLOCKKEY_LOG", "SEQUENCE", "SEQUENCE_LOCK", "EVIDENCE", "EVIDENCE_RESET", "ALERT_LOCK"):
            setattr(self.probe, name, str(self.root / name.lower()))

    def test_cli_method_not_found_code_is_preserved_without_stderr(self):
        result = self.probe.failure("error code: -32601\nerror message:\nMethod not found\n", 89)
        self.assertEqual(result, {"code": -32601, "exit_status": 89, "kind": "rpc"})
        result = self.probe.failure("client connection refused", 1)
        self.assertEqual(result, {"code": None, "exit_status": 1, "kind": "client"})

    def test_rpc_stderr_is_redacted_in_memory_without_opening_files(self):
        private = "private configuration contents"
        call = types.SimpleNamespace(returncode=1, stdout="", stderr=private)
        with patch.object(self.probe.subprocess, "run", return_value=call) as rpc, \
                patch("builtins.open", side_effect=AssertionError("raw RPC output must not be written")):
            value = self.probe.result("a")
        self.assertEqual(value, {"error": {"code": None, "exit_status": 1, "kind": "client"}})
        self.assertNotIn(private, json.dumps(value))
        rpc.assert_called_once_with(["bitcoin-cli", "-conf=/tmp/a.conf", "-datadir=/tmp",
                                     "-rpcclienttimeout=10", "getblockkeyinfo"],
                                    capture_output=True, text=True, check=False)

    def test_collector_exit_status_is_passed_to_alert(self):
        source = script("observe.sh")
        section = source[source.index("# Deliver the established alerts"):]
        for status in (0, 1):
            with self.subTest(status=status):
                # Exercise the deployed shell handoff without executing the
                # Python collector or contacting a node.
                stub = ('ts=2026-11-09T00:00:00Z\n'
                        'python3() {\n'
                        '    if [ "$1" = "-" ]; then\n'
                        '        if [ %d -eq 0 ]; then printf "7\\n"; fi\n'
                        '        return %d\n'
                        '    fi\n'
                        '    printf "%%s\\n" "$@"\n'
                        '}\n') % (status, status)
                call = subprocess.run(["sh", "-c", stub + section], capture_output=True, text=True, check=True)
                self.assertEqual(call.stdout.splitlines(),
                                 ["/script/alert.py", "--ordinary-only",
                                  "/script/alert.py", "--blockkeys-only", "--blockkey-run", "2026-11-09T00:00:00Z",
                                  "--blockkey-sequence", "7" if status == 0 else "0",
                                  "--blockkey-status", str(status)])

    def test_counter_orders_samples_even_when_the_clock_moves_backwards(self):
        with patch.object(self.probe, "result", return_value=failure()):
            self.assertEqual(self.probe.collect("2026-11-09T00:10:00Z"), 1)
            self.assertEqual(self.probe.collect("2026-11-09T00:05:00Z"), 2)
        self.assertEqual(json.loads(Path(self.probe.SEQUENCE).read_text(encoding="utf-8")), 2)
        samples = [json.loads(line) for line in Path(self.probe.BLOCKKEY_LOG).read_text(encoding="utf-8").splitlines()]
        self.assertEqual([sample["sequence"] for sample in samples], [1, 2])
        self.assertGreater(samples[0]["utc"], samples[1]["utc"])

    def test_failed_collection_reserves_a_number_without_reusing_it(self):
        with patch.object(self.probe, "result", side_effect=OSError("collection interrupted")):
            with self.assertRaises(OSError):
                self.probe.collect("2026-11-09T00:00:00Z")
        self.assertEqual(json.loads(Path(self.probe.SEQUENCE).read_text(encoding="utf-8")), 1)
        self.assertFalse(Path(self.probe.BLOCKKEY_LOG).exists())
        with patch.object(self.probe, "result", return_value=failure()):
            self.assertEqual(self.probe.collect("2026-11-09T00:10:00Z"), 2)
        sample = json.loads(Path(self.probe.BLOCKKEY_LOG).read_text(encoding="utf-8"))
        self.assertEqual(sample["sequence"], 2)

    def test_counter_loss_or_corruption_never_restarts_numbering(self):
        with patch.object(self.probe, "result", return_value=failure()):
            self.probe.collect("2026-11-09T00:00:00Z")
        for damage in (None, "{broken", "true", "0"):
            with self.subTest(damage=damage):
                if damage is None:
                    Path(self.probe.SEQUENCE).unlink()
                else:
                    Path(self.probe.SEQUENCE).write_text(damage, encoding="utf-8")
                with patch.object(self.probe, "result") as rpc:
                    with self.assertRaises(ValueError):
                        self.probe.collect("2026-11-09T00:10:00Z")
                rpc.assert_not_called()

    def test_counter_is_synced_before_probing_and_log_is_synced_afterwards(self):
        calls = []
        original_sync, original_replace = self.probe.os.fsync, self.probe.os.replace

        def sync(fd):
            calls.append("directory" if stat.S_ISDIR(self.probe.os.fstat(fd).st_mode) else "file")
            original_sync(fd)

        def replace(source, target):
            calls.append("replace")
            original_replace(source, target)

        def rpc(node, evidence, sequence):
            self.assertEqual(json.loads(Path(self.probe.SEQUENCE).read_text(encoding="utf-8")), 1)
            self.assertEqual(calls, ["file", "replace", "directory", "file", "replace", "directory"])
            return failure()

        with patch.object(self.probe.os, "fsync", side_effect=sync), \
                patch.object(self.probe.os, "replace", side_effect=replace), \
                patch.object(self.probe, "result", side_effect=rpc):
            self.assertEqual(self.probe.collect("2026-11-09T00:00:00Z"), 1)
        self.assertEqual(calls, ["file", "replace", "directory", "file", "replace", "directory", "file", "directory"])

    def test_probe_recovers_intent_from_hash_pinned_headers(self):
        value = info(80000)
        value["last_change"] = {"height": 80000, "result": "landed", "block": digest(80000)}
        landing = {"hash": digest(80000), "height": 80000, "previousblockhash": digest(79999)}
        intent = {"hash": digest(79999), "height": 79999, "version": 1 << 6}
        call = types.SimpleNamespace(returncode=0, stdout=json.dumps(value), stderr="")
        with patch.object(self.probe.subprocess, "run", return_value=call), \
                patch.object(self.probe, "header", side_effect=[(landing, None), (intent, None)]) as header:
            result = self.probe.result("a")
        self.assertEqual(result["result"], value)
        self.assertEqual(result["decided_intent"], {"hash": digest(79999), "height": 79999, "value": True})
        self.assertEqual([call.args for call in header.call_args_list], [("a", digest(80000)), ("a", digest(79999))])


    def test_true_first_start_initializes_evidence_before_probing(self):
        with patch.object(self.probe, "result", return_value=failure()):
            self.probe.collect("2026-11-09T00:00:00Z")
        self.assertEqual(json.loads(Path(self.probe.EVIDENCE).read_text(encoding="utf-8")),
                         {"version": 1, "sequence": 0, "entries": {}})

    def test_reset_marker_must_name_the_current_sequence(self):
        with patch.object(self.probe, "result", return_value=failure()):
            self.probe.collect("2026-11-09T00:00:00Z")
        evidence = {"version": 1, "sequence": 1, "entries": {}, "recovery_incomplete": True}
        Path(self.probe.EVIDENCE).write_text(json.dumps(evidence), encoding="utf-8")
        for marker in ("0", "2", "true", '"1"', "{broken"):
            with self.subTest(marker=marker):
                Path(self.probe.EVIDENCE_RESET).write_text(marker, encoding="utf-8")
                with patch.object(self.probe, "result") as rpc:
                    with self.assertRaises(ValueError):
                        self.probe.collect("2026-11-09T00:10:00Z")
                rpc.assert_not_called()
                self.assertEqual(json.loads(Path(self.probe.SEQUENCE).read_text(encoding="utf-8")), 1)
                self.assertEqual(json.loads(Path(self.probe.EVIDENCE).read_text(encoding="utf-8")), evidence)
        Path(self.probe.EVIDENCE_RESET).write_text("1\n", encoding="utf-8")
        with patch.object(self.probe, "result", return_value=failure()):
            self.assertEqual(self.probe.collect("2026-11-09T00:10:00Z"), 2)
        self.assertFalse(Path(self.probe.EVIDENCE_RESET).exists())
        self.assertEqual(json.loads(Path(self.probe.EVIDENCE).read_text(encoding="utf-8")),
                         {"version": 1, "sequence": 1, "entries": {}})

    def test_previous_log_also_prevents_restarting_a_missing_counter(self):
        Path(self.probe.BLOCKKEY_LOG + ".1").write_text("{}\n", encoding="utf-8")
        with patch.object(self.probe, "result") as rpc:
            with self.assertRaises(ValueError):
                self.probe.collect("2026-11-09T00:00:00Z")
        rpc.assert_not_called()

    def test_rotation_keeps_only_current_and_previous_at_most_two_mib_each(self):
        limit = self.probe.BLOCKKEY_LOG_MAX
        self.assertEqual(limit, 2 * 1024 * 1024)
        with patch.object(self.probe, "result", return_value=failure()):
            self.probe.collect("2026-11-09T00:00:00Z")
            log = Path(self.probe.BLOCKKEY_LOG)
            old = b'{"old":true}\n'
            previous = old * (limit // len(old))
            log.write_bytes(previous)
            self.probe.collect("2026-11-09T00:10:00Z")
            self.assertEqual(Path(str(log) + ".1").read_bytes(), previous)
            self.assertEqual(json.loads(log.read_text(encoding="utf-8"))["sequence"], 2)
            newer = b'{"newer":true}\n'
            previous = newer * (limit // len(newer))
            log.write_bytes(previous)
            self.probe.collect("2026-11-09T00:20:00Z")
        self.assertEqual(Path(str(log) + ".1").read_bytes(), previous)
        self.assertEqual(json.loads(log.read_text(encoding="utf-8"))["sequence"], 3)
        for path in (log, Path(str(log) + ".1")):
            self.assertLessEqual(path.stat().st_size, limit)
        self.assertFalse(Path(str(log) + ".2").exists())

    def test_oversized_legacy_logs_are_trimmed_to_complete_lines(self):
        limit = self.probe.BLOCKKEY_LOG_MAX
        with patch.object(self.probe, "result", return_value=failure()):
            self.probe.collect("2026-11-09T00:00:00Z")
            log = Path(self.probe.BLOCKKEY_LOG)
            row = b'{"padding":"' + b"x" * 100000 + b'"}\n'
            for path in (log, Path(str(log) + ".1")):
                path.write_bytes(row * (limit // len(row) + 2))
                self.assertGreater(path.stat().st_size, limit)
            self.probe.collect("2026-11-09T00:10:00Z")
        for path in (log, Path(str(log) + ".1")):
            self.assertLessEqual(path.stat().st_size, limit)
            for line in path.read_text(encoding="utf-8").splitlines():
                self.assertIsInstance(json.loads(line), dict)

    def test_probe_records_creation_hash_in_the_same_sample_and_pins_its_tip(self):
        value = info(75000, pending())
        call = types.SimpleNamespace(returncode=0, stdout=json.dumps(value), stderr="")
        with patch.object(self.probe.subprocess, "run", return_value=call), \
                patch.object(self.probe, "block_hash", side_effect=[(digest(73100), None),
                                                                  (digest(75000), None)]) as hashes:
            result = self.probe.result("a")
        self.assertEqual(result["anchor_block"], {"hash": digest(73100), "height": 73100})
        self.assertEqual([call.args for call in hashes.call_args_list], [("a", 73100), ("a", 75000)])

    def test_branch_change_during_collection_does_not_publish_creation_proof(self):
        value = info(75000, pending())
        call = types.SimpleNamespace(returncode=0, stdout=json.dumps(value), stderr="")
        with patch.object(self.probe.subprocess, "run", return_value=call), \
                patch.object(self.probe, "block_hash", side_effect=[(digest(73100), None), (digest(99), None)]):
            result = self.probe.result("a")
        self.assertEqual(result["result"], value)
        self.assertIn("branch_error", result)
        self.assertNotIn("anchor_block", result)
        self.assertNotIn("orphaned_block", result)

    def test_orphan_checks_are_by_hash_and_bounded_to_one_per_node_per_run(self):
        entries = {str(index): {"anchor": digest(index) + ":0",
                               "samples": {"A": {"created_height": 73000 + index,
                                                 "created_block": digest(73000 + index)}}}
                   for index in range(10, 15)}
        checked = []

        def header(node, block):
            checked.append(block)
            return {"hash": block, "height": int(block, 16), "confirmations": -1}, None

        for sequence in range(1, 6):
            with patch.object(self.probe, "header", side_effect=header) as headers, \
                    patch.object(self.probe, "block_hash", return_value=(digest(74950), None)):
                extra, error = self.probe.branch_evidence("a", info(74950), {"entries": entries}, sequence)
            self.assertIsNone(error)
            self.assertEqual(extra["orphaned_block"]["confirmations"], -1)
            headers.assert_called_once()
        self.assertEqual(set(checked), {digest(73000 + index) for index in range(10, 15)})

    def test_an_active_creation_block_is_not_published_as_orphaned(self):
        retained = {"entries": {"record": {"anchor": digest(90) + ":0",
                                           "samples": {"A": {"created_height": 74900,
                                                             "created_block": digest(74900)}}}}}
        for confirmations in (0, 1, 51):
            with self.subTest(confirmations=confirmations):
                old = {"hash": digest(74900), "height": 74900, "confirmations": confirmations}
                with patch.object(self.probe, "header", return_value=(old, None)):
                    extra, error = self.probe.branch_evidence("a", info(74950), retained, 1)
                self.assertIsNone(error)
                self.assertNotIn("orphaned_block", extra)


if __name__ == "__main__":
    unittest.main()
