#!/usr/bin/env python3
"""Ark-0 experimental signet: BIP-360 P2MR spend demonstration.

RPC goes through bitcoin-cli against node A. Private keys are read from files
under the Ark-0 home directory and are never printed. Every step appends a JSON
record to <home>/evidence/steps.jsonl so the evidence pack can be assembled
from it.

Nothing here is a secret and nothing here is host specific. Every path and the
wallet name come from the environment, and each default is the layout a single
operator gets by running the demo out of a home directory:

  ARK0_HOME         state, keys and the evidence log     ~/.ark0
  ARK0_BIN          directory holding bitcoin-cli and
                    bitcoin-util                         ~/bitcoin-p2mr/build/bin
  ARK0_MINER_PATH   upstream contrib/signet/miner        ~/bitcoin-p2mr/contrib/signet/miner
  ARK0_NODE_A       node A data directory                $ARK0_HOME/nodeA
  ARK0_NODE_B       node B data directory                $ARK0_HOME/nodeB
  ARK0_WALLET       wallet holding the challenge key     ark0

Dockerfile.miner sets all six to the layout inside the producer image, so the
same file runs unchanged on a workstation and in a pod.

Two modes make the producer sign blocks with ML-DSA-44. Ark-0 runs the first
since M2, whose rule its nodes enforce from height 20000 (ARK0_PQ_BLOCK_HEIGHT
in the Core series), and sets all three of its variables; the second is M2's
other candidate, which only its staging network ran:

  ARK0_PQ_BLOCK_SEED_FILE      -signetpqblock (doc/signet-pqblock.md) and the
                               Ark-0 rule: a file holding the key's 32-byte
                               seed in hex, normally a mounted Secret. Needs
                               the next two as well.
  ARK0_PQ_BLOCK_FROM           the first height whose blocks carry the PQ push
  ARK0_PQ_BLOCK_KEY_SHA256     SHA256 of the public key the nodes expect, as
                               they log it at startup
  ARK0_PQ_CHALLENGE_SEED_FILE  -signetpqchallenge (doc/signet-pqchallenge.md):
                               the seed file of the key the challenge is
                               derived from; blocks are then signed with it
                               alone, without the wallet

M4-B adds a second block signature, SLH-DSA-SHA2-128s, next to the ML-DSA-44
one (doc/signet-slhblock.md, -signetslhblock). It needs the first mode and
three more variables, all or none:

  ARK0_SLH_BLOCK_KEY_FILE      a file holding the 48 bytes SK.seed || SK.prf ||
                               PK.seed, normally the Secret ark0-slh-signer;
                               only signet-slh-sign reads it
  ARK0_SLH_BLOCK_FROM          the first height whose blocks carry the SLH
                               output
  ARK0_SLH_BLOCK_KEY_SHA256    SHA256 of the SLH-DSA public key the nodes
                               expect, as they log it at startup
  ARK0_SLH_SIGNER              the signer program, $ARK0_BIN/signet-slh-sign
                               by default

On Ark-0, M4-B applies from height 55000 (ARK0_SLH_BLOCK_HEIGHT below, H4T),
by the key whose SHA256 is ARK0_SLH_KEY_SHA256: the producer refuses to mine
Ark-0 blocks without the three variables, with another key hash, or with
ARK0_SLH_BLOCK_FROM later than 55000 - 1,920 = 53080. On another signet the
node's -signetslhblock decides.

Keys are derived from their seeds in memory and never printed. The SLH-DSA key
never enters this process: the signer program reads the file, signs, checks
its own signature and prints only the signature or the public key.

M5-K discovers the rules with getblockkeyinfo on every signet. From its lead
window, RPC fingerprints select ML-DSA seeds from ARK0_PQ_BLOCK_KEY_DIR.
ARK0_PRODUCER_STATE_DIR holds the persistent queue, landing allowlist, lock
and lapse marker; their individual paths can be overridden (see the README).
"""
import argparse
import copy
from contextlib import contextmanager
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import struct
import subprocess
import sys
import time

ARK0 = os.environ.get("ARK0_HOME") or os.path.expanduser("~/.ark0")
BIN = os.environ.get("ARK0_BIN") or os.path.expanduser("~/bitcoin-p2mr/build/bin")
MINER_PATH = os.environ.get("ARK0_MINER_PATH") or os.path.expanduser("~/bitcoin-p2mr/contrib/signet/miner")
GRIND = f"{BIN}/bitcoin-util grind"
NODE_A = os.environ.get("ARK0_NODE_A") or os.path.join(ARK0, "nodeA")
NODE_B = os.environ.get("ARK0_NODE_B") or os.path.join(ARK0, "nodeB")
WALLET = os.environ.get("ARK0_WALLET") or "ark0"
PQ_BLOCK_SEED_FILE = os.environ.get("ARK0_PQ_BLOCK_SEED_FILE")
PQ_BLOCK_FROM = os.environ.get("ARK0_PQ_BLOCK_FROM")
PQ_BLOCK_KEY_SHA256 = os.environ.get("ARK0_PQ_BLOCK_KEY_SHA256")
PQ_CHALLENGE_SEED_FILE = os.environ.get("ARK0_PQ_CHALLENGE_SEED_FILE")
SLH_BLOCK_KEY_FILE = os.environ.get("ARK0_SLH_BLOCK_KEY_FILE")
SLH_BLOCK_FROM = os.environ.get("ARK0_SLH_BLOCK_FROM")
SLH_BLOCK_KEY_SHA256 = os.environ.get("ARK0_SLH_BLOCK_KEY_SHA256")
SLH_SIGNER = os.environ.get("ARK0_SLH_SIGNER") or f"{BIN}/signet-slh-sign"
PQ_BLOCK_KEY_DIR = os.environ.get("ARK0_PQ_BLOCK_KEY_DIR")
BLOCK_KEYS_REQUIRED = os.environ.get("ARK0_BLOCK_KEYS_REQUIRED") == "1"
PRODUCER_STATE = os.environ.get("ARK0_PRODUCER_STATE_DIR") or os.path.join(ARK0, "producer-state")
KEY_CHANGE_QUEUE = os.environ.get("ARK0_KEY_CHANGE_QUEUE") or os.path.join(PRODUCER_STATE, "queue")
KEY_CHANGE_ARCHIVE = os.path.join(PRODUCER_STATE, "archive")
BLOCK_ATTEMPTS = os.path.join(PRODUCER_STATE, "attempts")
TRIAL_KEY_DIR = os.environ.get("ARK0_TRIAL_KEY_DIR") or "/trial/keys"
LANDING_ALLOWLIST = os.environ.get("ARK0_LANDING_ALLOWLIST") or os.path.join(PRODUCER_STATE, "landing-allowlist")
PRODUCER_LOCK = os.environ.get("ARK0_PRODUCER_LOCK") or os.path.join(PRODUCER_STATE, "producer.lock")
MANUAL_LAPSE = os.environ.get("ARK0_MANUAL_LAPSE_FILE") or os.path.join(PRODUCER_STATE, "manual-lapse")
MAX_BLOCK_WEIGHT = 4_000_000
LANDING_REJECTIONS = ("bad-signet-pqblk", "bad-signet-slhblk", "bad-signet-keyland", "duplicate-invalid")
# The Ark-0 signet, which requires the ML-DSA-44 block signature from height
# 20000 on, by the key with this SHA256 (ARK0_PQ_BLOCK_HEIGHT and
# ARK0_PQ_BLOCK_PUBKEY in the Core series).
ARK0_SIGNET_CHALLENGE = "5121026fc5d8e79a9fbc8bc3dea07d82641d16717ce0b000c13c512d8e8c1788c6e5da51ae"
ARK0_PQ_BLOCK_HEIGHT = 20000
ARK0_PQ_KEY_SHA256 = "eee8548f51f25492de3ae430b7ce7ec549edfaa663b8f577f026ce0498fdd6ad"
# M4-B on Ark-0 (H4T of the M4 design, ARK0_SLH_BLOCK_HEIGHT and
# ARK0_SLH_BLOCK_PUBKEY in the Core series): the height, which the lattice
# tripwire rules of M4-T share, and the SHA256 of the SLH-DSA-SHA2-128s public
# key the nodes expect, as they log it at startup. Set together, with the Core
# commit that fixes them; neither changes once a build carrying them is out.
ARK0_SLH_BLOCK_HEIGHT = 55000
ARK0_SLH_KEY_SHA256 = "a64c10772542226abe2b1495b2576f50773d3725c5065f48abb5d4559fdef569"
# The SLH output has to be in the blocks at least this many blocks before the
# height: 48 hours at the fastest rate of the producer, 960 blocks a day (M4
# design section 4.5).
ARK0_SLH_LEAD_BLOCKS = 1920
# How long the signer may take before it is killed and the block given up: signing
# (measured p99 about 0.8 s) and -pubkey. miner_loop.sh then tries the next block.
SLH_SIGN_TIMEOUT = 30
SLH_PUBKEY_TIMEOUT = 10
HRP = "tb"
EVIDENCE = os.path.join(ARK0, "evidence")
STEPS = os.path.join(EVIDENCE, "steps.jsonl")
NO_CODESEPARATOR = 0xffffffff
FEE_SATS = 10_000
# What a node says when it refuses a block because a script in it did not
# verify under a mandatory flag. Both malformed-block assertions require this
# prefix rather than any rejection at all: a block turned away for a bad
# timestamp or a bad Merkle root would also be "rejected", and would prove
# nothing about the P2MR rules.
BLOCK_REJECT = "block-script-verify-flag-failed"
# An upgraded, even, non-0xc0 leaf version. Its script is never executed.
LEAF_VERSION_FUTURE = 0xfa

