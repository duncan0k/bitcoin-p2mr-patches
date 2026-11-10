# Ark-0 manifests

The Kubernetes side of moving the experimental signet off its host. This was
applied on 2026-09-16; `../ARK0-MIGRATION.md` is the procedure and carries the
record of that run, and it is the document to follow, not this one. This file
says what each manifest is and what has to be filled in first.

| File | What it creates |
|---|---|
| `00-namespace.yaml` | the `ark0` namespace |
| `10-configmap.yaml` | **template** for `ark0-conf`: both node configurations and the coinbase destination. Deliberately absent from `kustomization.yaml`; render it first |
| `render-config.sh` | fills that template, refuses placeholder or implausible values, and diffs against the live object before anything is applied |
| `15-networkpolicy.yaml` | default-deny ingress for the namespace, plus each node's P2P and RPC ports re-opened to pods in this namespace; see the caveat below |
| `20-pvcs.yaml` | `data-nodea-0` and `data-nodeb-0` for the existing chain, plus `ark0-producer-state` for M5-K operational state |
| `25-seed-pod.yaml` | `ark0-seed`, the helper pod the chain is copied through |
| `30-services.yaml` | headless `ark0-nodea` and `ark0-nodeb` |
| `40-statefulset-nodea.yaml` | node A, the block producing node |
| `41-statefulset-nodeb.yaml` | node B, the verifying node |
| `50-miner.yaml` | `ark0-miner`, the block producer |
| `55-trial-signer.yaml` | opt-in `ark0-trial-signer`, with only pending seeds and read-only RPC |
| `60-observe.yaml` | `ark0-observe`: the ten minute observation probe, its 1Gi volume, its script, `alert.py`, which reports problems in the logs to a webhook and sends a heartbeat out of the cluster, and the ServiceAccount that lets it read the three pod phases |
| `70-soak.yaml` | `ark0-soak`: the six hourly M0.5 wallet round trip and its script; it writes `soak.log` to the observation volume |

The numbers are the order to apply them in. Do not apply the directory in one
go: the chain has to be copied into the volumes between `25-seed-pod.yaml` and
the two StatefulSets, or the nodes start empty and node A mines a branch that
competes with the one the host already has.

`producer/` is not a manifest. It holds the two scripts the block producer
image runs, `ark0.py` and `miner_loop.sh`, which `../stage-miner.sh` copies
into the image build context. They used to live only in an operator's home
directory, which meant this checkout could not build the image and no reader
could see what went into it. Every path and the wallet name they use comes from
the environment with a documented default, so the same file runs on a
workstation and in a pod; `../Dockerfile.miner` sets the pod values and edits
neither file.

## The configuration is rendered, never applied as it stands

`10-configmap.yaml` is a template. It carries two placeholders, because both
values belong to one particular network rather than to this repository, and a
third value that is right for one cluster and wrong for the next. None of them
is a secret.

| Placeholder or value | What it is |
|---|---|
| `REPLACE_WITH_SIGNET_CHALLENGE` | the `signetchallenge=` line both nodes run |
| `REPLACE_WITH_REWARD_ADDRESS` | the coinbase destination the producer pays to |
| `rpcallowip=10.42.0.0/16` | the cluster's pod range; this cluster runs a `/24` |

Applying this file unrendered replaces both running nodes' configuration with
the literal string `REPLACE_WITH_SIGNET_CHALLENGE`, which is why it is no
longer in `kustomization.yaml` and why `kubectl apply -k` cannot do it. A
server-side dry run does not protect you here: the API server checks that a
ConfigMap holds strings, not that the strings are a usable `bitcoin.conf`.

`render-config.sh` is the supported path:

```bash
KUBECTL="sudo k3s kubectl" ./render-config.sh --from-live -o ~/ark0-conf.yaml
```

It fills the values, refuses anything missing, still a placeholder, or the
wrong shape, and then shows `kubectl diff` against the live object. Nothing is
applied unless you add `--apply`, and `--apply` runs the diff first.

| Source | Where the values come from |
|---|---|
| `--from-live` | the `ark0-conf` already on the cluster |
| `--from-host DIR` | `DIR/nodeA/bitcoin.conf` and `DIR/reward_address.txt` |
| environment | `ARK0_SIGNET_CHALLENGE`, `ARK0_REWARD_ADDRESS`, `ARK0_RPCALLOWIP` |

Prefer `--from-live` on a running network. It is what the nodes are reading, so
a reported "no difference" is proof that the render reproduced the running
configuration exactly rather than approximately. `rpcallowip` falls back to the
cluster's own pod CIDR when nothing supplies one.

The rendered file is not a secret but it is not repository content either.
Write it outside the checkout; `-o` is required so that it cannot default into
one.

## The Secrets

All of them are created by hand and none appears in any file here. `kubectl create
secret` keeps their values out of the shell history only if the shell is
configured to ignore commands with a leading space, so prefer `--from-file`
over `--from-literal` where there is a choice.

**`ark0-rpc`**, the RPC credentials, two keys:

| Key | Content | Read by |
|---|---|---|
| `rpcauth` | one `user:salt$hash` line, without the `rpcauth=` prefix | both nodes, expanded into `-rpcauth=` |
| `rpccredentials.conf` | two lines, `rpcuser=` and `rpcpassword=` | the producer, appended to the client configurations its entry point writes |

Generate the pair with Core's own tool, `share/rpcauth/rpcauth.py` in the
source tree. The hash is what the nodes get, so the password never reaches a
node's command line; the password is what the producer gets, in a file, so it
never reaches a command line either.

**`ark0-signer`**, one key, `signer.wif`, from `~/.ark0/signer.wif`.

It is insurance, not a dependency. Node A's `ark0` wallet already holds the
signing key and travels with node A's data directory, so the producer signs
through `walletprocesspsbt` and never reads this file. M5-K removes its mount
from the producer; rebuilding the wallet uses a separate temporary pod.

**`ark0-pq-signer`**, initially one key, `seed`: the 32-byte seed of the ML-DSA-44 block
key, as 64 hex characters on one line. The public key derived from it is the one
the node images fix for Ark-0 (`ARK0_PQ_BLOCK_PUBKEY` in the Core series, M2),
and its SHA256 is what `50-miner.yaml` gives the producer as
`ARK0_PQ_BLOCK_KEY_SHA256`. M5-K adds new seeds as further Secret entries and
selects the block key by the node's RPC fingerprints, as described below.

Unlike `ark0-signer` it is a dependency. The producer derives the key from it
and signs every block with it from `ARK0_PQ_BLOCK_FROM` on, and from height
20000 the nodes refuse a block without that signature: without this Secret the
producer's pod does not start, and a producer that cannot read it mines no
Ark-0 block. The seed is generated once, off the cluster, and kept in encrypted
backups; the Secret is made from a file, as the other two are:

```sh
sudo k3s kubectl -n ark0 create secret generic ark0-pq-signer --from-file=seed=seed.hex
```

The exact commands for the first two are in `../ARK0-MIGRATION.md`, step 3.

