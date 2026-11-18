#!/usr/bin/env python3
"""Exercise the M5-K producer on a custom signet, with public test keys only.

  python3 test_m5k_producer.py --builddir <M5-build> --srcdir <M5-source>
  python3 test_m5k_producer.py --unit --srcdir <M5-source>

The unit checks use real block/transaction formats and mocked RPC/signers, without
running Core. The integration checks require Linux, the M5-K binaries and signer.
Temporary state is removed unless --keep is given. No live deployment is contacted.
"""
import argparse
import copy
from contextlib import contextmanager
import hashlib
import json
import os
import shutil
import subprocess
import sys
import uuid
from types import SimpleNamespace
from unittest.mock import patch

from test_m4b_producer import Env, check, fake_signer, load_ark0, raises

H5 = 125
MIN_DELAY = 5
MAX_DELAY = 500


@contextmanager
def unit_directory():
    # Inherit the workspace ACL on Windows; Python's tempfile mode 0700 can
    # exclude a restricted test account. The deployed producer uses POSIX 0700.
    directory = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".m5k-unit-" + uuid.uuid4().hex)
    os.mkdir(directory)
    try:
        yield directory
    finally:
        shutil.rmtree(directory)


def algorithm(pubkey):
    return {"k": 1, "n": 1, "keys": [{"sha256": hashlib.sha256(pubkey).hexdigest(), "pubkey": pubkey.hex()}]}


def key_set(keys):
    return {"mldsa44": algorithm(keys.mldsa44), "slhdsa128s": algorithm(keys.slhdsa128s)}


def template(height=H5):
    return {"height": height, "version": 0x20000000, "previousblockhash": "12" * 32,
            "signet_challenge": "51", "curtime": 1700000000, "mintime": 1699999999,
            "bits": "207fffff", "coinbasevalue": 5_000_000_000, "transactions": []}


def state(keys, height=H5):
    return {"height": H5, "min_delay": MIN_DELAY, "max_delay": MAX_DELAY,
            "intent_bit": 6, "land_bit": 5, "tip_hash": "12" * 32, "tip_height": height - 1,
            "initial_anchor": "34" * 32 + ":0", "anchor": {"outpoint": "34" * 32 + ":0", "state": "unspent"},
            "next_block": {**key_set(keys), "height": height, "step": None}, "pending": None}


def unit_module(src, directory):
    return load_ark0({**os.environ, "ARK0_HOME": directory,
                      "ARK0_MINER_PATH": os.path.join(src, "contrib", "signet", "miner"),
                      "ARK0_PQ_BLOCK_FROM": "2", "ARK0_SLH_BLOCK_FROM": "110",
                      "ARK0_PRODUCER_STATE_DIR": os.path.join(directory, "state")})


def test_rpc_command_override_unit(m):
    original_prefix = ["fixture-cli", "-signet", "-fixture"]
    prefix = original_prefix.copy()

    def command(wallet, node, /):
        return prefix

    response = subprocess.CompletedProcess([], 0, b'{"height": 2}\n', b"")
    with patch.object(m, "_cmd", command), patch.object(m.subprocess, "run", return_value=response) as calls:
        results = [
            m.cli("getblockcount"),
            m.cli_json("getblockchaininfo", wallet=False),
            m.cli_try("validateaddress", "fixture", wallet=False),
            m.block_key_info(),
            m.block_key_info(rpcwait=True),
        ]
    check(results == ['{"height": 2}', {"height": 2}, (0, '{"height": 2}', ""), {"height": 2}, {"height": 2}],
          "RPC helpers work with a two-argument command override")
    check([call.args[0] for call in calls.call_args_list] == [
        original_prefix + ["getblockcount"],
        original_prefix + ["getblockchaininfo"],
        original_prefix + ["-stdin", "validateaddress"],
        original_prefix + ["-stdin", "getblockkeyinfo"],
        original_prefix + ["-rpcwait", "-rpcwaittimeout=15", "-stdin", "getblockkeyinfo"],
    ], "RPC helpers preserve the override prefix and put wait flags before -stdin")
    check(prefix == original_prefix, "RPC helpers do not mutate the override's shared prefix")


def test_trial_rpc_wait_unit(m):
    import io
    from contextlib import redirect_stderr
    from unittest import TestCase

    rpc = [f"{m.BIN}/bitcoin-cli", f"-datadir={m.NODE_A}", "-signet"]
    refused = subprocess.CompletedProcess([], 1, b"", b"connection refused")
    no_method = subprocess.CompletedProcess([], 1, b"", b"Method not found")
    ready = subprocess.CompletedProcess([], 0, b'{"pending": null}', b"")
    stderr = io.StringIO()
    with patch.object(m, "BLOCK_KEYS_REQUIRED", False), \
            patch.object(m.subprocess, "run", side_effect=[refused, no_method, ready, ready]) as calls, \
            patch.object(m.time, "sleep", side_effect=[None, None, None, KeyboardInterrupt]) as sleep, \
            redirect_stderr(stderr), TestCase().assertRaises(KeyboardInterrupt):
        m.cmd_trial(SimpleNamespace(once=False, poll_interval=5))
    trial_command = rpc + ["-rpcwait", "-rpcwaittimeout=15", "-stdin", "getblockkeyinfo"]
    check([call.args[0] for call in calls.call_args_list] == [
        trial_command, trial_command, trial_command, rpc + ["-stdin", "getblockkeyinfo"],
    ], "trial keeps waiting after Method not found and stops waiting after the first valid result")
    check(stderr.getvalue().splitlines() == [
        "ALERT: trial signing failed: getblockkeyinfo failed: connection refused",
        "ALERT: trial signing failed: trial signing needs getblockkeyinfo",
    ] and [call.args for call in sleep.call_args_list] == [(5,), (5,), (5,), (5,)],
          "trial alerts on a connection error and retries on the next poll")

    with patch.object(m.subprocess, "run", return_value=ready) as calls:
        result = m.cmd_trial(SimpleNamespace(once=True, poll_interval=5))
    check(result == 0 and [call.args[0] for call in calls.call_args_list] == [trial_command],
          "single-run trial waits on its getblockkeyinfo call")

    tmpl = subprocess.CompletedProcess([], 0, json.dumps(template()).encode(), b"")
    with patch.object(m.subprocess, "run", side_effect=[tmpl, refused]) as calls, \
            patch.object(m, "alert") as alert:
        check(raises(m.mine_block, "getblockkeyinfo failed: connection refused"),
              "mining propagates getblockkeyinfo connection errors")
    alert.assert_called_once_with("getblockkeyinfo failed: connection refused")
    check([call.args[0] for call in calls.call_args_list] == [
        rpc + ["getblocktemplate", '{"rules":["signet","segwit"]}'],
        rpc + ["-stdin", "getblockkeyinfo"],
    ], "mining retains the original getblocktemplate and getblockkeyinfo commands")


