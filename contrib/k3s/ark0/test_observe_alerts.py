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
import tempfile
import types
import unittest
from unittest.mock import mock_open, patch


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


def success(value=None, decided=None, intent_error=None):
    out = {"result": info() if value is None else value}
    if decided is not None:
        out["decided_intent"] = {"hash": digest(79999), "height": 79999, "value": decided}
    if intent_error is not None:
        out["intent_error"] = intent_error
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
                 ("OBSERVE_LOG", "SOAK_LOG", "BLOCKKEY_LOG", "PLAN", "STATE", "LOCK")}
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

    def plan(self, changes=None):
        self.files["PLAN"].write_text(json.dumps({"version": 1, "changes": [entry()] if changes is None else changes}),
                                      encoding="utf-8")

    def sample(self, offset, a=None, b=None):
        when = self.start + offset
        a = success(info(74000 + offset // 600)) if a is None else a
        b = copy.deepcopy(a) if b is None else b
        with self.files["BLOCKKEY_LOG"].open("a", encoding="utf-8") as handle:
            handle.write(json.dumps({"utc": self.alert.iso(when), "A": a, "B": b}) + "\n")
        height = str(74000 + offset // 600)
        fields = [self.alert.iso(when), height, height, "same-tip", "same-tip", "2", "2", "1", "0",
                  "Running", "Running", "Running", "ok", "ok"] + ["ready:yes restarts:0"] * 3
        with self.files["OBSERVE_LOG"].open("a", encoding="utf-8") as handle:
            handle.write(" | ".join(fields) + "\n")
        self.files["SOAK_LOG"].write_text(self.alert.iso(when) + " | 1 | 1 | 1 | ok\n", encoding="utf-8")
        return when

    def evaluate(self, when):
        before = len(self.post.call_args_list)
        self.assertEqual(self.alert.main(["alert.py"], now=when), 0)
        messages = "\n".join(call.args[0] for call in self.post.call_args_list[before:])
        self.assertNotIn("alert.py failed", messages)
        return messages

    def state(self):
        return json.loads(self.files["STATE"].read_text(encoding="utf-8"))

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
        self.assertEqual(self.state()["blockkeys"]["unplanned"], {})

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


class ProbeTests(unittest.TestCase):
    def setUp(self):
        # Load the helper definitions from the deployed shell's Python heredoc.
        source = script("observe.sh").split('python3 - "$ts" "$statusA" "$statusB" <<\'PY\'\n', 1)[1]
        source = source.split('sample = {"utc": sys.argv[1]', 1)[0]
        self.probe = types.ModuleType("deployed_probe")
        exec(compile(source, str(MANIFEST) + ":observe.sh", "exec"), self.probe.__dict__)

    def test_cli_method_not_found_code_is_preserved_without_stderr(self):
        result = self.probe.failure("error code: -32601\nerror message:\nMethod not found\n", 89)
        self.assertEqual(result, {"code": -32601, "exit_status": 89, "kind": "rpc"})
        result = self.probe.failure("client connection refused", 1)
        self.assertEqual(result, {"code": None, "exit_status": 1, "kind": "client"})

    def test_probe_recovers_intent_from_hash_pinned_headers(self):
        value = info(80000)
        value["last_change"] = {"height": 80000, "result": "landed", "block": digest(80000)}
        landing = {"hash": digest(80000), "height": 80000, "previousblockhash": digest(79999)}
        intent = {"hash": digest(79999), "height": 79999, "version": 1 << 6}
        with patch("builtins.open", mock_open(read_data=json.dumps(value))), \
                patch.object(self.probe, "header", side_effect=[(landing, None), (intent, None)]) as header:
            result = self.probe.result("a", 0)
        self.assertEqual(result["result"], value)
        self.assertEqual(result["decided_intent"], {"hash": digest(79999), "height": 79999, "value": True})
        self.assertEqual([call.args for call in header.call_args_list], [("a", digest(80000)), ("a", digest(79999))])


if __name__ == "__main__":
    unittest.main()