**`ark0-slh-signer`** (M4-B, on Ark-0 from height 55000), one key, `key`: the 48
bytes `SK.seed || SK.prf || PK.seed` of the SLH-DSA-SHA2-128s block key, raw,
from the operating system's CSPRNG. Its public key is
`012b50fafe6e265ce48cb16b0c28cfe25957c6b9410e353bcb88733b9a841b5e`, SHA256
`a64c10772542226abe2b1495b2576f50773d3725c5065f48abb5d4559fdef569`. It is the
third block key: from height 55000 the chain stops without any one of the three.
`50-miner.yaml` mounts it at `/slh` (optional, so that the pod starts before it
exists) and, once the operator puts the three `ARK0_SLH_*` variables in at the
roll, gives the producer `ARK0_SLH_BLOCK_KEY_FILE=/slh/key`.
Only the signer program, `signet-slh-sign` in the producer image, reads it; it
prints the signature after verifying it, or the public key with `-pubkey`, and
never the key.

**The backup: option (b), decided and done.** On the operator's Windows machine
the raw key passes through the backup tool's Node process, whose memory can be
paged to disk, hibernated or dumped. The M2 and M3 block keys were backed up
that way. The project owner had two options:

- **(a)** the encrypted backup made on the Linux host below (the backup tool
  needs only the backup public key), the operator's machine receiving and
  uploading only ciphertext, and the restore drill decrypting on a Linux host
  that meets the same preconditions;
- **(b)** as for the M2 and M3 keys: the backup tool on the operator's Windows
  machine, with its paging, hibernation and crash-dump exposure.

Option (b) was recorded in the runbook, and on 2026-11-02 the key was made:

- generated on the Linux host with the steps below;
- backed up the same day in three encrypted backups, each restored and checked
  against the public key above;
- put in the Secret `ark0-slh-signer`.

**Still to come before the height:** the restore drill with the producer image
(M4 design section 4.5): a backup restored and used to sign with that image's
`signet-slh-sign`, the signature checked against the public key.