def unit_checks(src):
    from test_framework.messages import COutPoint, CTransaction, CTxIn, CTxOut
    from test_framework.signet_keys import (
        SignetKeyRecord, SignetKeySet, signet_key_next, signet_key_ref,
        signet_key_record_script, signet_keys_network,
    )
    from test_framework.signet_pq import witness_commitment_index
    keys = SignetKeySet(bytes([1]) * 1312, bytes([2]) * 32)
    following = SignetKeySet(bytes([3]) * 1312, keys.slhdsa128s)
    with unit_directory() as directory:
        m = unit_module(src, directory)
        with m.producer_lock():
            check(raises(lambda: m.producer_lock().__enter__(), "another producer"), "concurrent producer is refused")
        with m.producer_lock():
            check(True, "a closed process lock can be reacquired")
        info = state(keys)
        info["next_block"].update(step="intent", announce=key_set(following))
        block, index = m.prepare_key_block(template(), b"\x51", info, intent=True)
        c = witness_commitment_index(block)
        check(index == c - 1 and signet_key_ref(block) is not None and signet_key_next(block) == following,
              "real formats put PQH1/PQA1/PQN1 at c-1/c-2/c-3")
        old, _ = m.prepare_key_block(template(H5 - 1), b"\x51", state(keys, H5 - 1))
        check(signet_key_ref(old) is None and signet_key_next(old) is None, "below H5 no M5 outputs are inserted")
        changed = copy.deepcopy(info)
        changed["next_block"]["mldsa44"]["keys"][0]["sha256"] = "00" * 32
        check(raises(lambda: m.rpc_key_set(changed["next_block"]), "SHA256"), "RPC fingerprint mismatch stops assembly")
        with patch.object(m, "cli_try", return_value=(1, "", "connection refused")):
            check(raises(m.block_key_info, "getblockkeyinfo failed"), "RPC transport failure never selects the legacy path")
        with patch.object(m, "cli_try", return_value=(1, "", "Method not found")):
            check(m.block_key_info() is None, "a pre-M5 node can use the legacy path")
            with patch.object(m, "BLOCK_KEYS_REQUIRED", True):
                check(raises(m.block_key_info, "getblockkeyinfo failed"), "required M5 RPC cannot silently disappear")
        with patch.object(m, "cli_stdin", return_value="bad-keyrot-record"):
            check(m.proposal(block) == "bad-keyrot-record", "proposal rejection uses bitcoin-cli's unquoted string")
        # Directory selection must work after bootstrap hashes have become stale.
        from test_framework.signet_pq import signet_pq_keygen
        seed = hashlib.sha256(b"unit key directory").digest()
        pubkey, secret = signet_pq_keygen(seed)
        key_dir = os.path.join(directory, "keys")
        os.mkdir(key_dir)
        with open(os.path.join(key_dir, "seed"), "w") as f:
            f.write(seed.hex())
        selected = SignetKeySet(pubkey, keys.slhdsa128s)
        with patch.object(m, "PQ_BLOCK_KEY_DIR", key_dir), patch.object(m, "SLH_BLOCK_KEY_FILE", "test.key"), \
                patch("test_framework.signet_slh.program_slh_pubkey", return_value=keys.slhdsa128s):
            check(m.signing_keys(selected) == secret and m.signing_keys(following) is None,
                  "directory SHA256 selects an available key and reports missing N")
        m.remember_refused_landing("aa" * 32)
        check(m.lapse_requested("aa" * 32) and not m.lapse_requested("bb" * 32), "refused landing persists for only its record")
        with open(m.MANUAL_LAPSE, "w"):
            pass
        check(m.lapse_requested("bb" * 32), "an empty manual marker requests a lapse")
        os.unlink(m.MANUAL_LAPSE)

        # Exercise scheduling without cryptography; the node precheck is the
        # authority for the signature and the rest of the K rules.
        tx = CTransaction()
        tx.vin = [CTxIn(COutPoint(int("34" * 32, 16), 0))]
        effective = H5 + MIN_DELAY + 102
        record = SignetKeyRecord(signet_keys_network(b"\x51"), effective, keys, following)
        tx.vout = [CTxOut(10000, b"\x51"), CTxOut(0, signet_key_record_script(record))]
        tx.nLockTime = H5
        path = os.path.join(m.KEY_CHANGE_QUEUE, "change.tx")
        with open(path, "w") as f:
            f.write(tx.serialize().hex())
        check(not m.queued_key_change(template(H5), state(keys)), "queue waits until nLockTime plus one")
        check(len(m.queued_key_change(template(H5 + 1), state(keys, H5 + 1))) == 1, "queue retries inside its own time window")
        boundary = state(keys, H5 + 1)
        boundary["pending"] = {"effective_height": H5 + 2}
        check(not m.queued_key_change(template(H5 + 1), boundary)
              and not m.queued_key_change(template(H5 + 2), boundary), "queue skips E minus one and E")
        check(not m.queued_key_change(template(H5 + 2), state(keys, H5 + 2)), "queue stops at E minus min_delay minus 100")
        stale = state(keys)
        stale["anchor"]["outpoint"] = "56" * 32 + ":0"
        m.queued_key_change(template(), stale)
        archived = os.path.join(m.KEY_CHANGE_ARCHIVE, tx.txid_hex + ".json")
        with open(archived) as f:
            check(json.load(f)["raw"] == tx.serialize().hex() and not os.path.exists(path),
                  "a temporary anchor mismatch archives the complete transaction")
        restored = m.queued_key_change(template(H5 + 1), state(keys, H5 + 1))
        check(len(restored) == 1 and not os.path.exists(archived), "a restored anchor requeues a change inside its window")
        inclusion = "67" * 32
        m.archive_key_change(*restored[0], block_hash=inclusion, height=H5 + 1)
        with patch.object(m, "cli_json", return_value={"confirmations": 1}):
            check(not m.queued_key_change(template(H5 + 1), stale), "an active inclusion stays archived")
        with patch.object(m, "cli_json", return_value={"confirmations": -1}):
            restored = m.queued_key_change(template(H5 + 1), state(keys, H5 + 1))
        check(len(restored) == 1, "a detached inclusion restores the signed change")
        m.archive_key_change(*restored[0], block_hash=inclusion, height=H5 + 1)
        check(not m.queued_key_change(template(H5 + 2), state(keys, H5 + 2)) and os.path.exists(archived),
              "an expired archived change stays archived after a reorganization")
        with open(path, "w") as f:
            f.write(tx.serialize().hex())
        m.queued_key_change(template(H5 + 2), stale)
        with open(archived) as f:
            check(json.load(f)["inclusion_block"] == inclusion,
                  "a crash leaving both copies does not erase archived inclusion metadata")
        with open(path, "w") as f:
            f.write(tx.serialize().hex())
        mined = state(keys)
        mined["anchor"].update(outpoint=tx.txid_hex + ":0", created_height=H5 + 1)
        with patch.object(m, "cli", return_value=inclusion):
            m.queued_key_change(template(H5 + 2), mined)
        with open(archived) as f:
            entry = json.load(f)
        check(entry["inclusion_block"] == inclusion and entry["inclusion_height"] == H5 + 1,
              "a restart after acceptance recovers the mined inclusion from the current anchor")
        with open(path, "w") as f:
            f.write("01")
        check(not m.queued_key_change(template(), state(keys)) and os.path.exists(path), "malformed queue entry alerts and remains for repair")
        os.unlink(path)
        stale_tip = state(keys)
        stale_tip["tip_hash"] = "ff" * 32
        check(raises(lambda: m.mine_key_block(template(), stale_tip, ()), "different tips"), "a changed tip stops assembly for retry")
        missing_anchor = state(keys, H5 - 1)
        missing_anchor["anchor"]["state"] = "missing"
        missing_anchor["next_block"] = None
        with patch.object(m, "cli_json", return_value=template(H5 - 1)), \
                patch.object(m, "block_key_info", return_value=missing_anchor), \
                patch.object(m, "cli", return_value=""), \
                patch.object(m, "legacy_mine_block", return_value=("", None, None)) as legacy:
            check(m.mine_block()[2] is None and legacy.call_count == 1, "missing A0 below H5 alerts and keeps producing")
        test_full_template_unit(m, keys)
        test_boundary_unit(m, keys, following)
        test_recovery_unit(src, keys, following)
        test_recovery_approval_unit(src, keys, following)
        test_rpc_command_override_unit(m)
        test_trial_rpc_wait_unit(m)
        test_trial_unit(m, keys)
        test_legacy_parity_unit(m)
    print("unit checks passed", flush=True)


def fake_assembly(m, info, tmpl, events):
    """Mock only RPC/crypto edges, keeping actual block assembly and weight."""
    def call(method, *args, **kwargs):
        events.append(method)
        if method == "walletprocesspsbt":
            return json.dumps({"complete": True, "psbt": "signed"})
        if method == "submitblock":
            from test_framework.messages import CBlock, from_hex
            block = from_hex(CBlock(), args[0])
            if block.nVersion & 0x60:
                with open(os.path.join(m.BLOCK_ATTEMPTS, block.hash_hex + ".json")) as f:
                    check(json.load(f) == {"block_hash": block.hash_hex, "parent_hash": tmpl["previousblockhash"],
                                          "height": tmpl["height"], "record_sha256": info["pending"]["record_sha256"],
                                          "step": "land" if block.nVersion & 0x20 else "intent",
                                          "block_hex": args[0]},
                          "the boundary attempt is durable before submitblock")
            return ""
        raise RuntimeError(f"unexpected RPC {method}")
    holder = {}
    def psbt(block, _challenge):
        holder["block"] = block
        return "unsigned"
    def sign(block, index, _tmpl, _keys, _secret):
        from test_framework.script import CScriptOp
        from test_framework.signet_pq import WITNESS_COMMITMENT_SIZE, signet_pq_push
        from test_framework.signet_slh import signet_slh_script
        events.append("sign")
        block.vtx[0].vout[index].scriptPubKey = signet_slh_script(bytes(7856))
        commitment = bytes(block.vtx[0].vout[-1].scriptPubKey)[:WITNESS_COMMITMENT_SIZE]
        block.vtx[0].vout[-1].scriptPubKey = commitment + CScriptOp.encode_op_pushdata(signet_pq_push(bytes(2420)))
        block.hashMerkleRoot = block.calc_merkle_root()
    return [patch.object(m, "signing_keys", return_value=b"secret"),
            patch.object(m, "reward_spk", return_value=b"\x51"),
            patch.object(m, "proposal", side_effect=lambda block: events.append("proposal")),
            patch.object(m, "sign_key_block", side_effect=sign),
            patch.object(m, "cli_stdin", side_effect=call),
            patch.object(m.miner, "generate_psbt", side_effect=psbt),
            patch.object(m.miner, "decode_challenge_psbt", return_value=None),
            patch.object(m.miner, "get_block_from_psbt", side_effect=lambda _: holder["block"]),
            patch.object(m.miner, "get_solution_from_psbt", return_value=bytes(76)),
            patch.object(m.miner, "finish_block", side_effect=lambda block, *_: block)]


def full_template_tx(outpoint, value, witness_script, weight):
    from test_framework.messages import CTransaction, CTxIn, CTxInWitness, CTxOut
    tx = CTransaction()
    tx.vin = [CTxIn(outpoint)]
    # A P2WSH output: with a bare OP_TRUE the transaction has 61 non-witness bytes, and the
    # mempool refuses any below 65 (tx-size-small), even with -acceptnonstdtxn.
    tx.vout = [CTxOut(value - 100000, b"\x00\x20" + hashlib.sha256(witness_script).digest())]
    tx.wit.vtxinwit = [CTxInWitness()]
    stack = tx.wit.vtxinwit[0].scriptWitness.stack = [b""] * 23 + [witness_script]
    for i in range(23):
        remaining = weight - tx.get_weight()
        size = min(400, remaining - 2 if remaining > 252 else remaining)
        stack[i] = bytes(size)
    if tx.get_weight() != weight:
        raise SystemExit("fixture transaction does not have the requested weight")
    return tx