# Load contrib/signet/miner as a module: new_block / generate_psbt /
# finish_block are exactly the block assembly the signet miner uses, so a
# block carrying a hand-made transaction is built the same way as any other.
_loader = importlib.machinery.SourceFileLoader("signetminer", MINER_PATH)
_spec = importlib.util.spec_from_loader("signetminer", _loader)
miner = importlib.util.module_from_spec(_spec)
_loader.exec_module(miner)

from test_framework.key import compute_xonly_pubkey, sign_schnorr  # noqa: E402
from test_framework.messages import (  # noqa: E402
    COutPoint, CTransaction, CTxIn, CTxInWitness, CTxOut,
)
from test_framework.p2mr import (  # noqa: E402
    P2MR_CONTROL_NODE_SIZE, p2mr_address, p2mr_construct,
)
from test_framework.script import (  # noqa: E402
    CScript, OP_CHECKSIG, OP_RETURN, SIGHASH_DEFAULT, TaprootSignatureHash,
)


# ----------------------------------------------------------------- RPC ----

# External tools replace _cmd with a function taking two positional arguments. Add options at call sites.
def _cmd(wallet, node):
    cmd = [f"{BIN}/bitcoin-cli", f"-datadir={node}", "-signet"]
    if wallet:
        cmd.append(f"-rpcwallet={WALLET}")
    return cmd


def cli(*args, wallet=True, node=NODE_A):
    out = subprocess.run(_cmd(wallet, node) + list(args), stdout=subprocess.PIPE,
                         check=True).stdout
    return out.decode().strip()


def cli_stdin(method, *args, wallet=True, node=NODE_A):
    """Pass long arguments (block/tx hex, PSBTs) through stdin."""
    payload = ("\n".join(args) + "\n").encode()
    out = subprocess.run(_cmd(wallet, node) + ["-stdin", method],
                         stdout=subprocess.PIPE, input=payload, check=True).stdout
    return out.decode().strip()


def cli_try(method, *args, wallet=True, node=NODE_A, rpcwait=False):
    """Run a call that is expected to fail; return (rc, stdout, stderr)."""
    payload = ("\n".join(args) + "\n").encode()
    wait_args = ["-rpcwait", "-rpcwaittimeout=15"] if rpcwait else []
    p = subprocess.run(_cmd(wallet, node) + wait_args + ["-stdin", method],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, input=payload)
    return p.returncode, p.stdout.decode().strip(), p.stderr.decode().strip()


def cli_json(*args, **kw):
    return json.loads(cli(*args, **kw))


def record(step, **fields):
    os.makedirs(EVIDENCE, exist_ok=True)
    entry = {"step": step, "time": int(time.time()), **fields}
    with open(STEPS, "a") as f:
        f.write(json.dumps(entry) + "\n")
    print(json.dumps(entry, indent=2))
    return entry


# --------------------------------------------------------------- mining ----

def reward_spk():
    with open(os.path.join(ARK0, "reward_address.txt")) as f:
        addr = f.read().strip()
    # validateaddress rather than getaddressinfo: it needs no wallet, and a
    # -signetpqchallenge network's producer has none.
    return bytes.fromhex(cli_json("validateaddress", addr, wallet=False)["scriptPubKey"])


def require(condition, message):
    """A check the block producer depends on. Unlike assert, python -O and
    PYTHONOPTIMIZE leave it in place."""
    if not condition:
        raise RuntimeError(message)


def pq_key(path):
    """The ML-DSA-44 key pair derived from the seed in a file. Never printed."""
    from test_framework.signet_pq import signet_pq_keygen
    with open(path) as f:
        seed = bytes.fromhex(f.read().strip())
    require(len(seed) == 32, f"{path} does not hold a 32-byte seed")
    return signet_pq_keygen(seed)


def add_pq_block_signature(block, tmpl):
    """-signetpqblock: sign the block with ML-DSA-44 and append the PQ push,
    before the signet solution is signed over it (doc/signet-pqblock.md).

    Nodes below the rule's height only log a bad signature, so a producer with
    the wrong key would not find out until the chain stopped at the height.
    The key is therefore checked against the one the nodes expect, at every
    block, before ARK0_PQ_BLOCK_FROM too.
    """
    from test_framework.signet_pq import add_signet_pq_signature
    require(PQ_BLOCK_FROM and PQ_BLOCK_KEY_SHA256,
            "ARK0_PQ_BLOCK_SEED_FILE needs ARK0_PQ_BLOCK_FROM and ARK0_PQ_BLOCK_KEY_SHA256")
    pubkey, seckey = pq_key(PQ_BLOCK_SEED_FILE)
    require(hashlib.sha256(pubkey).hexdigest() == PQ_BLOCK_KEY_SHA256.lower(),
            "the ML-DSA-44 block key is not the one ARK0_PQ_BLOCK_KEY_SHA256 names")
    if tmpl["height"] < int(PQ_BLOCK_FROM):
        return
    add_signet_pq_signature(block, seckey, bytes.fromhex(tmpl["signet_challenge"]), rnd=os.urandom(32))


def slh_variables():
    """The ARK0_SLH_* variables that are set: none, or all three."""
    given = [name for name, value in (("ARK0_SLH_BLOCK_KEY_FILE", SLH_BLOCK_KEY_FILE),
                                      ("ARK0_SLH_BLOCK_FROM", SLH_BLOCK_FROM),
                                      ("ARK0_SLH_BLOCK_KEY_SHA256", SLH_BLOCK_KEY_SHA256)) if value]
    require(len(given) in (0, 3),
            "ARK0_SLH_BLOCK_KEY_FILE, ARK0_SLH_BLOCK_FROM and ARK0_SLH_BLOCK_KEY_SHA256 go together; "
            f"only {', '.join(given)} set")
    return bool(given)


def check_block_keys(tmpl):
    """The gates a block producer passes before it assembles a block (M2 release
    review; M4 design section 4.5). Every check is require(), never assert."""
    slh = slh_variables()
    if slh:
        # The SLH output sits in what the ML-DSA-44 signature covers, and is
        # signed before it: it needs the first ML-DSA-44 mode, from a height at
        # or below its own, as -signetslhblock needs -signetpqblock.
        require(PQ_BLOCK_SEED_FILE and PQ_BLOCK_FROM and not PQ_CHALLENGE_SEED_FILE,
                "the SLH-DSA block signature needs ARK0_PQ_BLOCK_SEED_FILE and ARK0_PQ_BLOCK_FROM, "
                "and no ARK0_PQ_CHALLENGE_SEED_FILE")
        require(int(SLH_BLOCK_FROM) >= int(PQ_BLOCK_FROM),
                "ARK0_SLH_BLOCK_FROM must be at or above ARK0_PQ_BLOCK_FROM")
    if tmpl["signet_challenge"] != ARK0_SIGNET_CHALLENGE:
        return
    # Without the block key, signing from above the rule's height, or in the
    # other candidate's mode, which leaves the block signature out, the
    # producer would mine blocks the nodes accept until 20000 and refuse
    # from there on. Stop before the first one instead.
    require(PQ_BLOCK_SEED_FILE and not PQ_CHALLENGE_SEED_FILE and PQ_BLOCK_FROM
            and int(PQ_BLOCK_FROM) <= ARK0_PQ_BLOCK_HEIGHT
            and (PQ_BLOCK_KEY_SHA256 or "").lower() == ARK0_PQ_KEY_SHA256,
            "Ark-0 blocks need ARK0_PQ_BLOCK_SEED_FILE, ARK0_PQ_BLOCK_FROM at most "
            f"{ARK0_PQ_BLOCK_HEIGHT}, ARK0_PQ_BLOCK_KEY_SHA256 {ARK0_PQ_KEY_SHA256} "
            "and no ARK0_PQ_CHALLENGE_SEED_FILE")
    if ARK0_SLH_BLOCK_HEIGHT is None:
        # M4-B is not active on Ark-0: an SLH output under a key nobody has
        # announced would only have to be dropped again.
        require(not slh, "M4-B is not active on Ark-0 (its height and key are not decided): "
                         "unset ARK0_SLH_BLOCK_KEY_FILE, ARK0_SLH_BLOCK_FROM and ARK0_SLH_BLOCK_KEY_SHA256")
        return
    # Once decided: the key variables, the key the nodes expect, and a start
    # at least ARK0_SLH_LEAD_BLOCKS before the height, so that a wrong
    # signature shows in the nodes' logs well before it would stop the chain.
    require(slh, "Ark-0 blocks need ARK0_SLH_BLOCK_KEY_FILE, ARK0_SLH_BLOCK_FROM and ARK0_SLH_BLOCK_KEY_SHA256")
    require(SLH_BLOCK_KEY_SHA256.lower() == ARK0_SLH_KEY_SHA256,
            f"ARK0_SLH_BLOCK_KEY_SHA256 is not {ARK0_SLH_KEY_SHA256}, the key of the Ark-0 rule")
    require(int(SLH_BLOCK_FROM) <= ARK0_SLH_BLOCK_HEIGHT - ARK0_SLH_LEAD_BLOCKS,
            f"ARK0_SLH_BLOCK_FROM must be at most {ARK0_SLH_BLOCK_HEIGHT - ARK0_SLH_LEAD_BLOCKS}, "
            f"{ARK0_SLH_LEAD_BLOCKS} blocks before the height {ARK0_SLH_BLOCK_HEIGHT}")