The steps that run on the Linux host: **Linux only** (Windows and Git Bash are
not supported for them; Git Bash's `/dev/shm` is a directory on disk), with
`signet-slh-sign` from the producer image. Every check fails closed: a command
that cannot run stops the procedure, and its exit status is checked apart from
its output. Run on 2026-11-02, when the key was generated.

Why a core limit of 1 byte (Linux `fs/coredump.c`, checked at v6.17, commit
`e5f0a698b34e`): `coredump_pipe()` aborts the dump when `RLIMIT_CORE` is 1, the
value it uses to catch recursive crashes, so a pipe `core_pattern` (which
otherwise ignores the limit) gets nothing; `coredump_file()` writes nothing when
the limit is below the format's `min_coredump`, a page for ELF. A socket
`core_pattern` (`@`, from Linux 6.17) goes through `coredump_socket()`, which
checks no limit: the procedure stops on one. `sudo` 1.9.9 and later sets the
core limit of its command to 0, which a pipe pattern ignores, so the one step
that runs through `sudo` and reads the key (`kubectl`) sets 1:1 again inside it
(`sudo prlimit --core=1:1 --`) and checks it before it runs; the backup step of
option (a), when it is written, does the same.

```sh
set -eu; umask 077                                     # every file below: owner only
fail() { echo "stopped: $*" >&2; exit 1; }
os="$(uname -s)" || fail "uname"; [ "$os" = Linux ] || fail "Linux only"
n="$(wc -l < /proc/swaps)" || fail "cannot read /proc/swaps"
[ "$n" = 1 ] || fail "swap is on (/proc/swaps lists more than its header)"
states="$(cat /sys/power/state)" || fail "cannot read /sys/power/state"
case " $states " in
  *" disk "*)                                          # the kernel can hibernate: confirm by hand
    echo "Confirm that this host cannot hibernate: hibernate.target, hybrid-sleep.target and"
    echo "suspend-then-hibernate.target masked, no resume= on the kernel command line, swap off."
    printf 'Type "hibernation is off" to go on: '; read -r answer || fail "no answer"
    [ "$answer" = "hibernation is off" ] || fail "hibernation not confirmed off" ;;
esac
# No process of the procedure may dump core while it holds the key: a core limit of exactly 1
# byte, soft and hard, set on this shell so that every child inherits it (ulimit -c counts blocks).
command -v prlimit > /dev/null || fail "prlimit is not available"
prlimit --pid $$ --core=1:1 || fail "prlimit"
lim="$(prlimit --pid $$ --core --noheadings --output SOFT,HARD)" || fail "prlimit"
set -- $lim; [ "$*" = "1 1" ] || fail "the core limit is not 1:1 ($lim)"
cp="$(cat /proc/sys/kernel/core_pattern)" || fail "cannot read core_pattern"
case "$cp" in @*) fail "core_pattern is a socket, which no core limit stops" ;; esac
# sudo (1.9.9 and later) runs its command with a core limit of 0, which a pipe core_pattern ignores:
# every command run through sudo that reads the key sets the limit again after the privilege change,
# inside the sudo, and checks it before it runs. No other step changes users or limits (no su,
# env -i or systemd-run); one added later must do the same.
as_root() {
  sudo prlimit --core=1:1 -- sh -c 'l="$(prlimit --pid $$ --core --noheadings --output SOFT,HARD)" || exit 97
    [ "$(echo $l)" = "1 1" ] || exit 98; exec "$@"' as_root "$@"
}
d="$(mktemp -d /dev/shm/ark0-slh.XXXXXX)" || fail "mktemp"
cleanup() { rm -f -- "$d/key" "$d/pub"; rmdir -- "$d" 2> /dev/null || true; }
trap cleanup EXIT                                      # before the key exists; every signal
for sig in HUP INT QUIT PIPE TERM; do                  # takes the same path (dash skips EXIT
  trap "cleanup; trap - EXIT; exit 1" "$sig"           # traps on an untrapped signal)
done
fs="$(findmnt -n -o FSTYPE --target "$d")" || fail "findmnt"
[ "$(printf '%s\n' "$fs" | tail -n 1)" = tmpfs ] || fail "$d is not on tmpfs"
head -c 48 /dev/urandom > "$d/key" || fail "key generation"
signet-slh-sign -pubkey "$d/key" > "$d/pub" || fail "signet-slh-sign -pubkey"
python3 - "$d/pub" <<'PY' || fail "public key hash"
import hashlib
import sys
with open(sys.argv[1]) as f:
    print(hashlib.sha256(bytes.fromhex(f.read())).hexdigest())
PY
# ^ ARK0_SLH_BLOCK_KEY_SHA256; the runbook and the release notes give the same SHA256
#
# The three backups go here, as the runbook records (option (b) above).
as_root k3s kubectl -n ark0 create secret generic ark0-slh-signer --from-file=key="$d/key" || fail "kubectl"
cleanup; trap - EXIT; test ! -e "$d" || fail "$d was not removed"; echo "removed $d"
```

SLH-DSA is stateless: restoring a backup or moving the producer reuses no
one-time key.

### M4-B: what has to be live, and in which order

1. `blockreservedweight=48000` on node A (`10-configmap.yaml`), **before** the
   first block with an SLH output. It was 16000 for M2. The SLH output is
   31,504 weight units on top of M2's push: with 16000 a full template no longer
   fits once the producer inserts it, and the block is refused for its size
   (`bad-blk-length` or `bad-blk-weight`; `feature_signet_slhblock.py` shows
   it). M5-K raises the value here to 52000; it takes effect when node A restarts
   with the new configuration.
2. The producer image with `signet-slh-sign` (`Dockerfile.miner`,
   `../stage-miner.sh`), from a build of the M4-B series.
3. The Secret `ark0-slh-signer`.
4. The Core series and `ark0.py` with the Ark-0 height and key
   (`ARK0_SLH_BLOCK_HEIGHT` 55000, `ARK0_SLH_KEY_SHA256` `a64c1077…f569`): with
   both set, `ark0.py` refuses to mine an Ark-0 block without the three
   `ARK0_SLH_*` variables, so 4 and 5 go live in the same roll.
5. The three `ARK0_SLH_*` variables in `50-miner.yaml`, set by the operator at
   that roll, with a start at least 1,920 blocks (about 48 hours) before the
   height, at most 53080; `ark0.py` refuses a later one, a wrong key hash and a
   missing variable.

The producer signs in a fixed order: the SLH output first (placeholder,
`slh_msg`, the signer, the full output), then the ML-DSA-44 signature over it,
then the classical solution. `producer/test_m4b_producer.py` runs `ark0.py`
against a local node of the M4-B build and checks that and every gate.

### M5-K: what has to be live

1. Roll the M5-K Core build and finish its validation from genesis. Check
   `getblockkeyinfo true`, its `migration.validated`, rule height, anchor and
   next-block keys. Restart node A with `blockreservedweight=52000` before
   rolling the producer. The same RPC path is used on a private signet.
2. Create `ark0-producer-state` from `20-pvcs.yaml`. The deployment mounts it
   at `/producer`; its init container makes `/producer/state` and `queue`
   private to uid/gid 10000 (0700). Only that deployment account may write
   these paths; restrict cluster permissions to attach or exec into this PVC.
   Keep the deployment at one replica with `Recreate`.
3. Roll the producer with the M5-K test framework and miner functions, the
   existing M4-B SLH variables and Secret, and `ARK0_PQ_BLOCK_KEY_DIR=/pq`.
   Every non-hidden regular file there is a 32-byte ML-DSA seed in hex;
   additional entries of `ark0-pq-signer` hold new seeds. Do not remove the
   current seed before a change lands. RPC SHA256 fingerprints select keys
   from H5 minus 1,920; bootstrap hash variables only cross-check before H5.
   `ARK0_BLOCK_KEYS_REQUIRED=1` makes an absent RPC or disabled rules fatal.
4. Place one signed key-change transaction in hex per file in
   `/producer/state/queue` (`ARK0_KEY_CHANGE_QUEUE`). Use a hidden temporary
   file, mode 0600, then rename it into place. The producer retries from its
   `nLockTime + 1` while below `E - min_delay - 100`, never below H5 or at
   E minus 1/E. Failed prechecks retain the file and emit `ALERT` on stderr;
   accepted changes and stale anchor spends move into `/producer/state/archive`
   (0700), with raw transactions in atomic, fsynced 0600 JSON files. Mined
   entries also record the inclusion block hash and height. On every block,
   a detached inclusion or a restored spent anchor requeues an entry inside
   that same retry window; expired entries stay archived. Every move is logged.
   Keep the archive on the PVC and route log alerts separately.
5. `/producer/state/landing-allowlist` (`ARK0_LANDING_ALLOWLIST`), mode 0600,
   contains one approved `getblockkeyinfo.pending.record_sha256` per line (the
   SHA256 of the record's 2743-byte payload, so it can be worked out from the signed
   key change before the change is mined);
   blank lines and `#` comments are allowed. Replace it atomically. Until the
   node's record fingerprint is approved and N is present and trial-signs,
   neither intent nor landing is authorized. Keep queue and approvals on the
   PVC across restarts. No producer state belongs on the home emptyDir.
6. `/producer/state/producer.lock` (`ARK0_PRODUCER_LOCK`, 0600) is an OS lock,
   released on process death. Do not delete it to bypass a live process.
   `/producer/state/manual-lapse` (`ARK0_MANUAL_LAPSE_FILE`, 0600) requests a
   lapse: an empty file or `*` applies to every pending change; otherwise it
   lists record fingerprints. The producer also durably adds a fingerprint
   there after `submitblock` rejects its own landing with `bad-signet-pqblk`,
   `bad-signet-slhblk`, `bad-signet-keyland` or `duplicate-invalid`. Before
   submitting an intent or landing it atomically writes and fsyncs a 0600 JSON
   attempt in `/producer/state/attempts` (0700): the complete candidate block,
   block hash, parent hash, height, record fingerprint and step. Submission
   outcomes are also written atomically and fsynced. At startup it resubmits an
   unfinished attempt only when its hash, current parent, height, pending record
   and step match. Replay applies the same current allowlist, manual lapse,
   landing refusal and following signing key checks as a new block; if approval
   is withdrawn or keys are missing, it leaves the attempt unfinished, emits one
   ALERT and produces an ordinary block without recording a refusal.
   Acceptance or a valid duplicate finishes the attempt; a landing-related
   refusal durably lapses the change even if the node forgot its invalid flag
   or never indexed the block. An absent outcome alone never
   means refusal: a crash before submission can still land the saved block.
   An invalid landing tip at E on the current parent only lapses the change
   when all identity fields match its own recorded landing attempt. Older
   unfinished records without a saved block require an attributed invalid tip
   or operator recovery before another block can be made.
   Other invalid landing tips emit `ALERT` and are ignored. A proposal failure,
   timeout or RPC error exits for the loop's retry and never writes this marker.
7. The producer no longer mounts `/signer`. Rebuilding the classical wallet
   uses a separate temporary pod. The current release supports multiple
   ML-DSA seeds and one SLH key file; the rehearsal rotates ML-DSA only.
8. As soon as `getblockkeyinfo.pending` appears, run `55-trial-signer.yaml`
   with the same producer image. It is opt-in, outside `kustomization.yaml`;
   it does not mount `/pq`, `/slh`, `/signer`, producer state or a writable
   volume, and its root filesystem is read-only. Supply a separate Secret
   `ark0-trial-signer` containing only pending ML-DSA seeds in hex under names
   ending in `.seed`; for an SLH change also supply the new 48-byte binary
   material as `slh-key`. Do not put any in-force seed in that Secret.
   This manifest names the Secrets; it does not generate keys.

   Give node A a dedicated `ark0trial` RPC user with its own `rpcauth`, and
   configure `rpcwhitelist=ark0trial:getblockkeyinfo,getblocktemplate,validateaddress`
   and `rpcwhitelistdefault=0` in node A's live configuration before restarting
   it. The latter preserves access for the existing RPC users. Supply the
   matching client configuration in Secret `ark0-trial-rpc`, key `bitcoin.conf`:
   `signet=1`, a `[signet]` section, `rpcconnect=ark0-nodea`, `rpcport=38432`,
   and this user's `rpcuser`/`rpcpassword`. Never reuse `ark0-rpc`. Check that
   this user can read templates/state and cannot call `walletprocesspsbt` or
   `submitblock` before rolling the trial pod. On a private chain, match the
   manifest's two signature start heights to the producer's settings.

   Apply or roll it with the running producer's immutable image reference:

   ```sh
   image=$(kubectl -n ark0 get deployment ark0-miner -o jsonpath='{.spec.template.spec.containers[0].image}')
   kubectl set image --local -f contrib/k3s/ark0/55-trial-signer.yaml trial="$image" -o yaml | kubectl apply -f -
   kubectl -n ark0 rollout status deployment/ark0-trial-signer
   kubectl -n ark0 logs -f deployment/ark0-trial-signer
   ```

   On the cluster requiring `../overlays/root-sockets/`, that overlay does not
   select this opt-in Deployment. Apply its same pod security-context
   replacement before checking RPC connectivity:

   ```sh
   kubectl -n ark0 patch deployment ark0-trial-signer --type=json -p='[{"op":"replace","path":"/spec/template/spec/securityContext","value":{"runAsUser":0,"runAsGroup":0}}]'
   ```

   Its container still has a read-only root filesystem and read-only mounts.
   Every new tip with pending keys gets one result line, including when
   `next_block.step` is null. Missing keys, signing and verification failures
   emit `ALERT`. After updating its Secret, restart this Deployment to check
   the current tip again. The producer still performs its own final trial at
   E minus 1/E. Near E minus 1,000, install the pending ML-DSA seed in the
   producer's separate Secret as scheduled. Once the change has landed or
   lapsed and `pending` is null, delete Deployment `ark0-trial-signer` and its
   two dedicated Secrets; recreate them for the next pending change.

The trial pod assembles a candidate from the current template and reward
script, including PQA1, and assumes approval for the intent/landing layout
reported by RPC. It cannot read the producer's allowlist or queue. It signs
`signet_pq_message` with context `SIGNET/PQBLOCK/EXP0` under pending ML-DSA,
and, only if SLH changes, signs `signet_slh_message` with context
`SIGNET/SLHBLOCK/EXP0` under pending SLH, then verifies each against pending.
These are the same M2/M4-B message functions used by the producer. Each covers
the challenge hash, version, parent, its canonical coinbase Merkle root and
time. Without the in-force SLH secret, the unchanged SLH output holds a full
zero-signature placeholder, which M2 covers. Without the challenge key it
uses a conservative 79-byte classical solution placeholder for weight only;
both PQ messages strip that solution. It trims overweight candidates with
fee subtraction and signs again. It does not precheck, grind, submit or write
state. Its M2 message therefore differs from the live producer's whenever
the in-force SLH signature, queue, approval or template differs; it proves
pending-key readiness, not the validity of a complete live block. No current
SLH verification is possible in this pod. A rotation retaining the in-force
ML-DSA key cannot trial-sign M2 without that prohibited key; this release's
rehearsal rotates ML-DSA.

Before the roll, run `producer/test_m5k_producer.py --builddir <M5-build>
--srcdir <M5-source>` on Linux. Its `--unit --srcdir <M5-source>` checks need
no node. Run `producer/test_m4b_producer.py` as the compatibility regression.
The signed whole-block weight check preserves a planned key change, drops
template transactions from the end, subtracts each fee, and rebuilds and
signs again before grinding. Inspect the trim and alert logs during the full
template and producer boundary tests.

## The wallet `70-soak.yaml` needs

`ark0-soak` is the only manifest here with a prerequisite that is not a
manifest: a descriptor wallet named `ark0soak` on node B, with private keys,
holding a ranged two leaf `tmr()` descriptor. Without it every run fails with
`no ranged tmr() descriptor in wallet ark0soak` and says so in `soak.log`.

Build it inside the pod, so the key never leaves it. The wallet's own master
key is enough, and `listdescriptors true` is the only place it is handled:

```sh
CLI="bitcoin-cli -conf=/config/nodeb.conf -datadir=/data"
$CLI -named createwallet wallet_name=ark0soak descriptors=true
W="$CLI -rpcwallet=ark0soak"
XPRV=$($W listdescriptors true | grep -o 'tprv[1-9A-HJ-NP-Za-km-z]*' | head -1)
BODY="tmr({pk($XPRV/0/*),pk($XPRV/1/*)})"
CS=$($CLI getdescriptorinfo "$BODY" | sed -n 's/.*"checksum": "\(.*\)".*/\1/p')
$W importdescriptors "[{\"desc\":\"$BODY#$CS\",\"timestamp\":\"now\",\"range\":[0,4]}]"
```

The import warns `Unknown output type, cannot set descriptor to active` if it
is asked to be active, and that is correct: `tmr()` has no output type, so the
wallet never hands out P2MR addresses and the descriptor stays inactive. It is
still spendable, and the wallet tops its range up to 1001 by itself. The recipe
is the one in `test/functional/wallet_p2mr.py` on the `p2mr-m05` branch, which
is also where the rest of what M0.5 promises is pinned down.

Nothing about that wallet is written down here, because the job reads the
descriptor back out of it with `listdescriptors` at run time.

## Alerts

After appending `observe.log`, each observe run invokes
`alert.py --ordinary-only`, from the same ConfigMap, to deliver the existing
log alerts and send the heartbeat. Only then does it collect block key state and
invoke `alert.py --blockkeys-only`. A failed block key probe, read or
evaluation cannot hold up the earlier alerts or heartbeat. The Job keeps its
120-second deadline. Both phases use the same delivery state, lock and
webhook; ordinary recoveries say that observation problems cleared.

| Key | Reported when |
|---|---|
| `rpc-A`, `rpc-B` | observe could not read the node, its `uptime` call or its height, in the last two samples |
| `pod-<name>` | a node or the producer was not Running and ready in the last two samples |
| `restart-<name>` | its restart count went up within the last hour |
| `stall` | node A's height has not moved for 30 minutes |
| `split` | the two nodes were on different tips in the last two samples |
| `tips` | node A lists more chain tips than an hour earlier: a fork or a rejected block |
| `soak` | the last line of `soak.log` is a failure, `dims FAIL` included |
| `soak-stale` | `soak.log` has had no line for ten hours; the job runs every six and may take 3 h 20 min. A missing or empty `soak.log` counts once `observe.log` goes back further than that: the soak job derives its address index from the lines in `soak.log`, so the file is never rotated, and missing or empty means a new volume or a lost log |
| `observe` | the newest observe line is more than 20 minutes old |

A problem is posted when it appears, again every six hours while any lasts,
and once more when the last one clears; `/observe/alert-state.json` holds what
was last delivered, and nothing that was not delivered is recorded. The new
state is written beside it before each post and put in place only after the
post went through; if even that cannot be written, the post still goes out
and says that it may repeat every ten minutes, rather than repeating without
a word or not going out at all. Delivery is therefore at least once: a run
that dies between a post and its record, or cannot rename the record into
place, can repeat that post. Runs take a lock on `/observe/alert.lock`, so a
Job made by hand from the CronJob waits for a scheduled run instead of
interleaving with it. On a volume that cannot be written the lock is taken
through a read-only handle. A run that cannot take the lock at all keeps no
state: it posts, with the warning that the post may repeat, and records
nothing. If the evaluation itself fails, for instance because a log cannot be
read, a line naming the error is posted instead. The two-sample rules ride out a single bad sample, such as a
pod restarting during planned maintenance. A post that fails is retried by
the next run, and a failure of `alert.py` never fails the observe run, whose
retry would append a second line for the same ten minutes.

Replayed against the observe log of 2026-09-21, when a reboot left both jobs
failing for 36 hours with nobody told, these rules report the three restarts
from the first run after the host came back, and `rpc-A` and `rpc-B` from the
second, ten minutes later. The replay reads the log as it was written. Three
records of that period, all on 2026-09-22, were split in two by the tip-count
bug this change fixes in `observe.sh`; they are skipped, and the records around
them carry the same readings.

### Block key observations and the plan

Each run also calls `getblockkeyinfo` on A and B with the probe's existing
RPC credentials, without `verbose`, and appends one JSON line to
`/observe/blockkeys.log` on the observation volume. Before an append would
exceed 2 MiB, the collector replaces `blockkeys.log.1` with the current file
and starts a new current file. Each file is at most 2 MiB, including when an
older observer left an oversized log: only its last complete lines within
2 MiB are retained. A single sample larger than that limit fails collection.
`alert.py` reads only these two files, at most 4 MiB per run, even for a
rebuild; older rotated files are not read. Rotation never deletes the
independent evidence ledger. `observe.log` keeps its
17 fields in their original order. A block key line has `sequence` (a positive
run number), `utc` (the run's UTC start, `YYYY-MM-DDTHH:MM:SSZ`), `A` and `B`.
`observe.sh` reserves each number in `/observe/blockkey-sequence` before
probing: write a sibling file, flush and fsync it, atomically replace the
counter, then fsync the volume directory. A separate
`/observe/blockkey-sequence.lock` serializes reservation, RPC collection and
the fsynced log append, including manual Jobs. A failed run can leave a gap;
it never reuses a number. The counter is initialized only on a volume with
no current or previous block key log, evidence ledger or evidence-reset marker.
That true first start initializes an empty evidence ledger before probing.
A crash after reserving its first number but before ledger initialization
is evidence loss on the next run, not another silent initialization.
A missing, unreadable or malformed counter on an existing volume fails
collection; restore it
from a trusted counter backup before resuming, never reset it to zero.
Each node holds either
`{"result": <getblockkeyinfo object>}` or
`{"error": {"code": <RPC code or null>, "kind": "rpc|client|invalid-result"}}`;
a failed client call also records `exit_status`. RPC stdout and stderr are
captured in memory; only redacted errors are saved, and no public keys are
requested. Only error code `-32601` means the RPC is absent. Other errors,
including rules not enabled on the network, count as failures.
When both nodes report `-32601`, there are no new RPC/plan alerts or notices,
even with a malformed plan; the existing observation alerts still work.
This is fully silent only after a true first start with no counter yet, or
with healthy retained evidence. An existing counter with missing or unreadable
evidence always raises the evidence alert, even with both RPCs absent.
An already observed unplanned change continues to alert if the RPC disappears.

The shell passes the collector's exit status, run number and UTC start to
`alert.py` as `--blockkey-status`, `--blockkey-sequence` and `--blockkey-run`.
Only a zero exit status, a newest readable sample with that exact sequence
and UTC, a sequence newer than the evidence checkpoint, and an age of no more
than 20 minutes (allowing five minutes of clock skew into the future) confirm
this run's collection. Missing status, a failed append, an unreadable log or
a stale/mismatched sample raises `blockkey-collection`; older samples are
never treated as this run's current state. Existing observation alerts
continue to run. A failed collection also breaks consecutive-sample rules,
including after a Job restart.

Samples are ordered by sequence, never by UTC. The collector's locked append
order must have strictly increasing positive sequence numbers within the
trusted counter snapshot read for that evaluation. Duplicates, regressions,
numbers above that counter, malformed JSON or invalid timestamps raise
`blockkey-data`. An out-of-range line is only a gap: it never advances the
previous sequence or any evidence checkpoint. Normal samples after one huge
corrupted sequence are still processed. An unreadable or invalid counter
cannot confirm collection. Each bad line is skipped; a missing sequence
number also breaks consecutive-sample rules. Later valid samples and the existing RPC, pod,
stall and soak alerts are still evaluated. Collection and data faults are
reported regardless of rollout state.

When `last_change` is present, the probe also reads its block header and that
header's parent with `getblockheader`. The hashes pin both reads to the same
branch. The node envelope then includes
`"decided_intent": {"hash": <parent hash>, "height": <E minus 1>, "value": <boolean>}`,
or `intent_error` in the same format as `error`. This recovers the actual
intent bit if the ten-minute schedule skipped E minus 1. A header failure
does not discard the primary RPC result; it is reported after two failed
samples, with the other RPC failures. No new ServiceAccount permissions are
needed.

For a pending change, the probe also records
`"anchor_block": {"hash": <creation block hash>, "height": <created_height>}`
using `getblockhash` in the same run. It verifies the sampled tip's block hash
again after the extra reads, so a branch change during collection discards
the extra evidence. For retained entries whose anchor differs from the node's
current anchor, it checks one creation block per node per run by hash with
`getblockheader`, cycling through candidates. Only `confirmations: -1` is
published as `orphaned_block` with that hash and height. A failed lookup
preserves the primary RPC result and records a redacted `branch_error`;
consecutive intent or branch lookup failures use `blockkey-rpc`. Extra RPCs
keep the five-second client timeout and a fixed call count.

The operator keeps a plan JSON file in the internal Git server. Update,
review and apply it **before the cold-key ceremony signs a change**. It is an
independent expectation, never generated by approving a pending RPC result.
Its format is version 1, with exactly these fields (replace the three
placeholders with the actual digests):

```json
{
  "version": 1,
  "changes": [
    {
      "effective_height": 80000,
      "record_sha256": "<sha256-of-record-payload>",
      "mldsa44_sha256": "<sha256-of-new-mldsa44-public-key>",
      "slhdsa128s_sha256": "<sha256-of-new-slhdsa128s-public-key>"
    }
  ]
}
```

`effective_height` is E, a JSON integer from 1 through 2147483647. Each digest
is exactly 64 lower-case hexadecimal digits. `record_sha256` is
`SHA256(payload)`, matching `pending.record_sha256`: hash the 2743-byte PQR1
payload, excluding `OP_PUSHDATA2`, its length and the final `OP_RETURN`.
The other two digests match `pending.mldsa44.keys[0].sha256` and
`pending.slhdsa128s.keys[0].sha256`; both algorithms must be 1-of-1. All four
values must match one entry. Empty `changes` is valid and approves nothing.
Missing or extra fields, wrong types (booleans and floats are not integers),
unknown versions, malformed hashes, duplicate JSON keys, non-finite numbers
and repeated record hashes reject the whole file. A rejected plan alerts in
its own right and approves no pending change. Every exception while reading
or parsing the plan, including a deeply nested JSON document exceeding the
parser's recursion limit, is isolated as `blockkey-plan`; ordinary alerts,
other block key checks and the heartbeat continue. With both RPCs absent,
the plan is not read and creates no alert.

Apply the reviewed file as the single `plan.json` key in the optional
`ark0-blockkey-plan` ConfigMap:

```bash
kubectl -n ark0 create configmap ark0-blockkey-plan \
  --from-file=plan.json=/path/to/reviewed-plan.json --dry-run=client -o yaml \
  | kubectl apply -f -
```

The CronJob mounts it read-only at `/blockkey-plan/plan.json`; the next Job
reads it. An absent ConfigMap or missing key approves nothing. This plan does
not grant the producer landing approval: maintain its separate persistent
allowlist as described under M5-K as well. Keep completed entries for the
observation history and its completion notices.

| Alert or notice | Severity | When; operator action | Cooldown |
|---|---|---|---|
| `blockkey-collection` | Error | This run has no confirmed fresh block key sample; check the observation volume, append permissions and collector before trusting block key monitoring | 6 hours |
| `blockkey-data` | Error | Either retained block key log contains malformed lines or invalid sequences, including one above the trusted counter; inspect storage and repair the log without discarding change evidence | 6 hours |
| `blockkey-evidence` | Error | Evidence recovery is incomplete after ledger loss; preserve both logs, repair storage and restore trusted evidence or explicitly reset it as below. Commit failures also alert | Every run while recovery is incomplete; otherwise 6 hours for commit failures |
| `blockkey-plan` | Error | The mounted plan is unreadable or malformed; fix it to the format above and reapply the ConfigMap | 6 hours |
| `blockkey-unplanned-A/B` | Critical | Unresolved pending evidence on that node; verify the cold key and ceremony record and withhold intent approval | Every run until a qualifying current sample proves removal or full plan approval, including a different current anchor plus an orphaned creation block at any tip height; never marked resolved during incomplete recovery |
| Planned pending appeared | Notice | One matching change appears; verify E, the record hash and both fingerprints against the ceremony and producer allowlist | Once per record and anchor, shared by A and B |
| Planned intent decided | Notice | `pending.intent` becomes true or false, or the header lookup recovers it; true means check readiness before E, false means the change will lapse and must be rescheduled if still wanted | Once per intent block and decision per record and anchor |
| Planned landed or lapsed | Notice | `last_change` decides a previously identified planned record; confirm the keys in force after landing, or investigate and reschedule a lapse | Once per result block per record and anchor |
| `blockkey-anchor-A/B` | Critical | `anchor.state` is not `unspent` at `tip_height >= height` (H5); inspect the current UTXO anchor and migration before resuming production | 6 hours |
| `blockkey-anchor-before-H5-A/B` | Warning | The initial anchor is missing before H5; establish and verify A0 before activation | 24 hours |
| `blockkey-migration-A/B` | Warning | `migration.validated` has stayed false for over 2 hours; inspect rebuild/IBD progress and do not treat the node as certified | 6 hours |
| `blockkey-blocked-A/B` | Warning | Two consecutive samples wait on the same `blocked_on_intent.hash`; inspect peers and fetch the missing intent before dependent blocks | 6 hours |
| `blockkey-disagreement` | Critical | A and B report different anchors or pending state at the same full tip hash and height; compare builds, configuration and chainstate before approving a change | 6 hours |
| `blockkey-roll` | Warning | The RPC is present on only one node for over 2 hours; finish or roll back the rollout | 6 hours |
| `blockkey-rpc-A/B` | Warning | Non-`-32601` RPC errors, malformed results or intent/branch lookup failures in two consecutive samples; check RPC connectivity, credentials and block availability | 6 hours |

Block key cooldowns are per alert; other notifications do not shorten the
24-hour pre-H5 warning. Recovery is posted once. Lifecycle delivery and
cooldowns use the existing `/observe/alert-state.json`, lock and webhook,
with the same at-least-once behavior. Failed or unconfigured posts acknowledge
no delivery and are retried. A changed intent decision or result block after
a reorg gets a new notice.

Unplanned-change evidence lives separately in
`/observe/blockkey-evidence.json`, not in the delivery state. Its version 1
format has `sequence` (the last processed run, including when no entry
remains) and `entries`. Each entry is keyed by
`<record_sha256>:<anchor-outpoint>` and stores the record hash, anchor, E and
a `samples` map for the nodes that observed it. Each node's sample keeps its
sequence, UTC for display, and full tip height and hash. When collected in
that run, it also stores `created_height` and `created_block` for the entry's
anchor. The sample at the highest observed tip is retained, so a lower
reobservation cannot lower the existing tip-based removal requirement.
Older version 1 samples without a creation hash remain valid; they use the
existing clearing rules until creation evidence is available. Different
records and anchors never replace each other's evidence.

Holding `/observe/alert.lock`, evaluation writes the ledger to a sibling
file, flushes and fsyncs it, atomically replaces the ledger, and fsyncs the
volume directory **before** attempting delivery. Evidence therefore survives
a missing or corrupted `alert-state.json`, an absent webhook, a failed post,
Job restarts and log rotation. If committing fails or the lock is unavailable,
the run reports `blockkey-evidence`, retains unresolved evidence and announces
no recovery that it could not save.

For an existing ledger, only a confirmed sample of the current run on the
same node can clear that node's evidence. Its anchor must be unspent,
readable, have a creation height and no error; `migration.validated` must be
true. It must then satisfy one of these conditions:

- No pending change, with a tip above the evidence tip or a different block
  at that same height.
- A different current anchor, with the entry's recorded creation block
  confirmed off the active chain by `getblockheader` (`confirmations: -1`)
  in this run. The hash and creation height must match the same node's
  evidence. This works at a lower tip and requires no tip-height threshold.
- The same record at the same anchor still pending, with E, record hash and
  both 1-of-1 public-key fingerprints matching the current plan field by
  field. This approval has **no tip-height condition**.

A plan edit alone, replayed history, another node, a missing RPC, an
unreadable anchor or a rebuild never clears a surviving ledger entry.
`pending: null` at the identical tip is not proof. A lower reorganization
without matching current orphan proof retains the entry. Historical orphan
status cannot clear a surviving ledger; the branch-removal check must be
from this run.
The sequence checkpoint prevents old log lines from reviving cleared
evidence after a clock rollback.

If the counter exists and the ledger is missing, unreadable or invalid,
evaluation durably stores `"recovery_incomplete": true` in the rebuilt ledger,
using the same fsynced atomic commit. An empty rebuild is not healthy evidence.
`blockkey-evidence` repeats **every run**, even when both RPCs are absent,
the retained logs are empty or unreadable, or delivery state is lost.
Previously delivered unplanned alarms remain firing, with an evidence-unavailable
message if their details cannot be reconstructed; none is marked resolved
while recovery is incomplete. Successful subsequent collections, a plan edit
and an apparently complete replay do not acknowledge the loss.

Reconstruction reads only `blockkeys.log.1` then `blockkeys.log`, in sequence
order. Historical pending changes are evidence again regardless of today's
plan. The existing higher-tip/same-height removal rules still apply during
replay; historical approval is never inferred from today's plan. Bounded logs
may not cover lost evidence, and a fresh sample cannot prove that absent
history never contained an unresolved change. Recovery stays incomplete until
the operator restores a trusted ledger without the incomplete flag, or
explicitly resets the evidence. Preserve the counter, ledger and both logs
together.

For recovery, stop scheduled and manual observe Jobs and wait for them to
finish before accessing the mounted observation volume. Prefer restoring
`/observe/blockkey-evidence.json` from a trusted backup whose checkpoint does
not exceed `/observe/blockkey-sequence`. Do not remove the incomplete flag
as an acknowledgement of lost history.

If the evidence cannot be restored, investigate and explicitly acknowledge
discarding all earlier unplanned-change evidence. With Jobs still stopped
and the volume mounted at `/observe`, create a reset marker containing the
**current counter's JSON integer**:

```sh
cp /observe/blockkey-sequence /observe/blockkey-evidence-reset
sync
```

Resume the observer. Before reserving its next sequence, the collector takes
the alert lock, requires the marker to equal the current counter, atomically
writes an empty ledger at that checkpoint, and removes the marker. A stale,
malformed or non-integer marker fails collection without resetting anything;
recheck the counter before replacing it. The counter itself is never reset.
Any unplanned change still visible in the next fresh sample alerts again.
A reset explicitly permits prior alarms to resolve.

Routine lifecycle and grace checks use the most recent 1024 parsed samples
from the two bounded logs. Migration and rollout grace periods measure
elapsed UTC duration; sequence alone determines sample order. RPC errors do
not erase elapsed evidence, while validated migration or a completed/reversed
rollout resets its timer. The independent ledger carries unresolved evidence
past log rotation; retained logs alone are not a complete recovery archive.

`last_change` contains no record hash and describes only the current anchor.
A completion notice therefore needs a matching pending record at that same
anchor in the retained log or delivered state. A monitor first started after
the change, or a change and its replacement entirely between samples, cannot
reconstruct that history; inspect the node's change logs in that case. The
header lookup recovers missed intent decisions, not replaced anchor records.

Before rolling this observer, run its fixture suite on Linux (Python 3,
standard library only):

```bash
python3 contrib/k3s/ark0/test_observe_alerts.py
```

It extracts `alert.py` from the manifest's literal block, feeds it temporary
logs, delivery/evidence files and plans, and replaces the webhook and
heartbeat. It also extracts the collector from `observe.sh` to check durable
counter allocation and fsync ordering. Fixtures cover independent and
combined file loss, unreadable storage, clock rollback followed by restart
and RPC failure, plans added after an alert, deep plan nesting, persistent
incomplete recovery and sequence-named resets, lower-tip removal with current
orphan proof, a huge sequence followed by normal samples, two-file rotation
and oversized legacy logs, and ordinary delivery/heartbeat before new work.
It does not contact nodes, Slack or Kubernetes.

The webhook is optional; without it `alert.py` prints what it would have sent
and records no delivery, so the first run after the Secret appears posts
whatever is still wrong. The independent evidence ledger is still committed. A value that is not an `https://` URL is refused without being
printed; no path prints the URL.
It posts one JSON body, `{"text": ...}`, which a Slack incoming webhook takes
as it is. The URL is a credential, so it lives in a Secret created by hand,
from a file rather than the command line:

```bash
kubectl -n ark0 create secret generic ark0-alert --from-file=webhook-url=<file holding the URL>
```

Check the channel once with a Job made from the CronJob that runs
`alert.py --test` instead of the probe, which posts one line:

```bash
kubectl -n ark0 create job alert-test --from=cronjob/ark0-observe --dry-run=client -o json \
  | python3 -c 'import json, sys; j = json.load(sys.stdin); c = j["spec"]["template"]["spec"]["containers"][0]; c["command"] = ["python3", "/script/alert.py", "--test"]; print(json.dumps(j))' \
  | kubectl apply -f -
```

What this cannot report is its own absence: with the host or the cluster
down, or the observe CronJob not running at all, nothing runs `alert.py`.
That takes a monitor outside the cluster. After ordinary alert delivery,
including an ordinary evaluation failure, the run fetches the URL in the Secret's
`heartbeat-url` key, and a heartbeat service alerts when the fetches stop. On
this cluster that is a check on healthchecks.io which expects a fetch every
ten minutes and allows 30 minutes' grace, so a stop is reported about 40
minutes after the last fetch that arrived, through a Slack webhook of its
own. The heartbeat
says only that the ordinary alert phase reached its end, not that block key
collection or evaluation succeeded; that the webhook works is what
`alert.py --test` checks. The key is optional like the Secret, and a Secret
without it leaves the job as it was. Its URL is a credential too: it is
fetched with a plain GET and never printed, and a failed fetch is logged by
its error class and HTTP status only and made again by the next run. Each
network step of the fetch may take ten seconds. It runs before block key
work; a fetch slow enough to meet the Job's two-minute deadline marks that Job
failed after ordinary alert delivery. A Job
past its deadline is not retried, so no line is written twice. To add the key
to the Secret created above, from a file:

```bash
kubectl -n ark0 patch secret ark0-alert --type merge --patch-file <file holding {"stringData": {"heartbeat-url": "<URL>"}}>
```

Work that stops the observe CronJob on purpose should pause the heartbeat
check first, or the check reports it.

## Network isolation, and whether your cluster enforces it

`15-networkpolicy.yaml` closes ingress to the namespace by default and re-opens
only each node's P2P and RPC ports, to pods in this namespace. Without it the
namespace is a naming boundary and not a network one: Kubernetes allows all
pod-to-pod traffic across all namespaces by default, and a headless Service
publishes the pod addresses directly.

The API server accepts a NetworkPolicy whether or not anything implements it,
so applying the file proves nothing. It has to be measured, and one failed
connection does not measure it. A `kubectl exec` that could not start, an image
without `bash`, a `/dev/tcp` the shell was built without, a node that is not
listening on the port yet: each of those exits non-zero and says nothing at all
about the policy. So the denied connection is only worth reading once two
things have been established from the same run, and even then it shows that
something filtered the path rather than that this file did.

```bash
PROBE_NS=<a namespace that is not ark0>
PROBE_POD=<a pod in it, from an image with bash>
IP=$(kubectl -n ark0 get pod nodea-0 -o jsonpath='{.status.podIP}')
K="kubectl -n $PROBE_NS exec $PROBE_POD -- timeout 5"

# 1. Control: can this pod open a TCP connection at all, with this tooling?
#    Aim it outside ark0, where no policy here has an opinion. Any listener
#    will do; the cluster DNS Service is one that is always there.
DNS=$(kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')
$K bash -c "echo > /dev/tcp/$DNS/53"; echo "control: $?"

# 2. Control: is anything accepting connections on the port under test? Ask
#    from inside ark0, which is what the policy's allow rule is for.
kubectl -n ark0 exec nodeb-0 -- timeout 5 bash -c "echo > /dev/tcp/$IP/38432"
echo "listener: $?"

# 3. The measurement.
$K bash -c "echo > /dev/tcp/$IP/38432"; echo "probe: $?"
```

Read the three together:

| control | listener | probe | what it means |
|---|---|---|---|
| 0 | 0 | 124 | **consistent with filtering; enforcement unconfirmed.** The pod can connect, the port accepts connections from inside the namespace, and from outside the packets go nowhere until `timeout` gives up. Something is dropping them. These three readings cannot say it was this file. |
| 0 | 0 | 0 | **not enforced.** The connection went through, so nothing filtered that path. This is the one reading the probe settles by itself. |
| 0 | 0 | 1 | **consistent with filtering; enforcement unconfirmed.** `bash` was refused rather than left hanging. A plugin that drops denied packets gives the first row instead; kube-router rejects them with an ICMP port-unreachable, so on a kube-router cluster, which is what k3s runs by default, this is the reading enforcement gives. Like the first row, it needs the CNI's own rules to confirm. |
| non-zero | any | any | **inconclusive.** The probe pod cannot make connections, or has no `bash`, or no `/dev/tcp`. 126 and 127 are that last case. Nothing was tested. |
| 0 | non-zero | any | **inconclusive.** Nothing is listening on that port, so the probe had nothing to be blocked from. Check the node is up first. |

**The first row is not a pass, and the reason is worth being exact about.** The
two controls establish that the probe pod can open connections and that the
listener accepts them. Neither ties the timeout to `15-networkpolicy.yaml`. A
probe pod under an egress policy of its own, one that permits DNS and denies
this namespace, passes the first control and produces the same timeout with
Ark-0's ingress policy absent entirely. Node B's success in the second control
would also be unchanged by that absence, because a default-allow cluster lets
it through anyway. Any of a host firewall, another namespace's policy, a
service mesh or a CNI default can produce this reading.

So the timeout is the beginning of the case and not the end of it. Declaring
enforcement needs the rules the CNI actually installed, naming these policies,
read out of the CNI rather than inferred from a connection that failed. What
that means depends on the plugin: for kube-router, the policy chains and ipsets
it programs on the node, visible in `iptables-save` and `ipset list`; for
Calico or Cilium, that plugin's own policy dump for the pod. If this cluster's
policies are absent from that output, the timeout came from something else.

An image without `/dev/tcp` can use `nc` instead, keeping each place aimed
where it was: `nc -z -w 5 "$DNS" 53` for the first control, and
`nc -z -w 5 "$IP" 38432` for the second and the third. Aiming the first
control at the port under test would make it a second copy of the denied
probe and leave nothing controlled. One reading changes: `nc` exits 1 for a
timeout as well as for a refusal, so the first and third data rows collapse
into `0/0/1`, and under `nc` that combination is inconclusive rather than
consistent with filtering. `nc` cannot tell you which of the two happened.

On the cluster this network runs on, the policy was decoration until the
host was rebooted on 2026-09-21 and has been in force since, and both
conclusions rest on the CNI's own rules rather than on a probe. Before the
reboot kube-router's policy controller could not program its ipsets there,
so no policy chain and no ipset existed for these policies and every
pod-to-pod path was open; the diagnostic is in `../ARK0-MIGRATION.md`.
Since the reboot the `ip_set`, `ip_set_hash_ip` and `xt_set` modules are
loaded, and `iptables -S` on the node shows `KUBE-NWPLCY-*` chains naming
`ark0-nodea-ingress` and `ark0-nodeb-ingress`, matching on `KUBE-SRC-*` and
`KUBE-DST-*` sets, and one for `ark0-default-deny-ingress`. The probe above,
run from a pod in another namespace against node A's RPC port, reads
`0/0/1`. The observe job, whose pod is new every ten minutes, read heights
and peer counts from both nodes on every run until the host went down and
from neither on any run after it came back (its later `uptime` fields
read `ok`, the pod having been admitted by then), which puts the change
at the reboot. Nothing in
the manifests changed between the two readings. Whether this file is in
force is a property of the node, not of the file, and it has to be re-read
after any host change.

Enforcement has one consequence for pods in this namespace. kube-router adds
a pod's address to the source sets after the pod starts, and until it has,
the nodes refuse that pod (kube-router rejects rather than drops, which is
also why the probe above reads `0/0/1` here and not `0/0/124`). In the one
measurement taken, from a fresh pod, the first connections failed and the
first success came 1.8 s after start. A long-running pod never
notices; a CronJob pod whose script talks to a node in its first second does,
and that is how it was found, as `ERR` in every observe line and a failed
soak run after the reboot. `60-observe.yaml` and `70-soak.yaml` therefore
wait once, bounded, for each node to answer before they read anything.

## Running as a normal user, and the one cluster that cannot

Every workload here runs as uid 10000, the uid the images create and declare,
with `runAsNonRoot`, an `fsGroup` that gives that uid the data volume and the
mounted Secret, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation:
false` and every capability dropped. The Secret mounts are `0440` rather
than `0400`, because a Secret volume belongs to root and the pod's `fsGroup`,
so `0400` is readable only by root and an unprivileged pod reads it by group.

The cluster this network actually runs on cannot do that. Its nodes carry an
eBPF program attached to the root cgroup at `cgroup_inet_sock_create` which
denies `socket(AF_INET)` to uid 10000, so every one of these pods fails at
socket creation, before any address is involved. That belongs to that cluster
rather than to these manifests, so it is a separate overlay:

```bash
kubectl apply -k contrib/k3s/overlays/root-sockets
```

`../overlays/root-sockets/README.md` explains the restriction, shows how to
tell it apart from a port permission problem, and gives the check for deciding
whether any given cluster needs it. Use the base everywhere else.

## Checking the manifests without applying them

`kustomization.yaml` gathers the manifests so every variant can be validated in
one command. Against a cluster where the `ark0` namespace already exists:

```bash
kubectl apply --dry-run=server -k contrib/k3s/ark0
kubectl apply --dry-run=server -k contrib/k3s/overlays/root-sockets
kubectl apply --dry-run=server -k contrib/k3s/overlays/root-sockets-maintenance
```

The third is the one to use for every apply while nodes or configuration are
being changed. It is `root-sockets` with the block producer declared at zero
replicas, because an ordinary apply restores `replicas: 1` and restarts a
producer that was deliberately stopped. `../ARK0-MIGRATION.md` has the
sequence.

Before the namespace exists, a server-side dry run has nothing to validate
against, so use `kubectl apply --dry-run=client -f contrib/k3s/ark0/`.

`kustomization.yaml` is for validation and for giving the overlay something to
patch. It is not a bring-up procedure: applying it in one go skips loading the
chain into the volumes, and `25-seed-pod.yaml` is deliberately not in it.