def test_full_template_unit(m, keys):
    from contextlib import ExitStack
    from test_framework.messages import CBlock, COutPoint, CTransaction, CTxIn, CTxOut, from_hex
    tmpl = template()
    # Full-sized template with explicit nonzero fees; all serialization is real.
    for i in range(99):
        tx = CTransaction()
        tx.vin = [CTxIn(COutPoint(i + 1, 0))]
        tx.vout = [CTxOut(1, b"\x6a" + bytes(9900))]
        tmpl["transactions"].append({"data": tx.serialize().hex(), "fee": 100 + i, "txid": tx.txid_hex})
    extra = CTransaction(tx)
    extra.nLockTime = 1
    extra.vout[0].scriptPubKey = b"\x6a" + bytes(10000)
    original = copy.deepcopy(tmpl)
    events = []
    with ExitStack() as stack:
        for p in fake_assembly(m, state(keys), tmpl, events):
            stack.enter_context(p)
        raw, _, result = m.mine_key_block(tmpl, state(keys), [extra.serialize().hex()])
    block = from_hex(CBlock(), raw)
    dropped = original["transactions"][len(tmpl["transactions"]):]
    check(result is None and block.get_weight() <= 4_000_000 and len(dropped) > 0, "full signed block is trimmed to 4,000,000 WU")
    check(block.vtx[-1].serialize() == extra.serialize(), "weight trimming preserves the planned key change")
    check(block.vtx[0].vout[0].nValue == original["coinbasevalue"] - sum(t["fee"] for t in dropped), "every dropped fee is subtracted")
    check(events.count("proposal") == events.count("sign") > 1 and events.count("submitblock") == 1,
          "each rebuild is prechecked and signed; only the final block is submitted")
    from test_framework.script import CScript, OP_DROP, OP_TRUE
    from test_framework.signet_keys import SignetKeySet, signet_key_next
    witness_script = bytes(CScript([OP_DROP] * 23 + [OP_TRUE]))
    following = SignetKeySet(bytes([3]) * 1312, keys.slhdsa128s)
    record_hash = "de" * 32
    with open(m.LANDING_ALLOWLIST, "w") as f:
        f.write(record_hash + "\n")
    for reserved in (52000, 48000):
        for step in ("intent", "land"):
            info, tmpl, events = state(keys), template(), []
            info["pending"] = {"effective_height": H5 + (step == "intent"), "record_sha256": record_hash}
            info["next_block"].update(step=step, announce=key_set(following), landing=key_set(following))
            target = 4_000_000 - reserved - 1
            weights = [9000] * (target // 9000) + [target % 9000]
            for i, weight in enumerate(weights):
                tx = full_template_tx(COutPoint(i + 1, 0), 1_000_000, witness_script, weight)
                tmpl["transactions"].append({"data": tx.serialize().hex(), "fee": 100000,
                                             "weight": tx.get_weight(), "txid": tx.txid_hex})
            tmpl["coinbasevalue"] += sum(t["fee"] for t in tmpl["transactions"])
            check(sum(t["weight"] for t in tmpl["transactions"]) >= 3_947_000,
                  f"{reserved} {step}: exact full-template fixture reaches the required weight")
            original = copy.deepcopy(tmpl)
            with ExitStack() as stack:
                for p in fake_assembly(m, info, tmpl, events):
                    stack.enter_context(p)
                stack.enter_context(patch.object(m, "invalid_landing", return_value=False))
                raw, _, result = m.mine_key_block(tmpl, info, ())
            block = from_hex(CBlock(), raw)
            included = {t.txid_hex for t in block.vtx}
            fees = sum(t["fee"] for t in original["transactions"] if t["txid"] not in included)
            check(result is None and block.get_weight() <= 4_000_000
                  and block.vtx[0].vout[0].nValue == original["coinbasevalue"] - fees,
                  f"{reserved} {step}: full block fits and pays only retained fees")
            check(bool(block.nVersion & 0x40) == (step == "intent") and bool(block.nVersion & 0x20) == (step == "land")
                  and (signet_key_next(block) == following if step == "intent" else signet_key_next(block) is None),
                  f"{reserved} {step}: full-template rebuild preserves boundary layout")
            if reserved == 48000 and step == "intent":
                check(fees > 0 and events.count("proposal") > 1, "48,000 reservation forces a signed intent rebuild with fee subtraction")
    os.unlink(m.LANDING_ALLOWLIST)


def test_boundary_unit(m, keys, following):
    from contextlib import ExitStack
    from test_framework.messages import CBlock, from_hex
    from test_framework.signet_keys import signet_key_next
    info = state(keys)
    record_hash = "ab" * 32
    info["pending"] = {"effective_height": H5 + 1, "record_sha256": record_hash}
    info["next_block"].update(step="intent", announce=key_set(following))
    with open(m.LANDING_ALLOWLIST, "w") as f:
        f.write(record_hash + "\n")
    events = []
    with ExitStack() as stack:
        for p in fake_assembly(m, info, template(), events):
            stack.enter_context(p)
        stack.enter_context(patch.object(m, "sign_key_block", side_effect=RuntimeError("signer timeout")))
        check(raises(lambda: m.mine_key_block(template(), info, ()), "timeout"), "a temporary trial-sign error exits")
    check(not os.path.exists(m.MANUAL_LAPSE) and "submitblock" not in events, "timeout neither submits nor writes a lapse marker")
    # Missing N and denied approvals must remove bit and PQN1 together.
    for missing in (True, False):
        if not missing:
            os.unlink(m.LANDING_ALLOWLIST)
        events = []
        with ExitStack() as stack:
            for p in fake_assembly(m, info, template(), events):
                stack.enter_context(p)
            if missing:
                stack.enter_context(patch.object(m, "signing_keys", side_effect=lambda k: None if k == following else b"secret"))
            raw, _, _ = m.mine_key_block(template(), info, ())
        block = from_hex(CBlock(), raw)
        check(not block.nVersion & 0x40 and signet_key_next(block) is None, "missing N or allowlist refuses intent and PQN1 together")
    events = []
    from test_framework.messages import COutPoint, CTransaction, CTxIn, CTxOut
    tx = CTransaction()
    tx.vin = [CTxIn(COutPoint(1, 0))]
    tx.vout = [CTxOut(1, b"\x51")]
    queue_path = os.path.join(m.KEY_CHANGE_QUEUE, "retained.tx")
    with open(queue_path, "w") as f:
        f.write(tx.serialize().hex())
    with ExitStack() as stack:
        for p in fake_assembly(m, state(keys), template(), events):
            stack.enter_context(p)
        stack.enter_context(patch.object(m, "queued_key_change", return_value=[(queue_path, tx.serialize().hex())]))
        stack.enter_context(patch.object(m, "proposal", side_effect=["bad-key-change", None]))
        raw, _, result = m.mine_key_block(template(), state(keys), ())
    check(result is None and len(from_hex(CBlock(), raw).vtx) == 1 and os.path.exists(queue_path),
          "failed queue precheck retains the file and produces an ordinary block")
    os.unlink(queue_path)
    # These invalid tips model landings whose signatures verified before a
    # later rule failed. Only a durable, attributable attempt may cause a lapse.
    info["next_block"].update(step="land", landing=key_set(following), fallback=key_set(keys))
    info["pending"]["effective_height"] = H5
    tip = {"height": H5, "status": "invalid", "hash": "78" * 32}
    header = {"version": 0x20000020, "previousblockhash": info["tip_hash"]}
    with patch.object(m, "cli_json", side_effect=[[tip], header]):
        check(not m.invalid_landing(info), "an unowned invalid landing at E alerts without lapsing")
    owned, _ = m.prepare_key_block(template(), b"\x51", info, land=True)
    owned_tip = {**tip, "hash": owned.hash_hex}
    m.remember_attempt(owned, template(), info, "land")
    fresh = load_ark0({"ARK0_HOME": m.ARK0, "ARK0_MINER_PATH": m.MINER_PATH,
                       "ARK0_PRODUCER_STATE_DIR": m.PRODUCER_STATE})
    with patch.object(fresh, "cli_json", side_effect=[[owned_tip], header]):
        check(not fresh.lapse_requested(record_hash) and fresh.invalid_landing(info)
              and fresh.lapse_requested(record_hash), "a restart closes the rejection-to-marker crash window")
    os.unlink(m.MANUAL_LAPSE)
    with patch.object(m, "cli_json", side_effect=[[tip], {**header, "previousblockhash": "90" * 32}]):
        check(not m.invalid_landing(info), "invalid landing on another parent does not poison a reorg")
    os.unlink(os.path.join(m.BLOCK_ATTEMPTS, owned.hash_hex + ".json"))
    with open(m.LANDING_ALLOWLIST, "w") as f:
        f.write(record_hash + "\n")
    # Landing bit and key selection are one decision, on both success and lapse.
    for missing in (False, True):
        events = []
        with ExitStack() as stack:
            for p in fake_assembly(m, info, template(), events):
                stack.enter_context(p)
            stack.enter_context(patch.object(m, "cli_json", side_effect=[[tip], header]))
            if missing:
                stack.enter_context(patch.object(m, "signing_keys", side_effect=lambda k: None if k == following else b"secret"))
            signed = stack.enter_context(patch.object(m, "sign_key_block"))
            raw, _, _ = m.mine_key_block(template(), info, ())
        block = from_hex(CBlock(), raw)
        check(bool(block.nVersion & 0x20) == (not missing) and signed.call_args.args[3] == (keys if missing else following),
              "landing bit and signing keys change together")
        if not missing:
            check(not m.lapse_requested(record_hash), "an unowned invalid sibling does not prevent this producer's approved landing")
    events = []
    with ExitStack() as stack:
        for p in fake_assembly(m, info, template(), events):
            stack.enter_context(p)
        stack.enter_context(patch.object(m, "invalid_landing", return_value=False))
        stack.enter_context(patch.object(m, "proposal", return_value="bad-signet-keyland"))
        check(raises(lambda: m.mine_key_block(template(), info, ()), "proposal failed"), "a rejected landing proposal exits")
    check(not m.lapse_requested(record_hash) and "submitblock" not in events,
          "a proposal rejection is not a submitted landing attempt and never lapses")
    events = []
    with ExitStack() as stack:
        for p in fake_assembly(m, info, template(), events):
            stack.enter_context(p)
        stack.enter_context(patch.object(m, "invalid_landing", return_value=False))
        submit = m.cli_stdin
        stack.enter_context(patch.object(m, "cli_stdin", side_effect=lambda method, *a, **kw:
                                        "bad-signet-pqblk" if method == "submitblock" else submit(method, *a, **kw)))
        check(m.mine_key_block(template(), info, ())[2] == "bad-signet-pqblk", "a submitted landing rejection is returned")
    check(m.lapse_requested(record_hash), "a landing-related submitblock rejection durably lapses")
    os.unlink(m.MANUAL_LAPSE)
    os.unlink(m.LANDING_ALLOWLIST)


def test_recovery_unit(src, keys, following):
    from contextlib import ExitStack
    from test_framework.messages import CBlock, from_hex
    with unit_directory() as directory:
        m = unit_module(src, directory)
        with m.producer_lock():
            pass
        info = state(keys)
        record_hash = "cd" * 32
        info["pending"] = {"effective_height": H5, "record_sha256": record_hash}
        info["next_block"].update(step="land", landing=key_set(following), announce=key_set(following))
        block, _ = m.prepare_key_block(template(), b"\x51", info, land=True)
        raw = block.serialize().hex()
        path = os.path.join(m.BLOCK_ATTEMPTS, block.hash_hex + ".json")

        with open(m.LANDING_ALLOWLIST, "w") as f:
            f.write(record_hash + "\n")
        # An approved attempt recovers each refusal even without an invalid tip.
        for refusal in ("bad-signet-pqblk", "bad-signet-slhblk", "bad-signet-keyland", "duplicate-invalid"):
            m.remember_attempt(block, template(), info, "land")
            fresh = unit_module(src, directory)
            replayed = []
            events = []
            with ExitStack() as stack:
                for p in fake_assembly(fresh, info, template(), events):
                    stack.enter_context(p)
                submit = fresh.cli_stdin
                def call(method, *args, **kwargs):
                    if method == "submitblock" and args[0] == raw:
                        replayed.append(args[0])
                        return refusal
                    return submit(method, *args, **kwargs)
                stack.enter_context(patch.object(fresh, "cli_stdin", side_effect=call))
                tips = [] if refusal == "duplicate-invalid" else [
                    {"hash": block.hash_hex, "height": H5, "status": "headers-only"}]
                stack.enter_context(patch.object(fresh, "cli_json", return_value=tips))
                signed = fresh.sign_key_block
                landed, _, result = fresh.mine_key_block(template(), info, ())
            with open(path) as f:
                saved = json.load(f)
            check(replayed == [raw] and saved["result"] == refusal and fresh.lapse_requested(record_hash)
                  and result is None and not from_hex(CBlock(), landed).nVersion & 0x60
                  and signed.call_count == 1 and signed.call_args.args[3] == keys and events.count("submitblock") == 1,
                  f"{refusal}: replay without an invalid tip records the refusal and makes one ordinary block with P")
            if refusal == "duplicate-invalid":
                # A landing signed by its keys can still be marked for a later
                # failure; its invalid flag may also have survived a restart.
                tip = {"hash": block.hash_hex, "height": H5, "status": "invalid"}
                header = {"version": block.nVersion, "previousblockhash": info["tip_hash"]}
                with patch.object(fresh, "cli_json", side_effect=[[tip], header]):
                    check(fresh.invalid_landing(info), "an authenticated invalid landing remains attributable")
                with open(path) as f:
                    check(json.load(f)["result"] == refusal, "invalid-tip recovery preserves the durable refusal reason")
            os.unlink(m.MANUAL_LAPSE)
            # A known refusal still restores its marker after approval is withdrawn.
            os.unlink(m.LANDING_ALLOWLIST)
            with patch.object(fresh, "cli_stdin", side_effect=AssertionError("completed refusal was resubmitted")), \
                    patch.object(fresh, "signing_keys", side_effect=AssertionError("known refusal needed a signing key")):
                fresh.recover_attempts(info)
            check(fresh.lapse_requested(record_hash), "a durable refusal restores a lost lapse marker without resubmitting")
            os.unlink(m.MANUAL_LAPSE)
            with open(m.LANDING_ALLOWLIST, "w") as f:
                f.write(record_hash + "\n")

        # An approved replay checks the following keys and reuses the exact
        # candidate without reassembly. A valid duplicate also finishes it.
        for step in ("intent", "land"):
            info["next_block"]["step"] = step
            info["pending"]["effective_height"] = H5 + (step == "intent")
            candidate, _ = m.prepare_key_block(template(), b"\x51", info, intent=step == "intent", land=step == "land")
            for response in ("", "duplicate"):
                attempt = m.remember_attempt(candidate, template(), info, step)
                fresh = unit_module(src, directory)
                with patch.object(fresh, "cli_stdin", return_value=response) as submit, \
                        patch.object(fresh, "signing_keys", return_value=b"secret") as selected, \
                        patch.object(fresh, "cli_json", return_value=[]), \
                        patch.object(fresh, "prepare_key_block", side_effect=AssertionError("replay assembled another block")):
                    outcome = fresh.mine_key_block(template(), info, ())
                submit.assert_called_once_with("submitblock", attempt["block_hex"], wallet=False)
                selected.assert_called_once_with(following)
                with open(os.path.join(m.BLOCK_ATTEMPTS, candidate.hash_hex + ".json")) as f:
                    saved = json.load(f)
                check(outcome == (attempt["block_hex"], candidate.hash_hex, None) and saved["result"] == response
                      and not fresh.lapse_requested(record_hash), f"{step}: pre-submit crash and {response or 'acceptance'} do not lapse")
                with patch.object(fresh, "cli_stdin", side_effect=AssertionError("completed acceptance was resubmitted")):
                    check(fresh.recover_attempts(info) is None, "completed successful attempts are not replayed")

        info["next_block"]["step"] = "land"
        info["pending"]["effective_height"] = H5
        m.remember_attempt(block, template(), info, "land")
        with patch.object(m, "cli_stdin", side_effect=RuntimeError("RPC unavailable")), \
                patch.object(m, "signing_keys", return_value=b"secret"), patch.object(m, "cli_json", return_value=[]):
            check(raises(lambda: m.mine_key_block(template(), info, ()), "RPC unavailable"), "a temporary replay RPC error exits")
        with open(path) as f:
            check("result" not in json.load(f) and not m.lapse_requested(record_hash), "an uncertain RPC outcome stays unfinished without lapsing")
        with patch.object(m, "cli_stdin", return_value="high-hash"), \
                patch.object(m, "signing_keys", return_value=b"secret"), patch.object(m, "cli_json", return_value=[]):
            check(m.recover_attempts(info)[2] == "high-hash" and not m.lapse_requested(record_hash),
                  "an unrelated replay rejection records its outcome without lapsing")

        # Keep the earlier attribution boundary, including mismatched filenames.
        for field, value in (("parent_hash", "90" * 32), ("height", H5 + 1),
                             ("record_sha256", "ef" * 32), ("step", "intent"), ("block_hash", "78" * 32)):
            attempt = m.remember_attempt(block, template(), info, "land")
            attempt[field] = value
            m.write_state(path, json.dumps(attempt) + "\n")
            with patch.object(m, "cli_stdin", side_effect=AssertionError("unmatched attempt was resubmitted")), \
                    patch.object(m, "cli_json", side_effect=[[{"hash": block.hash_hex, "height": H5, "status": "invalid"}],
                                                            {"version": block.nVersion, "previousblockhash": info["tip_hash"]}]):
                check(m.recover_attempts(info) is None and not m.invalid_landing(info)
                      and not m.lapse_requested(record_hash), f"a mismatched {field} neither replays nor attributes an invalid tip")

        attempt = m.remember_attempt(block, template(), info, "land")
        changed = CBlock(block)
        changed.vtx = block.vtx
        changed.nTime += 1
        attempt["block_hex"] = changed.serialize().hex()
        m.write_state(path, json.dumps(attempt) + "\n")
        with patch.object(m, "cli_stdin", side_effect=AssertionError("a different stored block was submitted")), \
                patch.object(m, "signing_keys", return_value=b"secret"), patch.object(m, "cli_json", return_value=[]):
            check(raises(lambda: m.recover_attempts(info), "does not match") and not m.lapse_requested(record_hash),
                  "the stored block hash must match its own attempt before replay")

        attempt = m.remember_attempt(block, template(), info, "land")
        del attempt["block_hex"]
        m.write_state(path, json.dumps(attempt) + "\n")
        with patch.object(m, "cli_json", return_value=[]), patch.object(m, "signing_keys", return_value=b"secret"), \
                patch.object(m, "cli_stdin", side_effect=AssertionError("an identity-only attempt was submitted")):
            check(raises(lambda: m.recover_attempts(info), "unfinished block attempt has no stored block")
                  and not m.lapse_requested(record_hash),
                  "an old identity-only attempt without an invalid tip stops without fabricating a refusal")
        with open(path) as f:
            check(json.load(f) == attempt, "an unrecoverable old attempt stays unfinished")


def test_recovery_approval_unit(src, keys, following):
    from contextlib import ExitStack
    from test_framework.messages import CBlock, from_hex
    from test_framework.signet_keys import signet_key_next
    for step in ("intent", "land"):
        for reason in ("allowlist", "missing", "manual"):
            with unit_directory() as directory:
                m = unit_module(src, directory)
                with m.producer_lock():
                    pass
                info = state(keys)
                record_hash = "ab" * 32
                info["pending"] = {"effective_height": H5 + (step == "intent"), "record_sha256": record_hash}
                info["next_block"].update(step=step, announce=key_set(following), landing=key_set(following))
                with open(m.LANDING_ALLOWLIST, "w") as f:
                    f.write(record_hash + "\n")
                candidate, _ = m.prepare_key_block(template(), b"\x51", info, intent=step == "intent", land=step == "land")
                attempt = m.remember_attempt(candidate, template(), info, step)
                if reason == "allowlist":
                    os.unlink(m.LANDING_ALLOWLIST)
                if reason == "manual":
                    with open(m.MANUAL_LAPSE, "w"):
                        pass
                fresh = unit_module(src, directory)
                events = []
                with ExitStack() as stack:
                    for p in fake_assembly(fresh, info, template(), events):
                        stack.enter_context(p)
                    if reason == "missing":
                        stack.enter_context(patch.object(fresh, "signing_keys",
                                                        side_effect=lambda k: None if k == following else b"secret"))
                    stack.enter_context(patch.object(fresh, "invalid_landing",
                                                    side_effect=AssertionError("lost approval checked a refusal")))
                    stack.enter_context(patch.object(fresh, "record_attempt_result",
                                                    side_effect=AssertionError("lost approval wrote a node outcome")))
                    stack.enter_context(patch.object(fresh, "remember_refused_landing",
                                                    side_effect=AssertionError("lost approval wrote a refusal")))
                    alerts = stack.enter_context(patch.object(fresh, "alert"))
                    signed = stack.enter_context(patch.object(fresh, "sign_key_block"))
                    raw, block_hash, result = fresh.mine_key_block(template(), info, ())
                block = from_hex(CBlock(), raw)
                check(result is None and block_hash != candidate.hash_hex and raw != attempt["block_hex"]
                      and events.count("submitblock") == 1 and not block.nVersion & 0x60 and signet_key_next(block) is None
                      and signed.call_args.args[3] == keys, f"{step} {reason}: restart submits only an ordinary block with P")
                with open(os.path.join(m.BLOCK_ATTEMPTS, candidate.hash_hex + ".json")) as f:
                    saved = json.load(f)
                check(saved == attempt and fresh.lapse_requested(record_hash) == (reason == "manual"),
                      f"{step} {reason}: the saved attempt remains unfinished without a refusal or new lapse marker")
                alerts.assert_called_once_with(f"{step} not authorized or new keys unavailable; letting this change lapse")


def test_trial_unit(m, current):
    import builtins
    import io
    from contextlib import ExitStack, redirect_stderr, redirect_stdout
    from test_framework.signet_keys import SignetKeySet
    from test_framework.signet_pq import signet_pq_keygen, verify_signet_pq_signature
    from test_framework.signet_slh import verify_signet_slh_signature
    from test_framework.p2mr_slhdsa128s import slhdsa128s_keygen, slhdsa128s_sign
    seed = hashlib.sha256(b"pending trial fixture").digest()
    following = SignetKeySet(signet_pq_keygen(seed)[0], current.slhdsa128s)
    info = state(current)
    info["pending"] = {**key_set(following), "record_sha256": "cd" * 32, "effective_height": H5 + 200}
    directory = os.path.join(m.ARK0, "trial-keys")
    os.mkdir(directory)
    path = os.path.join(directory, "pending.seed")
    open_file = builtins.open
    def read_only(path, mode="r", *args, **kwargs):
        if any(flag in mode for flag in "wax+"):
            raise AssertionError("trial cannot open a file for writing")
        return open_file(path, mode, *args, **kwargs)
    with ExitStack() as stack:
        stack.enter_context(patch.object(m, "TRIAL_KEY_DIR", directory))
        stack.enter_context(patch.object(m, "reward_spk", return_value=b"\x51"))
        stack.enter_context(patch.object(m, "block_key_info", return_value=info))
        stack.enter_context(patch.object(m, "cli_json", return_value=template()))
        stack.enter_context(patch.object(m, "cli_stdin", side_effect=AssertionError("trial cannot write RPC")))
        stack.enter_context(patch.object(m, "write_state", side_effect=AssertionError("trial cannot write state")))
        for supplied in ("correct", "wrong", "missing"):
            if supplied == "missing":
                os.unlink(path)
            else:
                with open(path, "w") as f:
                    f.write((seed if supplied == "correct" else hashlib.sha256(b"wrong trial fixture").digest()).hex())
            stdout, stderr = io.StringIO(), io.StringIO()
            with patch("builtins.open", side_effect=read_only), redirect_stdout(stdout), redirect_stderr(stderr):
                result = m.cmd_trial(SimpleNamespace(once=True, poll_interval=5))
            check(result == (0 if supplied == "correct" else 1)
                  and ("ML-DSA verified" in stdout.getvalue() if supplied == "correct" else "ALERT" in stderr.getvalue()),
                  f"pending with step null: {supplied} seed {'passes' if supplied == 'correct' else 'alerts'} without writes")
        with open(path, "w") as f:
            f.write(seed.hex())
        block, changed = m.trial_key_block(template(), info)
        check(not changed and verify_signet_pq_signature(block, following.mldsa44, b"\x51"),
              "trial M2 verifies against pending over the in-force SLH placeholder")
        from test_framework.signet_keys import signet_key_next
        for step in ("intent", "land"):
            info["next_block"].update(step=step, announce=key_set(following), landing=key_set(following))
            with patch("builtins.open", side_effect=read_only):
                block, _ = m.trial_key_block(template(), info)
            check(bool(block.nVersion & 0x40) == (step == "intent") and bool(block.nVersion & 0x20) == (step == "land")
                  and (signet_key_next(block) == following if step == "intent" else signet_key_next(block) is None)
                  and verify_signet_pq_signature(block, following.mldsa44, b"\x51"), f"trial signs the {step} layout using pending ML-DSA")
        info["next_block"]["step"] = None
        other = copy.deepcopy(info)
        other["tip_hash"] = "89" * 32
        other_template = {**template(), "previousblockhash": other["tip_hash"]}
        from unittest import TestCase
        stdout = io.StringIO()
        with patch.object(m, "block_key_info", side_effect=[info, info, other]), \
                patch.object(m, "cli_json", side_effect=[template(), other_template]) as calls, \
                patch.object(m.time, "sleep", side_effect=[None, None, KeyboardInterrupt]), \
                patch("builtins.open", side_effect=read_only), redirect_stdout(stdout), TestCase().assertRaises(KeyboardInterrupt):
            m.cmd_trial(SimpleNamespace(once=False, poll_interval=5))
        check(calls.call_count == 2 and len(stdout.getvalue().splitlines()) == 2,
              "trial logs exactly once per new tip and never writes state")
        slh_material = hashlib.sha256(b"pending SLH fixture").digest() + bytes(16)
        slh_pubkey, slh_secret = slhdsa128s_keygen(slh_material)
        following = SignetKeySet(following.mldsa44, slh_pubkey)
        info["pending"].update(key_set(following))
        with open(os.path.join(directory, "slh-key"), "wb") as f:
            f.write(slh_material)
        def signer(*_args, **_kwargs):
            return lambda msg: slhdsa128s_sign(slh_secret, msg, context=b"SIGNET/SLHBLOCK/EXP0", addrnd=bytes(16))
        with patch("test_framework.signet_slh.program_slh_pubkey", return_value=slh_pubkey), \
                patch("test_framework.signet_slh.program_slh_signer", side_effect=signer), \
                patch("builtins.open", side_effect=read_only):
            block, changed = m.trial_key_block(template(), info)
        check(changed and verify_signet_pq_signature(block, following.mldsa44, b"\x51")
              and verify_signet_slh_signature(block, slh_pubkey, b"\x51"), "trial verifies both signatures when pending changes SLH")


def test_legacy_parity_unit(m):
    """Use both retained M4-B paths, identical time/randomness and real PQ signatures."""
    from contextlib import ExitStack
    from test_framework.signet_keys import SignetKeySet
    from test_framework.signet_pq import add_signet_solution, signet_pq_keygen
    from test_framework.p2mr_slhdsa128s import slhdsa128s_keygen, slhdsa128s_sign
    seed = hashlib.sha256(b"M4-B parity fixture").digest()
    pubkey, secret = signet_pq_keygen(seed)
    slh_pubkey, slh_secret = slhdsa128s_keygen(hashlib.sha256(b"M4-B parity SLH").digest() + bytes(16))
    keys = SignetKeySet(pubkey, slh_pubkey)
    info = state(keys, H5 - 1)
    holder, signatures = {}, {}
    def signer(*_args, **_kwargs):
        def sign(msg):
            if msg not in signatures:
                signatures[msg] = slhdsa128s_sign(slh_secret, msg, context=b"SIGNET/SLHBLOCK/EXP0", addrnd=bytes(16))
            return signatures[msg]
        return sign
    def psbt(block, _challenge):
        holder["block"] = block
        return "unsigned"
    def finish(block, solution, _grind):
        if solution is not None:
            add_signet_solution(block, solution)
        block.nNonce = 17
        return block
    with ExitStack() as stack:
        for name, value in (("PQ_BLOCK_SEED_FILE", "fixture.seed"), ("SLH_BLOCK_KEY_FILE", "fixture.key"),
                            ("PQ_BLOCK_KEY_SHA256", hashlib.sha256(pubkey).hexdigest()),
                            ("SLH_BLOCK_KEY_SHA256", hashlib.sha256(slh_pubkey).hexdigest())):
            stack.enter_context(patch.object(m, name, value))
        stack.enter_context(patch.object(m, "pq_key", return_value=(pubkey, secret)))
        stack.enter_context(patch.object(m, "signing_keys", return_value=secret))
        stack.enter_context(patch.object(m, "reward_spk", return_value=b"\x51"))
        stack.enter_context(patch.object(m, "proposal", return_value=None))
        stack.enter_context(patch.object(m.os, "urandom", side_effect=lambda size: bytes([7]) * size))
        stack.enter_context(patch.object(m.time, "time", return_value=1700000000))
        stack.enter_context(patch("test_framework.signet_slh.program_slh_pubkey", return_value=slh_pubkey))
        stack.enter_context(patch("test_framework.signet_slh.program_slh_signer", side_effect=signer))
        stack.enter_context(patch.object(m, "cli_stdin", side_effect=lambda method, *_args, **_kw:
                                        json.dumps({"complete": True, "psbt": "signed"}) if method == "walletprocesspsbt" else ""))
        stack.enter_context(patch.object(m.miner, "generate_psbt", side_effect=psbt))
        stack.enter_context(patch.object(m.miner, "decode_challenge_psbt", return_value=None))
        stack.enter_context(patch.object(m.miner, "get_block_from_psbt", side_effect=lambda _: holder["block"]))
        stack.enter_context(patch.object(m.miner, "get_solution_from_psbt", return_value=bytes(77)))
        stack.enter_context(patch.object(m.miner, "finish_block", side_effect=finish))
        legacy = m.legacy_mine_block(template(H5 - 1))[0]
        upgraded = m.mine_key_block(template(H5 - 1), info, ())[0]
    check(upgraded == legacy, "below H5 fixed time and randomness give byte-for-byte M4-B blocks")


def bad_pq_block(env, module, block, finish, *, malformed=False):
    """A valid classical solution with a false or malformed PQ signature."""
    from test_framework.script import CScriptOp
    from test_framework.signet_pq import WITNESS_COMMITMENT_SIZE, signet_pq_push
    from test_framework.signet_slh import SIGNET_SLH_PLACEHOLDER, signet_slh_script
    if bytes(block.vtx[0].vout[-2].scriptPubKey) == SIGNET_SLH_PLACEHOLDER:
        block.vtx[0].vout[-2].scriptPubKey = signet_slh_script(bytes(7856))
    commitment = bytes(block.vtx[0].vout[-1].scriptPubKey)[:WITNESS_COMMITMENT_SIZE]
    block.vtx[0].vout[-1].scriptPubKey = commitment + CScriptOp.encode_op_pushdata(signet_pq_push(bytes(2419 if malformed else 2420)))
    block.hashMerkleRoot = block.calc_merkle_root()
    psbt = module.miner.generate_psbt(block, env.challenge.hex())
    processed = json.loads(module.cli_stdin("walletprocesspsbt", psbt))
    decoded = module.miner.decode_challenge_psbt(processed["psbt"])
    block = module.miner.get_block_from_psbt(decoded)
    return finish(block, module.miner.get_solution_from_psbt(decoded), module.GRIND)


def reject_own_boundary(env, module, *, crash=False, malformed=False):
    finish = module.miner.finish_block
    with patch.object(module.miner, "finish_block", side_effect=lambda block, *_:
                      bad_pq_block(env, module, block, finish, malformed=malformed)):
        if crash:
            import signal
            with patch.object(module, "record_attempt_result", side_effect=lambda *_: os.kill(os.getpid(), signal.SIGKILL)):
                module.mine_block()
        else:
            outcome = module.mine_block()
            check(outcome[2] == "bad-signet-pqblk", "real node refuses this producer's recorded boundary block")
            return outcome


def crash_before_submit(module):
    import signal
    submit = module.cli_stdin
    def call(method, *args, **kwargs):
        if method == "submitblock":
            os.kill(os.getpid(), signal.SIGKILL)
        return submit(method, *args, **kwargs)
    with patch.object(module, "cli_stdin", side_effect=call):
        module.mine_block()


class M5Env(Env):
    def __init__(self, args):
        super().__init__(args)
        self.key_dir = os.path.join(self.tmp, "pq-keys")
        os.mkdir(self.key_dir)
        shutil.copyfile(self.pq_seed_file, os.path.join(self.key_dir, "current"))
        self.producer_state = os.path.join(self.tmp, "producer-state")
        from test_framework.signet_keys import SignetKeySet
        from test_framework.signet_pq import signet_pq_keygen
        from test_framework.p2mr_slhdsa128s import slhdsa128s_keygen
        self.keys = SignetKeySet(self.pq_pubkey, self.slh_pubkey)
        self.new_seed = hashlib.sha256(b"test_m5k_producer new pq").digest()
        self.following = SignetKeySet(signet_pq_keygen(self.new_seed)[0], self.slh_pubkey)
        self.cold_pubkey, self.cold_secret = slhdsa128s_keygen(hashlib.sha256(b"test_m5k_producer cold").digest() + bytes(16))
        self.conf = os.path.join(self.node, "bitcoin.conf")
        with open(self.conf) as f:
            config = f.read().replace("blockreservedweight=48000", "blockreservedweight=52000")
        with open(self.conf, "w") as f:
            f.write(config + "signetslhdsa128s=100\nacceptnonstdtxn=1\n")

    def producer_env(self, **overrides):
        return super().producer_env(**{"ARK0_PQ_BLOCK_KEY_DIR": self.key_dir,
                                       "ARK0_PRODUCER_STATE_DIR": self.producer_state, **overrides})

    def module(self):
        return load_ark0(self.producer_env())

    def height(self):
        return int(self.cli("getblockcount"))

    def block(self, height=None):
        from test_framework.messages import CBlock, from_hex
        return from_hex(CBlock(), self.cli("getblock", self.cli("getblockhash", str(height or self.height())), "0"))

    def until(self, height):
        if height > self.height():
            p = self.mine(height - self.height())
            check(p.returncode == 0, f"producer reached {height}: {p.stderr.decode()[-400:]}")

    def setup_chain(self):
        from test_framework.messages import COutPoint, CTransaction, CTxIn, CTxOut
        from test_framework.signet_keys import signet_key_anchor_script
        # The node restarts with the block key rules below; as on node A, the wallet loads at every start.
        self.cli("-named", "createwallet", "wallet_name=ark0", "disable_private_keys=false", "blank=true", "load_on_startup=true")
        desc = f"multi(1,{self.wif})"
        desc += "#" + json.loads(self.cli("getdescriptorinfo", desc))["checksum"]
        result = json.loads(self.cli("-rpcwallet=ark0", "importdescriptors", json.dumps([{"desc": desc, "timestamp": "now"}])))
        check(all(r["success"] for r in result), "challenge key imported")
        with open(os.path.join(self.home, "reward_address.txt"), "w") as f:
            f.write("tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx\n")
        # The first reward is OP_TRUE so the setup and full-template fixture
        # can spend it without introducing another wallet signing system.
        module = self.module()
        module.reward_spk = lambda: b"\x51"
        check(module.mine_block()[2] is None, "setup reward mined")
        first = self.block(1)
        self.until(110)
        funding = CTransaction()
        funding.vin = [CTxIn(COutPoint(first.vtx[0].txid_int, 0))]
        funding.vout = [CTxOut(10000, signet_key_anchor_script(self.cold_pubkey)),
                        CTxOut(first.vtx[0].vout[0].nValue - 10000, b"\x51")]
        check(self.module().mine_block([funding.serialize().hex()])[2] is None, "initial anchor funded")
        self.funding = funding
        self.stop()
        self.proc = None
        with open(self.conf, "a") as f:
            f.write(f"signetblockkeys={H5}@{funding.txid_hex}:0,{self.cold_pubkey.hex()},{MIN_DELAY},{MAX_DELAY}\n")
        self.start()
        self.until(H5 - 1)
        from test_framework.signet_keys import signet_key_ref
        check(signet_key_ref(self.block()) is None, "below H5 M4-B coinbase layout remains")
        self.until(H5)
        check(signet_key_ref(self.block()) is not None, "from H5 producer includes PQA1")

    def change(self, following, *, queued=False):
        from test_framework.messages import COutPoint, CTxInWitness
        from test_framework.p2mr_slhdsa128s import slhdsa128s_sign
        from test_framework.signet_keys import (
            SignetKeyRecord, signet_keys_network, signet_key_record_script,
            signet_key_change_tx, signet_key_change_sighash, signet_key_change_witness,
        )
        info = json.loads(self.cli("getblockkeyinfo", "true"))
        anchor, vout = info["anchor"]["outpoint"].split(":")
        effective = self.height() + 1 + MIN_DELAY + (102 if queued else 0)
        record = SignetKeyRecord(signet_keys_network(self.challenge), effective, self.keys, following)
        tx = signet_key_change_tx(COutPoint(int(anchor, 16), int(vout)), 10000, self.cold_pubkey,
                                  signet_key_record_script(record), locktime=H5)
        signature = slhdsa128s_sign(self.cold_secret, signet_key_change_sighash(tx, 10000, self.cold_pubkey))
        tx.wit.vtxinwit = [CTxInWitness()]
        tx.wit.vtxinwit[0].scriptWitness.stack = signet_key_change_witness(signature, self.cold_pubkey)
        if queued:
            path = os.path.join(self.producer_state, "queue", "change.tx")
            with open(path, "w") as f:
                f.write(tx.serialize().hex())
        return tx, effective

    def approve(self):
        pending = json.loads(self.cli("getblockkeyinfo"))["pending"]
        with open(os.path.join(self.producer_state, "landing-allowlist"), "w") as f:
            f.write(pending["record_sha256"] + "\n")

    def install_new_key(self):
        with open(os.path.join(self.key_dir, "new"), "w") as f:
            f.write(self.new_seed.hex() + "\n")

    def kill_producer(self):
        code = (f"import os, signal, sys; sys.path.insert(0, {os.path.dirname(os.path.abspath(__file__))!r}); "
                "from test_m4b_producer import load_ark0; m = load_ark0(dict(os.environ)); "
                "m.sign_key_block = lambda *a, **kw: os.kill(os.getpid(), signal.SIGKILL); m.mine_block()")
        p = subprocess.run([sys.executable, "-c", code], env=self.producer_env(),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        check(p.returncode == -9, "producer SIGKILL releases the persistent lock")


def verify_block(env, block, *, land=False, intent=False, following=None):
    from test_framework.signet_keys import signet_key_next, signet_key_ref
    from test_framework.signet_pq import verify_signet_pq_signature
    from test_framework.signet_slh import verify_signet_slh_signature
    keys = following if land else env.keys
    check(bool(block.nVersion & 0x20) == land and bool(block.nVersion & 0x40) == intent, "version bits match the decision")
    check((signet_key_next(block) == following) if intent else signet_key_next(block) is None, "PQN1 matches the intent decision")
    check(signet_key_ref(block) is not None, "PQA1 is present")
    check(verify_signet_pq_signature(block, keys.mldsa44, env.challenge)
          and verify_signet_slh_signature(block, keys.slhdsa128s, env.challenge), "both signatures verify under the selected keys")


def test_full_template(env):
    """Full ordinary, intent and landing templates at both reservation sizes."""
    from test_framework.messages import COutPoint, CTransaction, CTxIn, CTxOut
    # Split a mature OP_TRUE output, then spend the outputs with large witnesses.
    # Consensus accepts the scripts; sendrawtransaction's maxfeerate is disabled.
    split = CTransaction()
    split.vin = [CTxIn(COutPoint(env.funding.txid_int, 1))]
    count = 3000
    value = (env.funding.vout[1].nValue - 100000) // count
    # P2WSH OP_TRUE allows large witness padding that is dropped by OP_DROP.
    from test_framework.script import CScript, OP_DROP, OP_TRUE
    witness_script = bytes(CScript([OP_DROP] * 23 + [OP_TRUE]))
    script = b"\x00\x20" + hashlib.sha256(witness_script).digest()
    split.vout = [CTxOut(value, script) for _ in range(count)]
    check(env.module().mine_block([split.serialize().hex()])[2] is None, "full-template funding split accepted")
    next_output = 0
    def padded_tx(weight):
        nonlocal next_output
        tx = full_template_tx(COutPoint(split.txid_int, next_output), value, witness_script, weight)
        next_output += 1
        return tx
    def fill(reserved):
        # Equal-weight bodies plus a precisely sized high-feerate filler leave
        # only one WU unused. Leftovers from the preceding block are 9,000 WU.
        for _ in range(440):
            env.cli("sendrawtransaction", padded_tx(9000).serialize().hex(), "0")
        filler = (4_000_000 - reserved - 1) % 9000
        env.cli("sendrawtransaction", padded_tx(filler).serialize().hex(), "0")
        before = json.loads(env.cli("getblocktemplate", '{"rules":["signet","segwit"]}'))
        check(sum(t["weight"] for t in before["transactions"]) >= 3_947_000
              and all(t["fee"] > 0 for t in before["transactions"]), f"{reserved}: full template has positive fees and at least 3,947,000 WU")
        return before
    def mine_full(before, *, intent=False, land=False, following=None, change=None, trim=False):
        p = env.mine(1)
        check(p.returncode == 0, f"full boundary block accepted: {p.stderr.decode()[-400:]}")
        block = env.block()
        check(block.get_weight() <= 4_000_000, "full signed block meets the weight limit")
        included = {t.txid_hex for t in block.vtx}
        removed_fees = sum(t["fee"] for t in before["transactions"] if t["txid"] not in included)
        check(block.vtx[0].vout[0].nValue == before["coinbasevalue"] - removed_fees,
              "full boundary coinbase subtracts every dropped fee")
        if trim:
            check(removed_fees > 0 and b"weight trim:" in p.stdout, "overweight candidate trims positive-fee transactions")
        if change is not None:
            check(change.txid_hex in included, "full block preserves the queued change")
        verify_block(env, block, intent=intent, land=land, following=following)
    tx, effective = env.change(env.following, queued=True)
    mine_full(fill(52000), change=tx, trim=True)
    with open(os.path.join(env.producer_state, "archive", tx.txid_hex + ".json")) as f:
        archived = json.load(f)
    check(archived["raw"] == tx.serialize().hex() and archived["inclusion_block"] == env.cli("getbestblockhash")
          and archived["inclusion_height"] == env.height(), "accepted change retains raw transaction and inclusion in the archive")
    env.install_new_key()
    env.approve()
    env.until(effective - 2)
    mine_full(fill(52000), intent=True, following=env.following)
    mine_full(fill(52000), land=True, following=env.following)
    env.keys = env.following
    env.until(effective + 1)
    verify_block(env, env.block())
    # The same boundary layouts with the old reservation exercise the final
    # signed weight check, rather than a template artificially cleared first.
    env.stop()
    env.proc = None
    with open(env.conf) as f:
        config = f.read()
    with open(env.conf, "w") as f:
        f.write(config.replace("blockreservedweight=52000", "blockreservedweight=48000"))
    env.start()
    from test_framework.signet_keys import SignetKeySet
    original = SignetKeySet(env.pq_pubkey, env.slh_pubkey)
    target = env.following if env.keys == original else original
    tx, effective = env.change(target, queued=True)
    check(env.mine(1).returncode == 0, "comparison key change included")
    env.approve()
    env.until(effective - 2)
    mine_full(fill(48000), intent=True, following=target, trim=True)
    mine_full(fill(48000), land=True, following=target)
    env.keys = target
    env.until(effective + 2)
    check(not json.loads(env.cli("getrawmempool")), "full-template fixture mempool drained after both reservations")
    env.stop()
    env.proc = None
    with open(env.conf, "w") as f:
        f.write(config)
    env.start()


def test_recovery_approval(env):
    """A saved boundary candidate still needs approval and N at restart."""
    from test_framework.signet_keys import SignetKeySet
    original = SignetKeySet(env.pq_pubkey, env.slh_pubkey)
    target = env.following if env.keys == original else original
    for step, reason in (("intent", "allowlist"), ("land", "allowlist"), ("land", "missing"), ("intent", "approved")):
        tx, effective = env.change(target)
        check(env.module().mine_block([tx.serialize().hex()])[2] is None, f"{step} {reason}: change included")
        env.approve()
        env.until(effective - (2 if step == "intent" else 1))
        module = env.module()
        info = module.block_key_info()
        before = set(os.listdir(module.BLOCK_ATTEMPTS))
        code = (f"import os, sys; sys.path.insert(0, {os.path.dirname(os.path.abspath(__file__))!r}); "
                "from test_m4b_producer import load_ark0; from test_m5k_producer import crash_before_submit; "
                "crash_before_submit(load_ark0(dict(os.environ)))")
        p = subprocess.run([sys.executable, "-B", "-c", code], env=env.producer_env(),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        check(p.returncode == -9 and env.height() == info["tip_height"] and not module.lapse_requested(info["pending"]["record_sha256"]),
              f"{step} {reason}: process stops before submission without a refusal: {p.stderr.decode()[-400:]}")
        created = set(os.listdir(module.BLOCK_ATTEMPTS)) - before
        check(len(created) == 1, "the pre-submit crash leaves exactly one durable candidate")
        attempt_path = os.path.join(module.BLOCK_ATTEMPTS, created.pop())
        with open(attempt_path) as f:
            attempt = json.load(f)
        check("result" not in attempt and attempt["block_hex"]
              and module.attempt_matches(attempt, attempt["block_hash"], info, step),
              f"{step} {reason}: the complete candidate remains unfinished")
        target_file = os.path.join(env.key_dir, "current" if target.mldsa44 == env.pq_pubkey else "new")
        if reason == "allowlist":
            os.unlink(module.LANDING_ALLOWLIST)
        if reason == "missing":
            shutil.move(target_file, os.path.join(env.tmp, "saved.seed"))
        p = env.mine(1)
        check(p.returncode == 0, f"{step} {reason}: restarted producer advances: {p.stderr.decode()[-400:]}")
        approved = reason == "approved"
        verify_block(env, env.block(), intent=approved, following=target if approved else None)
        with open(attempt_path) as f:
            outcome = json.load(f)
        if approved:
            check(env.block().hash_hex == attempt["block_hash"] and outcome["result"] in ("", "duplicate"),
                  "an approved saved intent is replayed byte for byte")
        else:
            check(env.block().hash_hex != attempt["block_hash"] and outcome == attempt and p.stderr.count(b"ALERT:") == 1
                  and not module.lapse_requested(attempt["record_sha256"]),
                  f"{step} {reason}: no replay, exactly one alert and no recorded refusal")
        if reason == "missing":
            shutil.move(os.path.join(env.tmp, "saved.seed"), target_file)
        env.until(effective)
        verify_block(env, env.block(), land=approved, following=target if approved else None)
        last_change = json.loads(env.cli("getblockkeyinfo"))["last_change"]
        check(last_change["height"] == effective and last_change["result"] == ("landed" if approved else "lapsed"),
              f"{step} {reason}: the node records the expected change outcome")
        if approved:
            env.keys, target = target, env.keys
        env.until(effective + 1)
        verify_block(env, env.block())


def check_headers_only(module, block_hash, height):
    tips = module.cli_json("getchaintips", wallet=False)
    check(any(t["hash"] == block_hash and t["status"] == "headers-only" for t in tips)
          and not any(t["height"] == height and t["status"] == "invalid" for t in tips),
          "a signature refusal leaves a headers-only tip and no invalid tip at that height")


def test_intent_refusal(env):
    """A refused intent replays its reason, then retries while still approved."""
    from test_framework.signet_keys import SignetKeySet
    original = SignetKeySet(env.pq_pubkey, env.slh_pubkey)
    target = env.following if env.keys == original else original
    tx, effective = env.change(target)
    check(env.module().mine_block([tx.serialize().hex()])[2] is None, "intent refusal change included")
    env.approve()
    env.until(effective - 2)
    module = env.module()
    info = module.block_key_info()
    before = set(os.listdir(module.BLOCK_ATTEMPTS))
    with patch.object(module, "record_attempt_result", side_effect=RuntimeError("stopped before recording the refusal")):
        check(raises(lambda: reject_own_boundary(env, module), "stopped before recording the refusal"),
              "an interrupted intent submission leaves its node refusal unrecorded")
    created = set(os.listdir(module.BLOCK_ATTEMPTS)) - before
    check(len(created) == 1, "the interrupted intent leaves exactly one durable attempt")
    attempt_path = os.path.join(module.BLOCK_ATTEMPTS, created.pop())
    with open(attempt_path) as f:
        attempt = json.load(f)
    check("result" not in attempt and attempt["block_hex"]
          and module.attempt_matches(attempt, attempt["block_hash"], info, "intent")
          and not os.path.exists(module.MANUAL_LAPSE), "the complete intent stays unfinished without a lapse marker")
    check_headers_only(module, attempt["block_hash"], effective - 1)
    check(module.cli_stdin("submitblock", attempt["block_hex"], wallet=False) == "bad-signet-pqblk",
          "submitting the refused intent again repeats its signature reason")
    p = env.mine(1)
    with open(attempt_path) as f:
        outcome = json.load(f)
    check(p.returncode != 0 and b"block rejected: bad-signet-pqblk" in p.stderr
          and env.height() == effective - 2 and outcome == {**attempt, "result": "bad-signet-pqblk"}
          and not os.path.exists(module.MANUAL_LAPSE),
          f"intent replay records the signature reason and fails without lapsing: {p.stderr.decode()[-400:]}")
    check_headers_only(module, attempt["block_hash"], effective - 1)
    env.until(effective - 1)
    verify_block(env, env.block(), intent=True, following=target)
    check(env.block().hash_hex != attempt["block_hash"] and not os.path.exists(module.MANUAL_LAPSE),
          "the next process makes another approved intent without a lapse marker")
    env.until(effective)
    verify_block(env, env.block(), land=True, following=target)
    env.keys = target
    env.until(effective + 1)
    verify_block(env, env.block())


def test_producer_boundary(env):
    """Fresh processes at E-2/E-1/E/E+1, denials, restarts and transient faults."""
    # Both ML-DSA seeds remain available for alternating changes.
    from test_framework.messages import CBlock, from_hex
    from test_framework.script import CScript
    from test_framework.signet_keys import SignetKeySet
    original = SignetKeySet(env.pq_pubkey, env.slh_pubkey)
    target = env.following if env.keys == original else original
    for case in ("allowlist", "missing", "missing-land", "timeout", "foreign", "rejected", "crash-refusal",
                 "crash-refusal-restart", "crash-checkblock", "crash-before-submit", "restart", "signed-invalid", "manual"):
        tx, effective = env.change(target)
        check(env.module().mine_block([tx.serialize().hex()])[2] is None, f"{case}: tight min_delay change included")
        env.until(effective - 2)
        env.approve()
        target_file = os.path.join(env.key_dir, "current" if target.mldsa44 == env.pq_pubkey else "new")
        if case == "allowlist":
            os.unlink(os.path.join(env.producer_state, "landing-allowlist"))
        if case == "missing":
            shutil.move(target_file, os.path.join(env.tmp, "saved.seed"))
        if case == "restart":
            env.kill_producer()
        env.until(effective - 1)
        denied = case in ("allowlist", "missing")
        verify_block(env, env.block(), intent=not denied, following=target if not denied else None)
        if case == "missing":
            shutil.move(os.path.join(env.tmp, "saved.seed"), target_file)
        if case == "missing-land":
            shutil.move(target_file, os.path.join(env.tmp, "saved.seed"))
        if case == "timeout":
            module = env.module()
            sleeper = fake_signer(env, "m5k-sleeper", f"""if sys.argv[1] == '-pubkey':
    os.execv({env.signer!r}, [{env.signer!r}] + sys.argv[1:])
time.sleep(600)""")
            module.SLH_SIGN_TIMEOUT = 1
            with patch.object(module, "SLH_SIGNER", sleeper):
                check(raises(module.mine_block, "did not finish within"), "landing signer timeout exits without lapsing")
            check(not os.path.exists(module.MANUAL_LAPSE), "timeout leaves marker absent")
        if case == "foreign":
            module = env.module()
            tmpl = module.cli_json("getblocktemplate", '{"rules":["signet","segwit"]}', wallet=False)
            info = module.block_key_info()
            block, _ = module.prepare_key_block(tmpl, module.reward_spk(), info, land=True)
            # This construction uses no PQ secret, only the challenge wallet.
            block = bad_pq_block(env, module, block, module.miner.finish_block)
            check(module.cli_stdin("submitblock", block.serialize().hex(), wallet=False) == "bad-signet-pqblk",
                  "the node refuses a third party's landing for its signature")
            check_headers_only(module, block.hash_hex, effective)
        if case == "rejected":
            module = env.module()
            raw, _, _ = reject_own_boundary(env, module)
            block = from_hex(CBlock(), raw)
            with open(os.path.join(module.BLOCK_ATTEMPTS, block.hash_hex + ".json")) as f:
                attempt = json.load(f)
            check(attempt["result"] == "bad-signet-pqblk" and module.lapse_requested(attempt["record_sha256"]),
                  "a direct landing refusal is recorded and remembered before the next process")
            check_headers_only(module, block.hash_hex, effective)
            check(module.cli_stdin("submitblock", raw, wallet=False) == "bad-signet-pqblk",
                  "submitting the refused landing again repeats its signature reason")
        if case == "signed-invalid":
            module = env.module()
            info = module.block_key_info()
            sign = module.sign_key_block
            def sign_wrong_height(block, *args):
                # Change the coinbase after the proposal, before either signature.
                block.vtx[0].vin[0].scriptSig = CScript([effective + 1])
                block.hashMerkleRoot = block.calc_merkle_root()
                sign(block, *args)
            with patch.object(module, "sign_key_block", side_effect=sign_wrong_height):
                raw, _, result = module.mine_block()
            block = from_hex(CBlock(), raw)
            verify_block(env, block, land=True, following=target)
            check(result == "bad-cb-height" and module.cli_stdin("submitblock", raw, wallet=False) == "duplicate-invalid",
                  "a signed landing with the wrong coinbase height is marked invalid and stays so on resubmission")
            check(any(t["hash"] == block.hash_hex and t["status"] == "invalid"
                      for t in module.cli_json("getchaintips", wallet=False)),
                  "a landing that fails after its signatures verify remains an invalid tip")
            check(not module.lapse_requested(info["pending"]["record_sha256"]) and module.invalid_landing(info)
                  and module.lapse_requested(info["pending"]["record_sha256"]),
                  "invalid_landing finds this producer's authenticated failure and remembers the lapse")
        if case in ("crash-refusal", "crash-refusal-restart", "crash-checkblock", "crash-before-submit"):
            if case == "crash-refusal-restart":
                # Persist the intent and parent before the rejected child exists.
                env.stop()
                env.proc = None
                env.start()
            module = env.module()
            info = module.block_key_info()
            attempts_before = set(os.listdir(module.BLOCK_ATTEMPTS))
            code = (f"import os, sys; from types import SimpleNamespace; sys.path.insert(0, {os.path.dirname(os.path.abspath(__file__))!r}); "
                    "from test_m4b_producer import load_ark0; from test_m5k_producer import reject_own_boundary, crash_before_submit; ")
            if case == "crash-before-submit":
                code += "crash_before_submit(load_ark0(dict(os.environ)))"
            else:
                code += (f"reject_own_boundary(SimpleNamespace(challenge=bytes.fromhex({env.challenge.hex()!r})), "
                         f"load_ark0(dict(os.environ)), crash=True, malformed={case == 'crash-checkblock'})")
            p = subprocess.run([sys.executable, "-B", "-c", code], env=env.producer_env(),
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            check(p.returncode == -9 and not os.path.exists(module.MANUAL_LAPSE),
                  f"{case}: SIGKILL leaves the lapse marker absent: {p.stderr.decode()[-400:]}")
            attempts_after = set(os.listdir(module.BLOCK_ATTEMPTS))
            created = attempts_after - attempts_before
            check(len(created) == 1, "the killed producer durably wrote exactly one candidate")
            attempt_path = os.path.join(module.BLOCK_ATTEMPTS, created.pop())
            with open(attempt_path) as f:
                saved_attempt = json.load(f)
            check("result" not in saved_attempt and saved_attempt["block_hex"]
                  and module.attempt_matches(saved_attempt, saved_attempt["block_hash"], info, "land"),
                  "the full candidate and its attribution survive without an outcome")
            if case in ("crash-refusal", "crash-refusal-restart"):
                check_headers_only(module, saved_attempt["block_hash"], effective)
            else:
                tips = module.cli_json("getchaintips", wallet=False)
                check(not any(t["hash"] == saved_attempt["block_hash"] for t in tips)
                      and not any(t["height"] == effective and t["status"] == "invalid" for t in tips),
                      f"{case}: an unsubmitted block or a CheckBlock refusal has no indexed tip")
            if case == "crash-refusal-restart":
                env.proc.kill()
                env.proc.wait(timeout=30)
                env.proc = None
                env.start()
                check(not any(t["hash"] == saved_attempt["block_hash"] and t["status"] == "invalid"
                              for t in module.cli_json("getchaintips", wallet=False)),
                      "a node restart leaves no invalid mark for the signature refusal")
        if case == "manual":
            with open(env.module().MANUAL_LAPSE, "w"):
                pass
        if case == "restart":
            env.kill_producer()
        env.until(effective)
        landed = case not in ("allowlist", "missing", "missing-land", "rejected", "crash-refusal",
                              "crash-refusal-restart", "crash-checkblock", "signed-invalid", "manual")
        verify_block(env, env.block(), land=landed, following=target if landed else None)
        last_change = json.loads(env.cli("getblockkeyinfo"))["last_change"]
        check(last_change["height"] == effective and last_change["result"] == ("landed" if landed else "lapsed"),
              f"{case}: one block at E records the expected change outcome")
        if case in ("crash-refusal", "crash-refusal-restart", "crash-checkblock", "crash-before-submit"):
            with open(attempt_path) as f:
                outcome = json.load(f)
            if case == "crash-before-submit":
                check(env.block().hash_hex == saved_attempt["block_hash"] and outcome["result"] in ("", "duplicate")
                      and not env.module().lapse_requested(saved_attempt["record_sha256"]),
                      "a pre-submit crash replays its valid landing and never lapses")
            else:
                check(outcome["result"] == "bad-signet-pqblk" and env.module().lapse_requested(saved_attempt["record_sha256"]),
                      f"{case}: replay records the signature reason and lapses with an ordinary block signed by P")
                if case == "crash-checkblock":
                    check(not any(t["hash"] == saved_attempt["block_hash"]
                                  for t in env.module().cli_json("getchaintips", wallet=False)),
                          "a malformed signature still has no indexed tip after replay")
                else:
                    check_headers_only(env.module(), saved_attempt["block_hash"], effective)
        if landed:
            env.keys, target = target, env.keys
        if case == "missing-land":
            shutil.move(os.path.join(env.tmp, "saved.seed"), target_file)
        env.until(effective + 1)
        verify_block(env, env.block())
        marker = env.module().MANUAL_LAPSE
        if os.path.exists(marker):
            os.unlink(marker)


def test_anchor_reorg(env):
    tx, _ = env.change(env.keys, queued=True)
    check(env.mine(1).returncode == 0, "queued change spends the current anchor")
    included = env.cli("getbestblockhash")
    height = env.height()
    env.until(height + 1)
    env.cli("invalidateblock", included)
    check(env.height() == height - 1 and tx.txid_hex not in json.loads(env.cli("getrawmempool")),
          "the change block itself is disconnected and mempool does not replay it")
    env.until(height)
    check(any(t.txid_hex == tx.txid_hex for t in env.block().vtx)
          and env.cli("getbestblockhash") != included, "producer replays the archived change in a new block")
    verify_block(env, env.block())
    # A queued spend of the previous anchor is preserved on a temporary branch.
    competing, _ = env.change(env.keys, queued=True)
    path = os.path.join(env.producer_state, "queue", "change.tx")
    with open(path) as f:
        raw = f.read().strip()
    module = env.module()
    archived = os.path.join(module.KEY_CHANGE_ARCHIVE, competing.txid_hex + ".json")
    # Mine another valid empty change first, while this queued file is hidden.
    saved = os.path.join(os.path.dirname(path), ".saved-change.tx")
    os.rename(path, saved)
    alternate, _ = env.change(env.keys)
    check(module.mine_block([alternate.serialize().hex()])[2] is None, "temporary branch advances the anchor")
    temporary = env.cli("getbestblockhash")
    os.rename(saved, path)
    check(env.mine(1).returncode == 0 and os.path.exists(archived) and not os.path.exists(path),
          "temporary branch archives the mismatched anchor spend")
    env.cli("invalidateblock", temporary)
    check(env.mine(1).returncode == 0 and any(t.serialize().hex() == raw for t in env.block().vtx),
          "restored anchor requeues and mines the archived change")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--srcdir", required=True)
    parser.add_argument("--builddir")
    parser.add_argument("--unit", action="store_true")
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()
    sys.path.insert(0, os.path.join(args.srcdir, "test", "functional"))
    unit_checks(args.srcdir)
    if args.unit:
        return
    if not args.builddir:
        parser.error("--builddir is required without --unit")
    env = M5Env(args)
    try:
        env.start()
        env.setup_chain()
        test_full_template(env)
        test_anchor_reorg(env)
        test_recovery_approval(env)
        test_intent_refusal(env)
        test_producer_boundary(env)
    finally:
        env.stop()
        if not args.keep:
            shutil.rmtree(env.tmp)
    print("all M5-K producer checks passed", flush=True)


if __name__ == "__main__":
    main()