def add_slh_and_pq_block_signatures(block, tmpl):
    """-signetslhblock (doc/signet-slhblock.md): sign the block with SLH-DSA,
    then with ML-DSA-44, before the signet solution is signed over both.

    The order is fixed. Nodes without M4-B compute the ML-DSA-44 message over
    the SLH output as it is, so the SLH signature has to be final first; signed
    the other way round, new and old nodes refuse the block (bad-signet-pqblk).

    1. Insert the placeholder SLH output 6a 05 "PQH1" 01 before the witness
       commitment output, which stays last, and append the cut ML-DSA-44 push
       05 "PQB1" 01 to the commitment output: the coinbase is slh_coinbase.
    2. Compute slh_msg.
    3. Call the signer program on it: it signs with a fresh opt_rand, verifies
       the signature with the public key and prints nothing unless it holds.
       Its output is read only after exit 0, and it is killed after
       SLH_SIGN_TIMEOUT. Then the signature is verified here too, in Python
       (a few milliseconds), under the public key whose hash was checked: the
       key file could change between the -pubkey call and the signing call,
       and the signer's own check would pass with the new key.
    4. Replace the placeholder with the full SLH output and take the cut push
       off; then the ML-DSA-44 signature as before (add_pq_block_signature),
       which covers the SLH signature. mine_block then has the classical
       signet solution signed over both, as before.

    The public key is checked against ARK0_SLH_BLOCK_KEY_SHA256 at every block,
    before ARK0_SLH_BLOCK_FROM too, for the same reason as the ML-DSA-44 key.
    The functions are those of test_framework/signet_slh.py, which
    feature_signet_slhblock.py and tool_signet_slh_sign.py run in the same order
    (add_signet_slh_and_pq_signatures).
    """
    from test_framework.signet_slh import (
        insert_signet_slh_placeholder, program_slh_pubkey, program_slh_signer,
        set_signet_slh_signature, signet_slh_coinbase, signet_slh_message,
    )
    pubkey = program_slh_pubkey(SLH_SIGNER, SLH_BLOCK_KEY_FILE, timeout=SLH_PUBKEY_TIMEOUT)
    require(hashlib.sha256(pubkey).hexdigest() == SLH_BLOCK_KEY_SHA256.lower(),
            "the SLH-DSA block key is not the one ARK0_SLH_BLOCK_KEY_SHA256 names")
    if tmpl["height"] >= int(SLH_BLOCK_FROM):
        challenge = bytes.fromhex(tmpl["signet_challenge"])
        index = insert_signet_slh_placeholder(block)                              # 1
        message = signet_slh_message(block, challenge)                            # 2
        require(block.vtx[0].txid_int == signet_slh_coinbase(block).txid_int,
                "the placeholder coinbase is not slh_coinbase")
        signature = program_slh_signer(SLH_SIGNER, SLH_BLOCK_KEY_FILE, pubkey=pubkey,
                                       timeout=SLH_SIGN_TIMEOUT)(message)         # 3
        set_signet_slh_signature(block, index, signature, challenge, message)     # 4
    add_pq_block_signature(block, tmpl)


def alert(message):
    print(f"ALERT: {message}", file=sys.stderr, flush=True)


@contextmanager
def producer_lock():
    """An OS lock on the persistent volume; a killed process releases it."""
    # POSIX permissions protect the deployed volume; Windows inherits its ACL.
    directory_mode = 0o777 if os.name == "nt" else 0o700
    os.makedirs(PRODUCER_STATE, mode=directory_mode, exist_ok=True)
    os.makedirs(KEY_CHANGE_QUEUE, mode=directory_mode, exist_ok=True)
    fd = os.open(PRODUCER_LOCK, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        if os.name == "nt":
            import msvcrt
            if os.fstat(fd).st_size == 0:
                os.write(fd, b"\0")
            os.lseek(fd, 0, os.SEEK_SET)
            try:
                msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
            except OSError as e:
                raise RuntimeError("another producer holds the persistent lock") from e
        else:
            import fcntl
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as e:
                raise RuntimeError("another producer holds the persistent lock") from e
        yield
    finally:
        os.close(fd)


def block_key_info(*, rpcwait=False):
    """Discover the rules on any signet, including a private rehearsal chain."""
    rc, out, err = cli_try("getblockkeyinfo", "true", wallet=False, rpcwait=rpcwait)
    if rc:
        # Only an absent RPC/rule permits the pre-M5 path. Transport failures
        # and other RPC errors must be retried by the next process.
        absent = ("Method not found" in err or "The signet block key rules are not enabled on this network" in err)
        require(absent and not BLOCK_KEYS_REQUIRED, f"getblockkeyinfo failed: {err}")
        return None
    return json.loads(out)


def rpc_key_set(value):
    from test_framework.signet_keys import SignetKeySet
    keys = []
    for algorithm, size in (("mldsa44", 1312), ("slhdsa128s", 32)):
        item = value[algorithm]
        require(item["k"] == item["n"] == len(item["keys"]) == 1,
                "getblockkeyinfo returned an unsupported key threshold")
        key = item["keys"][0]
        pubkey = bytes.fromhex(key["pubkey"])
        require(len(pubkey) == size and hashlib.sha256(pubkey).hexdigest() == key["sha256"].lower(),
                "getblockkeyinfo public key does not match its SHA256")
        keys.append(pubkey)
    return SignetKeySet(*keys)


def signing_keys(keys):
    """Find the RPC-selected key, independent of file names and bootstrap hashes."""
    from test_framework.signet_slh import program_slh_pubkey
    require(PQ_BLOCK_KEY_DIR and os.path.isdir(PQ_BLOCK_KEY_DIR), "ARK0_PQ_BLOCK_KEY_DIR is missing")
    found = None
    for name in sorted(os.listdir(PQ_BLOCK_KEY_DIR)):
        path = os.path.join(PQ_BLOCK_KEY_DIR, name)
        # Secret volumes contain Kubernetes' hidden symlinks as well as files.
        if name.startswith(".") or not os.path.isfile(path):
            continue
        pubkey, secret = pq_key(path)
        if hashlib.sha256(pubkey).digest() == hashlib.sha256(keys.mldsa44).digest():
            found = secret
            break
    if found is None:
        return None
    require(SLH_BLOCK_KEY_FILE, "ARK0_SLH_BLOCK_KEY_FILE is missing")
    pubkey = program_slh_pubkey(SLH_SIGNER, SLH_BLOCK_KEY_FILE, timeout=SLH_PUBKEY_TIMEOUT)
    if pubkey != keys.slhdsa128s:
        return None
    return found


def read_hashes(path):
    try:
        with open(path, encoding="utf-8") as f:
            return {line.split("#", 1)[0].strip().lower() for line in f if line.split("#", 1)[0].strip()}
    except FileNotFoundError:
        return set()


def lapse_requested(record_hash):
    if not os.path.exists(MANUAL_LAPSE):
        return False
    hashes = read_hashes(MANUAL_LAPSE)
    return not hashes or "*" in hashes or record_hash in hashes


def sync_directory(path):
    if os.name != "nt":
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def write_state(path, content):
    """Replace a private state file atomically, including its directory entry."""
    directory = os.path.dirname(path)
    os.makedirs(directory, mode=0o777 if os.name == "nt" else 0o700, exist_ok=True)
    sync_directory(os.path.dirname(directory))
    temporary = os.path.join(directory, "." + os.path.basename(path) + ".tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        if os.name != "nt":
            os.fchmod(f.fileno(), 0o600)
        f.write(content)
        f.flush()
        os.fsync(f.fileno())
    os.replace(temporary, path)
    sync_directory(directory)


def remember_attempt(block, tmpl, info, step):
    attempt = {"block_hash": block.hash_hex, "parent_hash": tmpl["previousblockhash"],
               "height": tmpl["height"], "record_sha256": info["pending"]["record_sha256"].lower(),
               "step": step, "block_hex": block.serialize().hex()}
    write_state(os.path.join(BLOCK_ATTEMPTS, block.hash_hex + ".json"), json.dumps(attempt) + "\n")
    return attempt


def attempt_matches(attempt, block_hash, info, step):
    expected = {"block_hash": block_hash, "parent_hash": info["tip_hash"],
                "height": info["pending"]["effective_height"] - (step == "intent"),
                "record_sha256": info["pending"]["record_sha256"].lower(), "step": step}
    return (info["next_block"]["step"] == step and expected["height"] == info["next_block"]["height"]
            and all(attempt.get(key) == value for key, value in expected.items()))


def record_attempt_result(attempt, result):
    attempt["result"] = result
    write_state(os.path.join(BLOCK_ATTEMPTS, attempt["block_hash"] + ".json"), json.dumps(attempt) + "\n")
    if attempt["step"] == "land" and result in LANDING_REJECTIONS:
        remember_refused_landing(attempt["record_sha256"])
        alert(f"node refused landing: {result}; next process will let it lapse")


def submit_attempt(attempt):
    result = cli_stdin("submitblock", attempt["block_hex"], wallet=False)
    record_attempt_result(attempt, result)
    accepted = result in ("", "duplicate")
    return attempt["block_hex"], (attempt["block_hash"] if accepted else None), (None if accepted else result)


def recover_attempts(info):
    """Resolve this tip's unfinished boundary attempt before making another block."""
    from test_framework.messages import CBlock, from_hex
    step = info["next_block"]["step"]
    if step not in ("intent", "land") or not os.path.isdir(BLOCK_ATTEMPTS):
        return None
    for name in sorted(os.listdir(BLOCK_ATTEMPTS)):
        if not name.endswith(".json") or name.startswith("."):
            continue
        with open(os.path.join(BLOCK_ATTEMPTS, name), encoding="utf-8") as f:
            attempt = json.load(f)
        if not attempt_matches(attempt, name[:-5], info, step):
            continue
        if "result" in attempt:
            if step == "land" and attempt["result"] in LANDING_REJECTIONS:
                remember_refused_landing(attempt["record_sha256"])
                return None
            continue
        _, following_secret = approved_change(info)
        if following_secret is None:
            return None
        if "block_hex" not in attempt:
            # Older attempts can still be recovered from an attributed invalid tip.
            if step == "land" and invalid_landing(info):
                return None
            raise RuntimeError("unfinished block attempt has no stored block; cannot replay it")
        block = from_hex(CBlock(), attempt["block_hex"])
        require(block.serialize().hex() == attempt["block_hex"] and block.hash_hex == attempt["block_hash"]
                and f"{block.hashPrevBlock:064x}" == attempt["parent_hash"]
                and block.nVersion & (1 << info["land_bit" if step == "land" else "intent_bit"]),
                "stored block does not match its boundary attempt")
        outcome = submit_attempt(attempt)
        if step == "land" and outcome[2] in LANDING_REJECTIONS:
            return None
        return outcome
    return None


def remember_refused_landing(record_hash):
    # submitblock may refuse a block before storing it, so getchaintips alone
    # cannot preserve that refusal across the loop's fresh processes.
    if os.path.exists(MANUAL_LAPSE) and lapse_requested(record_hash):
        return
    hashes = read_hashes(MANUAL_LAPSE) | {record_hash}
    write_state(MANUAL_LAPSE, "".join(value + "\n" for value in sorted(hashes)))


def invalid_landing(info):
    pending = info["pending"]
    for tip in cli_json("getchaintips", wallet=False):
        if tip["status"] != "invalid" or tip["height"] != pending["effective_height"]:
            continue
        header = cli_json("getblockheader", tip["hash"], wallet=False)
        if header["version"] & (1 << info["land_bit"]) and header["previousblockhash"] != info["tip_hash"]:
            alert(f"invalid landing {tip['hash']} is on another parent; ignoring it")
            continue
        if header["previousblockhash"] == info["tip_hash"] and header["version"] & (1 << info["land_bit"]):
            path = os.path.join(BLOCK_ATTEMPTS, tip["hash"] + ".json")
            try:
                with open(path, encoding="utf-8") as f:
                    attempt = json.load(f)
            except FileNotFoundError:
                alert(f"unattributed invalid landing {tip['hash']} at E; ignoring it")
                continue
            if attempt_matches(attempt, tip["hash"], info, "land"):
                if "result" not in attempt:
                    record_attempt_result(attempt, "duplicate-invalid")
                else:
                    remember_refused_landing(pending["record_sha256"].lower())
                alert("node has this producer's invalid landing at E; letting this change lapse")
                return True
            alert(f"invalid landing {tip['hash']} does not match this change's attempt; ignoring it")
    return False


def approved_change(info):
    """Use current approval and following keys for both replay and new blocks."""
    next_block = info["next_block"]
    step = next_block["step"]
    if step not in ("intent", "land"):
        return None, None
    record_hash = info["pending"]["record_sha256"].lower()
    if record_hash not in read_hashes(LANDING_ALLOWLIST) or lapse_requested(record_hash):
        return None, None
    following = rpc_key_set(next_block["announce" if step == "intent" else "landing"])
    secret = signing_keys(following)
    if secret is None or (step == "land" and invalid_landing(info)):
        return None, None
    return following, secret


def archive_key_change(path, raw, *, block_hash=None, height=None):
    from test_framework.messages import from_hex
    tx = from_hex(CTransaction(), raw)
    entry = {"raw": raw, "inclusion_block": block_hash, "inclusion_height": height}
    # The transaction ID is stable across queue names and process restarts.
    archived = os.path.join(KEY_CHANGE_ARCHIVE, tx.txid_hex + ".json")
    if block_hash is None and os.path.exists(archived):
        # A crash can leave both durable copies. Preserve an inclusion already
        # recorded before the queue file's removal rather than discarding it.
        with open(archived, encoding="utf-8") as f:
            entry = json.load(f)
        require(entry["raw"].lower() == raw.lower(), "archived key change differs from its queue copy")
    write_state(archived, json.dumps(entry) + "\n")
    os.unlink(path)
    sync_directory(KEY_CHANGE_QUEUE)
    print(f"archived queue file {os.path.basename(path)}: "
          f"{('included in ' + entry['inclusion_block']) if entry['inclusion_block'] else 'its anchor is no longer current'}", flush=True)


def key_change_window(tx, record, tmpl, info):
    height = tmpl["height"]
    pending = info["pending"]
    return (height >= info["height"] and height > tx.nLockTime
            and height < record.effective_height - info["min_delay"] - 100
            and not (pending and height in (pending["effective_height"] - 1, pending["effective_height"])))


def parse_queued_change(raw, tmpl):
    from test_framework.messages import from_hex
    from test_framework.signet_keys import parse_signet_key_record, signet_keys_network
    tx = from_hex(CTransaction(), raw)
    require(tx.serialize().hex() == raw.lower() and len(tx.vin) == 1 and len(tx.vout) == 2,
            "not a complete key change transaction")
    record = parse_signet_key_record(tx.vout[1].scriptPubKey,
                                    signet_keys_network(bytes.fromhex(tmpl["signet_challenge"])))
    require(record is not None, "not a key record for this network")
    return tx, record


def restore_key_changes(tmpl, info):
    if not os.path.isdir(KEY_CHANGE_ARCHIVE):
        return
    for name in sorted(os.listdir(KEY_CHANGE_ARCHIVE)):
        path = os.path.join(KEY_CHANGE_ARCHIVE, name)
        if name.startswith(".") or not os.path.isfile(path):
            continue
        with open(path, encoding="utf-8") as f:
            entry = json.load(f)
        tx, record = parse_queued_change(entry["raw"], tmpl)
        if not key_change_window(tx, record, tmpl, info):
            continue
        spent = f"{tx.vin[0].prevout.hash:064x}:{tx.vin[0].prevout.n}"
        detached = False
        if entry["inclusion_block"] is not None:
            header = cli_json("getblockheader", entry["inclusion_block"], wallet=False)
            detached = header["confirmations"] == -1
        if detached or spent == info["anchor"]["outpoint"]:
            queued = os.path.join(KEY_CHANGE_QUEUE, tx.txid_hex + ".tx")
            write_state(queued, entry["raw"] + "\n")
            os.unlink(path)
            sync_directory(KEY_CHANGE_ARCHIVE)
            print(f"restored archived key change {tx.txid_hex} to the queue", flush=True)


def queued_key_change(tmpl, info):
    """Restore reorganized entries and retain every signed transaction durably."""
    restore_key_changes(tmpl, info)
    selected = []
    for name in sorted(os.listdir(KEY_CHANGE_QUEUE)):
        path = os.path.join(KEY_CHANGE_QUEUE, name)
        if name.startswith(".") or not os.path.isfile(path):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                raw = f.read().strip()
            tx, record = parse_queued_change(raw, tmpl)
        except (ValueError, RuntimeError, IndexError, struct.error) as e:
            alert(f"queue file {name} is invalid: {e}")
            continue
        spent = f"{tx.vin[0].prevout.hash:064x}:{tx.vin[0].prevout.n}"
        if spent != info["anchor"]["outpoint"]:
            if info["anchor"]["outpoint"] == tx.txid_hex + ":0":
                height = info["anchor"]["created_height"]
                block_hash = cli("getblockhash", str(height), wallet=False)
                archive_key_change(path, raw, block_hash=block_hash, height=height)
            else:
                archive_key_change(path, raw)
            continue
        if not key_change_window(tx, record, tmpl, info):
            continue
        selected.append((path, raw))
    # Only one transaction can spend the current anchor. Other files remain
    # queued until a later process observes which anchor won.
    return selected[:1]


def prepare_key_block(tmpl, reward, info, *, intent=False, land=False):
    from test_framework.signet_keys import insert_signet_key_next, insert_signet_key_ref
    from test_framework.signet_slh import insert_signet_slh_placeholder
    block = miner.new_block(tmpl, reward)
    if tmpl["height"] >= info["height"]:
        block.nVersion &= ~((1 << info["intent_bit"]) | (1 << info["land_bit"]))
        block.nVersion |= (int(intent) << info["intent_bit"]) | (int(land) << info["land_bit"])
        if intent:
            insert_signet_key_next(block, rpc_key_set(info["next_block"]["announce"]))
        txid, vout = info["anchor"]["outpoint"].split(":")
        insert_signet_key_ref(block, COutPoint(int(txid, 16), int(vout)))
    index = None
    if tmpl["height"] >= int(SLH_BLOCK_FROM):
        index = insert_signet_slh_placeholder(block)
    return block, index


def proposal(block):
    result = cli_stdin("getblocktemplate", json.dumps({"mode": "proposal", "data": block.serialize().hex(),
                                                     "rules": ["signet", "segwit"]}), wallet=False)
    # bitcoin-cli prints string results without JSON quotes and null as empty.
    return result or None


def sign_key_block(block, index, tmpl, keys, secret):
    from test_framework.signet_pq import add_signet_pq_signature, verify_signet_pq_signature
    from test_framework.signet_slh import (
        program_slh_signer, set_signet_slh_signature, signet_slh_message, verify_signet_slh_signature,
    )
    challenge = bytes.fromhex(tmpl["signet_challenge"])
    if index is not None:
        message = signet_slh_message(block, challenge)
        signature = program_slh_signer(SLH_SIGNER, SLH_BLOCK_KEY_FILE, pubkey=keys.slhdsa128s,
                                       timeout=SLH_SIGN_TIMEOUT)(message)
        set_signet_slh_signature(block, index, signature, challenge, message)
    if tmpl["height"] >= int(PQ_BLOCK_FROM):
        add_signet_pq_signature(block, secret, challenge, rnd=os.urandom(32))
        require(verify_signet_pq_signature(block, keys.mldsa44, challenge), "local ML-DSA-44 verification failed")
    if index is not None:
        require(verify_signet_slh_signature(block, keys.slhdsa128s, challenge), "local SLH-DSA verification failed")


def drop_template_tail(tmpl, *, log=True):
    require(tmpl["transactions"], "block exceeds 4,000,000 WU without any removable template transactions")
    tx = tmpl["transactions"].pop()
    fee = tx["fee"]
    require(isinstance(fee, int), "template transaction fee is not an integer")
    tmpl["coinbasevalue"] -= fee
    if log:
        print(f"weight trim: dropped {tx.get('txid', 'template tail')}, fee {fee} sat", flush=True)


def mine_key_block(tmpl, info, extra_raw_txs):
    next_block = info["next_block"]
    require(next_block is not None, "current key anchor is missing at the rules height")
    require(info["tip_hash"] == tmpl["previousblockhash"] and info["tip_height"] + 1 == tmpl["height"]
            and next_block["height"] == tmpl["height"], "template and block key state have different tips; retry")
    require(PQ_BLOCK_FROM and SLH_BLOCK_FROM and not PQ_CHALLENGE_SEED_FILE,
            "RPC block keys need ARK0_PQ_BLOCK_FROM, ARK0_SLH_BLOCK_FROM and no PQ challenge seed")
    require(int(PQ_BLOCK_FROM) <= info["height"] and int(SLH_BLOCK_FROM) <= info["height"],
            "block signatures must start no later than the block key rules")
    recovered = recover_attempts(info)
    if recovered is not None:
        return recovered
    current = rpc_key_set(next_block)
    if tmpl["height"] < info["height"]:
        # Bootstrap expectations only cross-check the RPC before activation.
        # They never choose the key, and must not pin P after a rotation.
        require((PQ_BLOCK_KEY_SHA256 or "").lower() == hashlib.sha256(current.mldsa44).hexdigest()
                and (SLH_BLOCK_KEY_SHA256 or "").lower() == hashlib.sha256(current.slhdsa128s).hexdigest(),
                "bootstrap key hashes disagree with getblockkeyinfo")
    current_secret = signing_keys(current)
    require(current_secret is not None, "key directory has no match for next_block")
    step = next_block["step"] if tmpl["height"] >= info["height"] else None
    following, following_secret = approved_change(info)
    approved = following_secret is not None
    if step in ("intent", "land") and not approved:
        alert(f"{step} not authorized or new keys unavailable; letting this change lapse")
    intent = step == "intent" and approved
    land = step == "land" and approved
    keys, secret = (following, following_secret) if land else (current, current_secret)
    reward = reward_spk()
    queued = queued_key_change(tmpl, info)
    planned = list(extra_raw_txs) + [raw for _, raw in queued]
    # Protect a queued transaction even if a node happened to include it in GBT.
    tmpl["transactions"] = [t for t in tmpl["transactions"] if t["data"] not in planned]
    while True:
        attempt = copy.deepcopy(tmpl)
        attempt["transactions"].extend({"data": raw} for raw in planned)
        block, index = prepare_key_block(attempt, reward, info, intent=intent, land=land)
        verdict = proposal(block)
        if verdict == "bad-blk-weight":
            drop_template_tail(tmpl)
            continue
        if verdict is not None and queued:
            alert(f"queued key change failed precheck: {verdict}; producing an ordinary block")
            planned = list(extra_raw_txs)
            queued = []
            continue
        require(verdict is None, f"block proposal failed: {verdict}")
        if approved:
            trial = copy.deepcopy(block)
            sign_key_block(trial, index, attempt, following, following_secret)
        # The one land decision selects both nVersion and the signing keys.
        expected = rpc_key_set(next_block["landing"] if block.nVersion & (1 << info["land_bit"]) else next_block)
        require(keys == expected, "version bits and signing keys disagree")
        sign_key_block(block, index, attempt, keys, secret)
        psbt = miner.generate_psbt(block, tmpl["signet_challenge"])
        processed = json.loads(cli_stdin("walletprocesspsbt", psbt))
        require(processed["complete"], "wallet could not sign the signet solution")
        decoded = miner.decode_challenge_psbt(processed["psbt"])
        block = miner.get_block_from_psbt(decoded)
        solution = miner.get_solution_from_psbt(decoded)
        from test_framework.signet_pq import add_signet_solution
        add_signet_solution(block, solution)
        if block.get_weight() > MAX_BLOCK_WEIGHT:
            drop_template_tail(tmpl)
            continue
        # finish_block appends the solution as well as grinding. It is already
        # present for the weight check, so pass None to append it exactly once.
        block = miner.finish_block(block, None, GRIND)
        blockhex = block.serialize().hex()
        if intent or land:
            submitted = remember_attempt(block, tmpl, info, "land" if land else "intent")
            blockhex, _, result = submit_attempt(submitted)
        else:
            result = cli_stdin("submitblock", blockhex, wallet=False)
        if not result:
            for path, raw in queued:
                archive_key_change(path, raw, block_hash=block.hash_hex, height=tmpl["height"])
        return blockhex, (block.hash_hex if not result else None), (result or None)


def mine_block(extra_raw_txs=()):
    """One producer, a fresh template and fresh node state on every attempt."""
    with producer_lock():
        try:
            tmpl = cli_json("getblocktemplate", '{"rules":["signet","segwit"]}', wallet=False)
            info = block_key_info()
            if info is not None:
                if tmpl["height"] < info["height"]:
                    txid, vout = info["initial_anchor"].split(":")
                    coin = cli("gettxout", txid, vout, "false", wallet=False)
                    if not coin or coin == "null":
                        alert("initial key anchor A0 is missing before H5")
                else:
                    require(info["anchor"]["state"] == "unspent", "current key anchor is not unspent")
                if tmpl["height"] >= info["height"] - 1920 and info["next_block"] is not None:
                    return mine_key_block(tmpl, info, extra_raw_txs)
                require(tmpl["height"] < info["height"], "current key anchor is missing")
            return legacy_mine_block(tmpl, extra_raw_txs)
        except (RuntimeError, subprocess.SubprocessError, OSError) as e:
            alert(str(e))
            raise


def legacy_mine_block(tmpl, extra_raw_txs=()):
    """Assemble, sign and submit one signet block.

    extra_raw_txs are appended to the template's transaction list verbatim;
    new_block() only reads each entry's "data" field, so a transaction the
    mempool refused can still be put into a block.
    Returns (block_hex, blockhash_or_None, submitblock_result).
    """
    check_block_keys(tmpl)
    for raw in extra_raw_txs:
        tmpl["transactions"].append({"data": raw})
    block = miner.new_block(tmpl, reward_spk())
    if PQ_CHALLENGE_SEED_FILE:
        # -signetpqchallenge: the signet solution is the key's ML-DSA-44
        # signature itself, with no wallet and no PSBT (doc/signet-pqchallenge.md).
        from test_framework.signet_pq import signet_p2mr_solution
        pubkey, seckey = pq_key(PQ_CHALLENGE_SEED_FILE)
        solution = signet_p2mr_solution(block, pubkey, seckey, rnd=os.urandom(32))
    else:
        if slh_variables():
            add_slh_and_pq_block_signatures(block, tmpl)
        elif PQ_BLOCK_SEED_FILE:
            add_pq_block_signature(block, tmpl)
        psbt = miner.generate_psbt(block, tmpl["signet_challenge"])
        processed = json.loads(cli_stdin("walletprocesspsbt", psbt))
        require(processed["complete"], f"wallet could not sign the signet solution: {processed}")
        decoded = miner.decode_challenge_psbt(processed["psbt"])
        block = miner.get_block_from_psbt(decoded)
        solution = miner.get_solution_from_psbt(decoded)
    block = miner.finish_block(block, solution, GRIND)
    blockhex = block.serialize().hex()
    result = cli_stdin("submitblock", blockhex, wallet=False)
    accepted = result == ""
    return blockhex, (block.hash_hex if accepted else None), (result or None)


def cmd_mine(args):
    for i in range(args.count):
        blockhex, blockhash, result = mine_block()
        require(result is None, f"block rejected: {result}")
        height = int(cli("getblockcount", wallet=False))
        if args.quiet:
            # The block producer service runs this in a loop; keep it out of
            # the evidence log and print one line for the journal.
            print(f"height {height} {blockhash}", flush=True)
        elif args.count <= 3 or i == args.count - 1:
            record("mine", height=height, blockhash=blockhash)
        else:
            print(f"height {height} {blockhash}")


def trial_key_block(tmpl, info):
    """Sign a next-block candidate using only pending seeds, without state or RPC writes."""
    from test_framework.signet_pq import add_signet_pq_signature, add_signet_solution, verify_signet_pq_signature
    from test_framework.signet_slh import (
        program_slh_pubkey, program_slh_signer, set_signet_slh_signature,
        signet_slh_message, verify_signet_slh_signature,
    )
    pending = info["pending"]
    require(pending is not None and info["next_block"] is not None, "no pending keys to trial-sign")
    require(info["tip_hash"] == tmpl["previousblockhash"] and info["tip_height"] + 1 == tmpl["height"]
            and info["next_block"]["height"] == tmpl["height"], "trial template and key state have different tips; retry")
    require(PQ_BLOCK_FROM and SLH_BLOCK_FROM, "trial signing needs the block signature start heights")
    keys = rpc_key_set(pending)
    current = rpc_key_set(info["next_block"])
    secret = None
    require(os.path.isdir(TRIAL_KEY_DIR), "pending ML-DSA seed directory is missing")
    for name in sorted(os.listdir(TRIAL_KEY_DIR)):
        if name.startswith(".") or not name.endswith(".seed"):
            continue
        pubkey, candidate = pq_key(os.path.join(TRIAL_KEY_DIR, name))
        if pubkey == keys.mldsa44:
            secret = candidate
            break
    require(secret is not None, "pending ML-DSA seed is missing or does not match pending")
    changed_slh = keys.slhdsa128s != current.slhdsa128s
    slh_file = os.path.join(TRIAL_KEY_DIR, "slh-key")
    if changed_slh:
        require(os.path.isfile(slh_file), "pending SLH key file is missing")
        require(program_slh_pubkey(SLH_SIGNER, slh_file, timeout=SLH_PUBKEY_TIMEOUT) == keys.slhdsa128s,
                "trial SLH key does not match pending")
    step = info["next_block"]["step"]
    reward = reward_spk()
    tmpl = copy.deepcopy(tmpl)
    while True:
        block, index = prepare_key_block(tmpl, reward, info, intent=step == "intent", land=step == "land")
        require(index is not None, "trial signing requires the M4-B output")
        challenge = bytes.fromhex(tmpl["signet_challenge"])
        if changed_slh:
            message = signet_slh_message(block, challenge)
            signature = program_slh_signer(SLH_SIGNER, slh_file, pubkey=keys.slhdsa128s,
                                           timeout=SLH_SIGN_TIMEOUT)(message)
        else:
            # The pending pod has no in-force SLH secret. M2 covers this explicit
            # full-size zero signature, not the producer's eventual SLH signature.
            message = signet_slh_message(block, challenge)
            signature = bytes(7856)
        set_signet_slh_signature(block, index, signature, challenge, message)
        add_signet_pq_signature(block, secret, challenge, rnd=os.urandom(32))
        require(verify_signet_pq_signature(block, keys.mldsa44, challenge), "trial ML-DSA verification failed")
        if changed_slh:
            require(verify_signet_slh_signature(block, keys.slhdsa128s, challenge), "trial SLH verification failed")
        # A worst-size classical solution reserves weight but is not a signature.
        # Both PQ message helpers remove this push when calculating their message.
        add_signet_solution(block, bytes(79))
        if block.get_weight() <= MAX_BLOCK_WEIGHT:
            return block, changed_slh
        drop_template_tail(tmpl, log=False)


def cmd_trial(args):
    require(args.poll_interval > 0, "trial poll interval must be positive")
    last_tip = None
    rpcwait = True
    while True:
        try:
            info = block_key_info(rpcwait=rpcwait)
            require(info is not None, "trial signing needs getblockkeyinfo")
            rpcwait = False
            if info["pending"] is not None and info["tip_hash"] != last_tip:
                tmpl = cli_json("getblocktemplate", '{"rules":["signet","segwit"]}', wallet=False)
                last_tip = info["tip_hash"]
                _, changed_slh = trial_key_block(tmpl, info)
                print(f"trial height {tmpl['height']} parent {info['tip_hash']} "
                      f"record {info['pending']['record_sha256']} ML-DSA verified; "
                      f"SLH {'verified' if changed_slh else 'in-force placeholder'}", flush=True)
        except (RuntimeError, subprocess.SubprocessError, OSError, ValueError) as e:
            alert(f"trial signing failed: {e}")
            if args.once:
                return 1
        if args.once:
            return 0
        time.sleep(args.poll_interval)


# ----------------------------------------------------------------- P2MR ----

def demo_tree(key_file="demo_key.hex"):
    """Two-leaf P2MR tree: leaf 'csig' is spendable, leaf 'ret' never is."""
    with open(os.path.join(ARK0, key_file)) as f:
        priv = bytes.fromhex(f.read().strip())
    xonly, _ = compute_xonly_pubkey(priv)
    leaf_csig = CScript([xonly, OP_CHECKSIG])
    leaf_ret = CScript([OP_RETURN])
    info = p2mr_construct([("csig", leaf_csig), ("ret", leaf_ret)])
    return priv, info


def tree_summary():
    priv, info = demo_tree()
    xonly, _ = compute_xonly_pubkey(priv)
    csig, ret = info.leaves["csig"], info.leaves["ret"]
    return {
        "address": p2mr_address(info.merkle_root, HRP),
        "merkle_root": info.merkle_root.hex(),
        "scriptPubKey": info.scriptPubKey.hex(),
        "demo_xonly_pubkey": xonly.hex(),
        "leaf_csig": {
            "script_asm": "<demo_xonly_pubkey> OP_CHECKSIG",
            "script_hex": bytes(csig.script).hex(),
            "leaf_version": hex(csig.leaf_ver),
            "leaf_hash": csig.leaf_hash.hex(),
            "control_block": csig.control_block.hex(),
        },
        "leaf_ret": {
            "script_asm": "OP_RETURN",
            "script_hex": bytes(ret.script).hex(),
            "leaf_version": hex(ret.leaf_ver),
            "leaf_hash": ret.leaf_hash.hex(),
            "control_block": ret.control_block.hex(),
        },
    }


def cmd_addr(args):
    summary = tree_summary()
    os.makedirs(EVIDENCE, exist_ok=True)
    with open(os.path.join(EVIDENCE, "p2mr_tree.json"), "w") as f:
        json.dump(summary, f, indent=2)
        f.write("\n")
    record("p2mr_tree", **summary)


def find_vout(txid, spk_hex):
    tx = cli_json("getrawtransaction", txid, "1", wallet=False)
    for out in tx["vout"]:
        if out["scriptPubKey"]["hex"] == spk_hex:
            return out["n"], int(round(out["value"] * 100_000_000))
    raise AssertionError(f"no output paying {spk_hex} in {txid}")


def cmd_fund(args):
    _, info = demo_tree()
    addr = p2mr_address(info.merkle_root, HRP)
    spk_hex = info.scriptPubKey.hex()
    amount = f"{args.amount:.8f}"

    rc, out, err = cli_try("sendtoaddress", addr, amount)
    if rc == 0:
        txid, method = out, "sendtoaddress"
        fallback_reason = None
    else:
        # Fall back to the raw transaction path and record why.
        fallback_reason = err
        raw = cli("createrawtransaction", "[]", json.dumps({addr: amount}))
        funded = json.loads(cli_stdin("fundrawtransaction", raw))
        signed = json.loads(cli_stdin("signrawtransactionwithwallet", funded["hex"]))
        assert signed["complete"], signed
        txid = cli_stdin("sendrawtransaction", signed["hex"])
        method = "createrawtransaction+fundrawtransaction+signrawtransactionwithwallet"

    blockhex, blockhash, result = mine_block()
    assert result is None, f"funding block rejected: {result}"
    vout, value = find_vout(txid, spk_hex)
    height = int(cli("getblockcount", wallet=False))

    utxo = {"txid": txid, "vout": vout, "value": value, "address": addr,
            "scriptPubKey": spk_hex}
    with open(os.path.join(ARK0, args.save), "w") as f:
        json.dump(utxo, f, indent=2)
    record("fund", method=method, fallback_reason=fallback_reason, address=addr,
           txid=txid, vout=vout, value_sats=value, confirmed_in=blockhash,
           height=height, saved_as=args.save)


# -------------------------------------------------------------- spending ----

def load_utxo(name):
    with open(os.path.join(ARK0, name)) as f:
        return json.load(f)


def build_spend(utxo, stack, dest_spk):
    tx = CTransaction()
    tx.version = 2
    tx.nLockTime = 0
    tx.vin = [CTxIn(COutPoint(int(utxo["txid"], 16), utxo["vout"]), b"", 0)]
    tx.vout = [CTxOut(utxo["value"] - FEE_SATS, dest_spk)]
    witin = CTxInWitness()
    witin.scriptWitness.stack = list(stack)
    tx.wit.vtxinwit = [witin]
    return tx


def sign_csig_leaf(tx, utxo, info, priv):
    leaf = info.leaves["csig"]
    spent = [CTxOut(utxo["value"], info.scriptPubKey)]
    sighash = TaprootSignatureHash(tx, spent, SIGHASH_DEFAULT, input_index=0,
                                   scriptpath=True, leaf_script=leaf.script,
                                   leaf_ver=leaf.leaf_ver,
                                   codeseparator_pos=NO_CODESEPARATOR)
    return sign_schnorr(priv, sighash)


def dest_script(cache=None):
    """Destination for a demo spend.

    The malformed cases pass a cache file so that the transaction the mempool
    refuses and the transaction the block carries are byte for byte the same,
    and therefore share a txid.
    """
    path = os.path.join(ARK0, cache) if cache else None
    if path and os.path.exists(path):
        with open(path) as f:
            addr = f.read().strip()
    else:
        addr = cli("getnewaddress", "ark0-p2mr-demo-destination", "bech32m")
        if path:
            with open(path, "w") as f:
                f.write(addr)
    return addr, bytes.fromhex(cli_json("getaddressinfo", addr)["scriptPubKey"])


def cmd_spend(args):
    priv, info = demo_tree()
    utxo = load_utxo(args.utxo)
    leaf = info.leaves["csig"]
    dest_addr, dest_spk = dest_script()

    # Placeholder witness first, then the same stack with the real signature:
    # the signature covers the transaction, not the witness.
    stack = [b"", bytes(leaf.script), leaf.control_block]
    tx = build_spend(utxo, stack, dest_spk)
    sig = sign_csig_leaf(tx, utxo, info, priv)
    stack[0] = sig
    tx = build_spend(utxo, stack, dest_spk)
    rawhex = tx.serialize().hex()

    txid = cli_stdin("sendrawtransaction", rawhex)
    in_mempool = txid in json.loads(cli("getrawmempool", wallet=False))
    blockhex, blockhash, result = mine_block()
    assert result is None, f"block rejected: {result}"

    confirmed = cli_json("getrawtransaction", txid, "1", wallet=False)
    spent_check = cli("gettxout", utxo["txid"], str(utxo["vout"]), wallet=False)
    height = int(cli("getblockcount", wallet=False))
    tip_b = cli("getbestblockhash", wallet=False, node=NODE_B)
    seen_b = cli_json("getrawtransaction", txid, "1", wallet=False, node=NODE_B)

    os.makedirs(EVIDENCE, exist_ok=True)
    with open(os.path.join(EVIDENCE, "spend_raw.hex"), "w") as f:
        f.write(rawhex + "\n")
    record("valid_spend",
           txid=txid, entered_mempool=in_mempool, raw_hex=rawhex,
           witness=[s.hex() for s in stack],
           blockhash=blockhash, height=height,
           confirmations=confirmed["confirmations"],
           vsize=confirmed["vsize"], weight=confirmed["weight"],
           fee_sats=FEE_SATS, destination=dest_addr,
           prevout_gettxout=(spent_check or "null (already spent)"),
           nodeB_besthash=tip_b,
           nodeB_confirmations=seen_b["confirmations"],
           nodeB_blockhash=seen_b["blockhash"])


# ---------------------------------------------------- malformed spending ----

def make_bad_tx(mode, utxo, info, priv, dest_spk):
    """Build one malformed P2MR spend. Returns (tx, stack, description)."""
    leaf = info.leaves["csig"]
    if mode == "lowbit":
        # c[0] with the low bit cleared. BIP-360 requires c[0] | 1, so that an
        # implementation reading the leaf version as c[0] rather than
        # c[0] & 0xfe fails immediately.
        control = bytes([leaf.control_block[0] & 0xfe]) + leaf.merklebranch
        desc = "control block first byte 0xc1 -> 0xc0 (low bit cleared)"
    elif mode == "wrongroot":
        # A well formed control block whose Merkle path folds to some other
        # root, so it does not reach the witness program.
        control = bytes([leaf.control_block[0]]) + bytes(P2MR_CONTROL_NODE_SIZE)
        desc = "control block with an all-zero inner node: path misses the root"
    elif mode == "wrongkey":
        control = leaf.control_block
        desc = "well formed spend signed by a different key"
    else:
        raise AssertionError(mode)

    stack = [b"", bytes(leaf.script), control]
    tx = build_spend(utxo, stack, dest_spk)
    if mode == "wrongkey":
        with open(os.path.join(ARK0, "demo_wrong_key.hex")) as f:
            wrong = bytes.fromhex(f.read().strip())
        stack[0] = sign_csig_leaf(tx, utxo, info, wrong)
    else:
        # The spend fails before the signature is looked at; 64 zero bytes are
        # a well formed placeholder.
        stack[0] = bytes(64)
    tx = build_spend(utxo, stack, dest_spk)
    return tx, stack, desc


def cmd_badspend(args):
    priv, info = demo_tree()
    utxo = load_utxo(args.utxo)
    _, dest_spk = dest_script("bad_dest_address.txt")
    tx, stack, desc = make_bad_tx(args.mode, utxo, info, priv, dest_spk)
    rawhex = tx.serialize().hex()

    rc, out, err = cli_try("sendrawtransaction", rawhex)
    assert rc != 0, f"mempool accepted a malformed spend: {out}"
    os.makedirs(EVIDENCE, exist_ok=True)
    path = os.path.join(EVIDENCE, f"bad_{args.mode}.hex")
    with open(path, "w") as f:
        f.write(rawhex + "\n")
    record("mempool_reject", mode=args.mode, description=desc,
           txid=tx.txid_hex, raw_hex_file=path, raw_hex=rawhex,
           witness=[s.hex() for s in stack],
           sendrawtransaction_error=err)


def cmd_badblock(args):
    """Put a malformed spend into a signet block and submit it to both nodes.

    Everything this writes into the evidence pack is asserted first, and the
    assertions are the point of the command. Recording node B's answer without
    checking it, or accepting any rejection reason at all, would let a run that
    proved nothing produce a file that looks like proof: a block refused
    because it was malformed in some unrelated way, or refused by node A while
    node B quietly accepted it, would have been written out just the same.
    """
    priv, info = demo_tree()
    utxo = load_utxo(args.utxo)
    _, dest_spk = dest_script("bad_dest_address.txt")
    tx, stack, desc = make_bad_tx(args.mode, utxo, info, priv, dest_spk)
    rawhex = tx.serialize().hex()

    # Both tips before, so that "nothing moved" can be checked on both nodes
    # rather than assumed for the one that was not watched.
    tip_before = cli("getbestblockhash", wallet=False)
    height_before = int(cli("getblockcount", wallet=False))
    tip_b_before = cli("getbestblockhash", wallet=False, node=NODE_B)
    height_b_before = int(cli("getblockcount", wallet=False, node=NODE_B))

    blockhex, blockhash, result = mine_block([rawhex])
    tip_after = cli("getbestblockhash", wallet=False)
    height_after = int(cli("getblockcount", wallet=False))

    rc_b, out_b, err_b = cli_try("submitblock", blockhex, wallet=False, node=NODE_B)
    tip_b_after = cli("getbestblockhash", wallet=False, node=NODE_B)
    height_b_after = int(cli("getblockcount", wallet=False, node=NODE_B))

    # The RPC call has to have worked. submitblock reports a rejected block in
    # its result string, not as an error, so a non-zero exit means the call
    # never reached node B or was refused by it. The "rejection" recorded below
    # would then be an artefact of the tooling rather than of consensus.
    assert rc_b == 0, f"node B submitblock RPC failed: {err_b or out_b}"

    # Both nodes refuse it, and refuse it for the script failure specifically.
    # `result is not None` alone accepts any of the dozen other reasons a block
    # can be rejected, including ones that would mean the test never reached
    # the P2MR rules at all.
    assert result is not None, "node A accepted a block with a malformed P2MR spend"
    assert result.startswith(BLOCK_REJECT), \
        f"node A rejected the block, but not for a script failure: {result}"
    assert out_b.startswith(BLOCK_REJECT), \
        f"node B rejected the block, but not for a script failure: {out_b}"

    # Neither node moved. A tip that changed while this ran means another block
    # arrived, so the readings no longer describe one event, and a tip that
    # changed to this block's hash would mean it was accepted after all.
    assert tip_after == tip_before, \
        f"node A tip moved on a rejected block: {tip_before} -> {tip_after}"
    assert tip_b_after == tip_b_before, \
        f"node B tip moved on a rejected block: {tip_b_before} -> {tip_b_after}"
    assert height_after == height_before, "node A height moved on a rejected block"
    assert height_b_after == height_b_before, "node B height moved on a rejected block"

    # Written only now, after every check above has held.
    os.makedirs(EVIDENCE, exist_ok=True)
    path = os.path.join(EVIDENCE, f"badblock_{args.mode}.hex")
    with open(path, "w") as f:
        f.write(blockhex + "\n")

    record("block_reject", mode=args.mode, description=desc,
           tx_txid=tx.txid_hex, tx_raw_hex=rawhex,
           block_hex_file=path, block_bytes=len(blockhex) // 2,
           block_height_attempted=height_before + 1,
           submitblock_result_nodeA=result,
           submitblock_result_nodeB=out_b,
           tip_before=tip_before, tip_after=tip_after,
           nodeB_tip_before=tip_b_before, nodeB_tip_after=tip_b_after)


def cmd_nonstandard(args):
    """An upgraded leaf version is consensus valid but does not relay.

    Leaf 'future' carries leaf version 0xfa. BIP-360, like BIP-341, leaves the
    script of an unknown leaf version unexecuted, so the spend succeeds as long
    as the control block reaches the root. Policy still refuses to relay it, so
    only a block can carry it: the mempool and the block layer deliberately
    disagree here, which is the opposite of the malformed cases above.
    """
    with open(os.path.join(ARK0, "demo_key.hex")) as f:
        priv = bytes.fromhex(f.read().strip())
    xonly, _ = compute_xonly_pubkey(priv)
    info = p2mr_construct([("future", CScript([OP_RETURN]), LEAF_VERSION_FUTURE),
                           ("csig", CScript([xonly, OP_CHECKSIG]))])
    addr = p2mr_address(info.merkle_root, HRP)
    spk_hex = info.scriptPubKey.hex()

    fund_txid = cli("sendtoaddress", addr, "0.50000000")
    _, fund_block, result = mine_block()
    assert result is None, f"funding block rejected: {result}"
    vout, value = find_vout(fund_txid, spk_hex)
    utxo = {"txid": fund_txid, "vout": vout, "value": value}

    leaf = info.leaves["future"]
    _, dest_spk = dest_script("bad_dest_address.txt")
    # No signature: the 0xfa leaf script is never executed.
    stack = [bytes(leaf.script), leaf.control_block]
    tx = build_spend(utxo, stack, dest_spk)
    rawhex = tx.serialize().hex()

    rc, out, err = cli_try("sendrawtransaction", rawhex)
    assert rc != 0, f"an upgraded leaf version relayed: {out}"

    tip_before = cli("getbestblockhash", wallet=False)
    blockhex, blockhash, block_result = mine_block([rawhex])
    assert block_result is None, \
        f"block with an upgraded leaf version rejected: {block_result}"
    confirmed = cli_json("getrawtransaction", tx.txid_hex, "1", wallet=False)
    seen_b = cli_json("getrawtransaction", tx.txid_hex, "1", wallet=False, node=NODE_B)

    record("nonstandard_but_valid",
           description="leaf version 0xfa: refused by the mempool, accepted in a block",
           address=addr, merkle_root=info.merkle_root.hex(),
           leaf_version=hex(LEAF_VERSION_FUTURE),
           control_block=leaf.control_block.hex(),
           fund_txid=fund_txid, fund_block=fund_block,
           txid=tx.txid_hex, raw_hex=rawhex,
           witness=[s.hex() for s in stack],
           sendrawtransaction_error=err,
           tip_before=tip_before, blockhash=blockhash,
           height=int(cli("getblockcount", wallet=False)),
           confirmations=confirmed["confirmations"],
           nodeB_confirmations=seen_b["confirmations"])


def cmd_chaintips(args):
    record("chaintips",
           nodeA=cli_json("getchaintips", wallet=False),
           nodeB=cli_json("getchaintips", wallet=False, node=NODE_B))


def cmd_status(args):
    a = cli_json("getblockchaininfo", wallet=False)
    b = cli_json("getblockchaininfo", wallet=False, node=NODE_B)
    dep = cli_json("getdeploymentinfo", wallet=False)
    record("status",
           nodeA={"blocks": a["blocks"], "bestblockhash": a["bestblockhash"],
                  "chain": a["chain"], "signet_challenge": a["signet_challenge"]},
           nodeB={"blocks": b["blocks"], "bestblockhash": b["bestblockhash"]},
           p2mr=dep["deployments"]["p2mr"],
           subversion=cli_json("getnetworkinfo", wallet=False)["subversion"])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("mine")
    s.add_argument("count", type=int, nargs="?", default=1)
    s.add_argument("--quiet", action="store_true",
                   help="print one line per block, write nothing to the evidence log")
    s.set_defaults(fn=cmd_mine)
    s = sub.add_parser("trial")
    s.add_argument("--once", action="store_true", help="check the current pending candidate and exit")
    s.add_argument("--poll-interval", type=float, default=5)
    s.set_defaults(fn=cmd_trial)
    s = sub.add_parser("addr")
    s.set_defaults(fn=cmd_addr)
    s = sub.add_parser("fund")
    s.add_argument("--amount", type=float, default=0.5)
    s.add_argument("--save", default="utxo1.json")
    s.set_defaults(fn=cmd_fund)
    s = sub.add_parser("spend")
    s.add_argument("--utxo", default="utxo1.json")
    s.set_defaults(fn=cmd_spend)
    s = sub.add_parser("badspend")
    s.add_argument("mode", choices=["lowbit", "wrongroot", "wrongkey"])
    s.add_argument("--utxo", default="utxo2.json")
    s.set_defaults(fn=cmd_badspend)
    s = sub.add_parser("badblock")
    s.add_argument("mode", choices=["lowbit", "wrongroot", "wrongkey"])
    s.add_argument("--utxo", default="utxo2.json")
    s.set_defaults(fn=cmd_badblock)
    s = sub.add_parser("nonstandard")
    s.set_defaults(fn=cmd_nonstandard)
    s = sub.add_parser("chaintips")
    s.set_defaults(fn=cmd_chaintips)
    s = sub.add_parser("status")
    s.set_defaults(fn=cmd_status)

    args = p.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main() or 0)
