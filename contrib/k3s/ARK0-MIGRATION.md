# Moving the Ark-0 experimental signet into the cluster

A plan, not a script. Nothing in this document has been executed. It is written
to be followed top to bottom by someone with shell access to the node and
`kubectl`, and every step says what to check before moving on.

**Do not start while the network is under an observation freeze.** The
migration stops both nodes and the block producer, which breaks the 90 second
block cadence the observation depends on.

**This was executed on 2026-09-16.** What actually happened, the values it
was checked against, and where it departed from this plan are in the last
section. Read that before treating anything above as still pending.

## What exists today

Three systemd units on the host, all running as the operating account rather
than as root. `$HOME` below is that account's home directory.

| Unit | What it runs |
|---|---|
| `ark0-nodeA` | `bitcoind -datadir=$HOME/.ark0/nodeA`, the block producing node |
| `ark0-nodeB` | `bitcoind -datadir=$HOME/.ark0/nodeB`, the verifying node |
| `ark0-miner` | `$HOME/.ark0/demo/miner_loop.sh`, one block every `ARK0_BLOCK_INTERVAL=90` seconds |

The binaries come from `$HOME/bitcoin-p2mr/build/bin`. Both nodes are on
the same custom signet, sharing
`signetchallenge=5121026fc5d8e79a9fbc8bc3dea07d82641d16717ce0b000c13c512d8e8c1788c6e5da51ae`,
with `txindex=1` and `debug=validation`.

| | node A | node B |
|---|---|---|
| P2P | `127.0.0.1:38433` | `127.0.0.1:38443` |
| RPC | `127.0.0.1:38432` | `127.0.0.1:38442` |
| peering | `addnode=127.0.0.1:38443` | `connect=127.0.0.1:38433` |
| data | `~/.ark0/nodeA/signet`, ~20 MB | `~/.ark0/nodeB/signet`, ~19 MB |

RPC uses cookie authentication: neither `bitcoin.conf` sets `rpcuser` or
`rpcauth`, so `bitcoin-cli` reads `<datadir>/signet/.cookie`.

The block producer is `~/.ark0/demo/ark0.py mine 1 --quiet` in a loop. It
drives node A through `bitcoin-cli -datadir=<nodeA> -signet -rpcwallet=ark0`,
loads `contrib/signet/miner` and `test_framework` out of the source tree, and
signs the signet solution with the `ark0` wallet in
`~/.ark0/nodeA/signet/wallets/ark0`. The signer key also exists on its own at
`~/.ark0/signer.wif`.

## What it becomes

Namespace `ark0`, nothing exposed outside the cluster.

The manifests are in `ark0/`, numbered in the order they are applied. That
directory's README says what each one is and what has to be filled in.

| Object | File | Purpose |
|---|---|---|
| `Namespace/ark0` | `00-namespace.yaml` | holds everything below |
| `ConfigMap/ark0-conf` | `10-configmap.yaml` | `nodea.conf`, `nodeb.conf`, `reward_address.txt` |
| `NetworkPolicy` x3 | `15-networkpolicy.yaml` | default-deny ingress, then each node's P2P and RPC ports re-opened to this namespace; see the caveat above |
| `PersistentVolumeClaim` x2 | `20-pvcs.yaml` | `data-nodea-0` and `data-nodeb-0`, created ahead of the StatefulSets so they can be loaded with the existing chain |
| `Pod/ark0-seed` | `25-seed-pod.yaml` | mounts both volumes so the chain can be copied in and, on a rollback, back out |
| `Service` x2 | `30-services.yaml` | headless `ark0-nodea` and `ark0-nodeb`, P2P 38433/38443 and RPC 38432/38442 |
| `StatefulSet/nodea` | `40-statefulset-nodea.yaml` | one replica, the `p2mr-node-m0` image, `/data` from a `volumeClaimTemplate` named `data` |
| `StatefulSet/nodeb` | `41-statefulset-nodeb.yaml` | the same with node B's configuration and ports, and the `p2mr-node-m05` image |
| `Deployment/ark0-miner` | `50-miner.yaml` | one replica, the `p2mr-miner` image, the loop against `ark0-nodea` |
| `Secret/ark0-rpc` | by hand | `rpcauth` for the nodes, `rpccredentials.conf` for the producer |
| `Secret/ark0-signer` | by hand | `signer.wif` |
| `Secret/ark0-pq-signer` | by hand, since M2 | `seed`, the ML-DSA-44 block key the producer signs with (`ark0/README.md`, "The Secrets") |
| `CronJob/ark0-observe` + its volume | `60-observe.yaml` | the ten minute probe that replaces the host crontab line |
| `CronJob/ark0-soak` | `70-soak.yaml` | the six hourly M0.5 wallet round trip, writing to the observation volume |

Three images, not two, and the two node builds are not interchangeable:

| Name in the manifests | Built from | Used by |
|---|---|---|
| `p2mr-node-m0` | the ten consensus patches and the retarget spacing patch | node A, the block producer's chain |
| `p2mr-node-m05` | those plus the twenty-four M0.5 wallet patches | node B, the verifying node |
| `p2mr-miner` | the built tree's CLI and the producer scripts | the producer, the probe, the soak job |

Those are names without tags. The tag each one runs is in one place,
the `images:` block of `ark0/kustomization.yaml`, and it is always an
immutable tag such as `p2mr-node:v31.1-p2mr-m05-spacing-<head12>`, where the
suffix is the first twelve hex digits of the commit the build's
`PROVENANCE.txt` records. `build-image.sh` writes such a tag once and never
moves it, so a tag names one build for good and what a workload runs is a fact
about that file. The consequence for these commands is that the workload files
are applied through kustomize; a `kubectl apply -f` on one of them alone asks
for an image with no tag and gets `p2mr-node-m0:latest`, which does not exist.
`README.md` in this directory carries the rule; rolling and rolling back are
below under [Maintenance](#maintenance-every-apply-is-a-producer-start).

The three tags committed in that block are this network's: the two nodes'
from 2026-09-22, the producer's from 2026-09-23.
They are not defaults: a bootstrap elsewhere replaces them with the references
its own builds print, in step 2 below, before step 5 starts anything.

Two things change out of necessity, and nothing else:

- **Addresses.** `bind` and `rpcbind` move from `127.0.0.1` to `0.0.0.0`,
  because a pod's loopback is not reachable from another pod. The ports stay
  the same. What that costs is stated below; it is the one real reduction in
  isolation this migration makes.
- **RPC authentication.** The cookie file lives inside node A's data directory,
  which the producer pod does not have. The nodes get an `rpcauth` line and the
  producer a credentials file, both from the `ark0-rpc` Secret. The
  alternative, mounting node A's volume into the producer read-only just to
  read its cookie, works on a single node but ties the two pods to one
  another's storage; credentials are the plainer answer. Each node still writes
  its own cookie, which is what its start-up probe authenticates with.

### What the namespace does and does not isolate

An earlier version of this document said isolation came from the namespace and
from there being no Service other than ClusterIP. That was wrong, and it is
worth being exact about why, because the mistake is easy to repeat.

Headless Services and the absence of a NodePort do keep these ports off the
node's own network: nothing outside the cluster can reach them. They do nothing
about the cluster's internal pod network. Kubernetes permits all pod-to-pod
traffic by default, in every direction, across every namespace, and a headless
Service makes the pod addresses easier to find rather than harder. A namespace
is a naming and authorisation boundary; on its own it is not a network
boundary.

Measured on this cluster on 2026-09-16, before any policy existed: a pod in the
unrelated `p2mr-build` namespace opened TCP connections to node A's RPC port
`38432`, node A's P2P port `38433` and node B's RPC port `38442`. RPC
authentication still applied, so nothing was read without credentials, but the
listeners were reachable.

`ark0/15-networkpolicy.yaml` is the fix: default-deny ingress for the whole
namespace, plus two rules re-opening each node's P2P and RPC ports to pods in
this namespace only. Egress is left open, and the file says why.

**On this cluster it does not take effect, and nothing here should be read as
if it does.** k3s runs kube-router's NetworkPolicy controller, and applying
these three policies made it fail every sync:

```
network_policy_controller.go:302] Aborting sync. Failed to sync network policy
chains: failed to perform ipset restore: ipset v7.16: Error in line 1: Kernel
error received: set type not supported
```

The `ip_set_hash_*` modules are present under `/lib/modules` but were not
loaded, and the iptables `set` match (`xt_set`) is missing as well, which is
the error that remains after loading them. No policy chain and no ipset was
ever created, and a cross-namespace connection to the RPC port succeeded
exactly as before. The policies were removed again (they were applied again
at 13:20 UTC the same day and stayed in place, unenforced, until the reboot
described below), and these were the first
NetworkPolicy objects this cluster had ever been given, so the breakage is
pre-existing and was merely unobserved.

Making it work is a host change on a shared cluster: loading the ipset modules
and `xt_set` persistently, then confirming no other namespace's traffic is
affected. That is an operator decision, not something this migration should do
on its own. Until it is made, treat the namespace boundary as **not enforced**,
and rely on RPC authentication and on nothing being published outside the
cluster. Anyone adopting these manifests on another cluster gets the policy for
free, and should verify enforcement rather than assume it; the check is in the
header of `ark0/15-networkpolicy.yaml`.

*Update, 2026-09-22.* The host was rebooted on 2026-09-21 (down 00:41 to
04:25 UTC) and came back with `ip_set`, `ip_set_hash_ip` and `xt_set` loaded,
and kube-router has enforced these three policies since; nothing in the
manifests changed. The evidence, the side effect on the observe and soak jobs
(in the one measurement taken, a fresh pod was refused for its first 1.8 s, so
both scripts now wait once for each node) and what it means for reading this
section are in
`ark0/README.md`, "Network isolation, and whether your cluster enforces it".

## Order of work

### 1. Record the state you have to reproduce

With everything still running. Keep the output: it is what step 7 compares
against.

```bash
cd ~
BIN=~/bitcoin-p2mr/build/bin
for n in nodeA nodeB; do
  echo "=== $n"
  $BIN/bitcoin-cli -datadir=$HOME/.ark0/$n -signet getblockcount
  $BIN/bitcoin-cli -datadir=$HOME/.ark0/$n -signet getbestblockhash
  $BIN/bitcoin-cli -datadir=$HOME/.ark0/$n -signet getblockhash 0
  $BIN/bitcoin-cli -datadir=$HOME/.ark0/$n -signet getchaintips
  $BIN/bitcoin-cli -datadir=$HOME/.ark0/$n -signet getdeploymentinfo | grep -A4 p2mr
  $BIN/bitcoin-cli -datadir=$HOME/.ark0/$n -signet getpeerinfo | grep -c '"addr"'
done > ~/ark0-premigration.txt
$BIN/bitcoin-cli -datadir=$HOME/.ark0/nodeA -signet listwallets >> ~/ark0-premigration.txt
$BIN/bitcoin-cli -datadir=$HOME/.ark0/nodeA -signet -rpcwallet=ark0 getwalletinfo >> ~/ark0-premigration.txt
cat ~/ark0-premigration.txt
```

Both nodes must report the same `getbestblockhash` and the same genesis hash,
and exactly one chain tip each with `status: active`. If they do not, stop:
the network has a problem that migrating will only hide.

### 2. Build the three images, in this order

The two node images the manifests name were built and imported on 2026-09-22
and the producer image on 2026-09-23, so on this network the step is a check
rather than work. Both node images carry the retarget spacing patch, because
the chain above height 8063 needs it (`ark0/NETWORK.md`), so the two node
builds below name `spacing` too; the roll that moved the network onto them is
recorded at the end of this file. `contrib/k3s/README.md` covers the
machinery; what follows is the exact sequence that produces the three tags
the manifests name,
because an earlier version of this document was not one. It said
`build-image.sh node` once, which produced `p2mr-node:v31.1-p2mr` -- a tag no
workload asks for -- and never produced the two that they do.

**Order matters.** Both node images are built from the same directory,
`/work/imgctx/node/bin`, which every build Job overwrites when it publishes. An
image has to be built immediately after the Job whose binaries it packages,
before the next Job replaces them.

```bash
export KUBECTL="sudo k3s kubectl"
cd /path/to/bitcoin-p2mr-patches

# Once: the patch series and the builder and node Dockerfiles onto the work
# volume, then the builder, which is built from the one seed.sh just put there.
# That order, not the other one. run-build.sh refuses to start if the builder
# reference it resolves is not in containerd, and says what to run.
contrib/k3s/seed.sh
contrib/k3s/build-image.sh builder

# 1. The ten consensus patches and the retarget spacing patch -> node A's image.
PATCH_SETS="master spacing" \
FUNCTIONAL_TESTS="feature_p2mr.py feature_p2mr_signet.py feature_signet.py \
                  tool_signet_miner.py p2p_segwit.py" \
  contrib/k3s/run-build.sh
contrib/k3s/build-image.sh node            # last two lines: the reference, then its digest

# 2. The ten, the twenty-four M0.5 wallet patches and the spacing patch -> node B's image.
PATCH_SETS="master m05 spacing" FRESH_CLONE=1 RUN_DEFAULT_FUNCTIONAL=1 \
FUNCTIONAL_TESTS="wallet_p2mr.py wallet_p2mr_signet.py wallet_p2mr_multisig.py \
                  wallet_p2mr_timelock.py feature_p2mr.py feature_p2mr_signet.py \
                  p2p_segwit.py" \
  contrib/k3s/run-build.sh
contrib/k3s/build-image.sh node            # a different reference: a different head

# 3. The producer image, from the M0.5 build's CLI and the repository's scripts.
contrib/k3s/stage-miner.sh
contrib/k3s/build-image.sh miner
```

Nothing in those `build-image.sh` lines names a tag, and that is deliberate.
`build.sh` publishes binaries only after every check it was asked for has
passed, and writes `PROVENANCE.txt` beside them recording the patch sets, the
verified series and the commit the source was at; `build-image.sh` requires all
three and derives both halves of the name from them. So the reference is a
consequence of what was compiled and tested rather than of what someone typed,
and labelling an M0.5 build `-m0` -- which would put wallet code on the block
producing node -- is not one keystroke away. A run whose tests failed publishes
nothing, and `build-image.sh` refuses a context whose provenance does not pass,
does not record a verified series, or does not record a head.

#### Record the three references, and pin them

Each `build-image.sh` run prints two lines after a blank one: the reference it
wrote, and that reference's manifest digest. Those are the outputs of this step
and there is nothing else to derive them from afterwards, because a head-suffixed
reference cannot be guessed from the patch set. Write all six values down:

```
p2mr-node:v31.1-p2mr-m0-spacing-<head12>     sha256:...     # from build 1
p2mr-node:v31.1-p2mr-m05-spacing-<head12>    sha256:...     # from build 2
p2mr-miner:v31.1-p2mr-<head12>       sha256:...     # from build 3
```

Then put them in the file the workloads read, before step 5 starts anything:

```bash
( cd contrib/k3s/ark0
  kustomize edit set image p2mr-node-m0=p2mr-node:v31.1-p2mr-m0-spacing-<head12>
  kustomize edit set image p2mr-node-m05=p2mr-node:v31.1-p2mr-m05-spacing-<head12>
  kustomize edit set image p2mr-miner=p2mr-miner:v31.1-p2mr-<head12> )
```

The subshell is there because `kustomize edit` insists on being run beside the
file it edits, and every command before and after this one in these steps is
relative to the repository root. A bare `cd` here leaves the shell two
directories down and the next `kubectl apply -k contrib/k3s/...` cannot find
its path.

Or type the three `newTag` values into the `images:` block of
`kustomization.yaml`, which is all those commands do and needs no extra tool.

**The values committed in that block are not defaults.** They are this
network's, from its migration on 2026-09-16, and they name builds that exist
only in this cluster's containerd. A bootstrap elsewhere that leaves them alone
gets three workloads asking for images nobody has. Replacing them is part of
this step, not an optional tidy afterwards.

#### Verify the digests before applying any workload

Check that containerd holds exactly what was just recorded, and what each image
was built from:

```bash
sudo k3s ctr -n k8s.io images ls | awk '/p2mr-(node|miner)/ {print $1, $3}'
grep -A2 '^  - name:' contrib/k3s/ark0/kustomization.yaml
sudo k3s kubectl -n p2mr-build exec p2mr-shell -- cat /work/imgctx/node/PROVENANCE.txt
```

Every reference in the `images:` block must appear in the first listing with
the digest recorded above. After the workloads are running, what they actually
pulled is visible per pod, and must match:

```bash
for p in nodea-0 nodeb-0; do
  sudo k3s kubectl -n ark0 get pod $p \
    -o jsonpath='{.metadata.name}{"  "}{.spec.containers[0].image}{"  "}{.status.containerStatuses[0].imageID}{"\n"}'
done
sudo k3s kubectl -n ark0 get deploy ark0-miner -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

Read the image out of `.spec`, not out of `.status`: a container status keeps
reporting whichever of an image's names the kubelet resolved it under, which
after a switch between two names for one digest is the old one. The spec says
what is pinned and the `imageID` says what is running.

Two node digests that are equal mean the same build was published twice and
node B is not running M0.5 at all. Node A's image must be the `-m0-spacing` one: the
block producer extends this chain, and a different consensus build would fork
it. Cross-check its version and series against whatever the chain was produced
with so far, using the reference recorded above:

```bash
sudo k3s kubectl -n p2mr-build run p2mr-node-check-m0 --rm -i --restart=Never \
  --image=p2mr-node:v31.1-p2mr-m0-spacing-<head12> --image-pull-policy=IfNotPresent -- -version
```

The producer image carries the copies of `ark0.py` and `miner_loop.sh` from
`contrib/k3s/ark0/producer/`, unmodified: both read their paths and the wallet
name from the environment, and `Dockerfile.miner` sets the pod values. Rebuild
it when either script changes in the repository. Check it without a network:

```bash
sudo k3s kubectl -n p2mr-build run p2mr-miner-check --rm -i --restart=Never \
  --image=p2mr-miner:v31.1-p2mr-<head12> --image-pull-policy=IfNotPresent \
  -- python3 /opt/ark0/demo/ark0.py --help
```

That is build 3's reference from the list above, the same one the
`p2mr-miner` entry was just pinned to. The shared `p2mr-miner:v31.1-p2mr` this
line used to name belongs to the Ark-0 cluster's history and is not created by
any build; asking for it here is asking for an image a fresh bootstrap has
never had.

### 3. Create the namespace, the config and the secrets

Work from a checkout of this repository, with a scratch directory for the two
files that must not be committed:

```bash
mkdir -p ~/ark0-migration && chmod 700 ~/ark0-migration
sudo k3s kubectl apply -f contrib/k3s/ark0/00-namespace.yaml
```

`10-configmap.yaml` is a template. It carries two placeholders, because both
values belong to this one network rather than to the repository, and a third
value, `rpcallowip`, that is right for one cluster and wrong for the next.
`render-config.sh` fills all three, refuses anything missing, still a
placeholder or the wrong shape, and shows the diff against whatever is already
on the cluster before it applies anything:

```bash
KUBECTL="sudo k3s kubectl" contrib/k3s/ark0/render-config.sh \
    --from-host ~/.ark0 -o ~/ark0-migration/configmap.yaml
# read the diff, then:
sudo k3s kubectl -n ark0 apply -f ~/ark0-migration/configmap.yaml
```

On a network that is already in the cluster, use `--from-live` instead of
`--from-host`: it takes the values out of the running `ark0-conf`, so a
reported "no difference" proves the render reproduced the running
configuration exactly rather than approximately.

The template is deliberately **not** in `contrib/k3s/ark0/kustomization.yaml`
and not in either overlay. That is what stops `kubectl apply -k` from
replacing both nodes' configuration with the literal string
`REPLACE_WITH_SIGNET_CHALLENGE`, which it would do without complaint: a
server-side dry run checks that a ConfigMap holds strings, not that the strings
are a usable `bitcoin.conf`. Every apply of this file goes through
`render-config.sh`.

`rpcallowip=10.42.0.0/16` in the template is a pod range, and this cluster runs
a `/24`. With nothing supplied, the script reads the cluster's own
`spec.podCIDR` rather than widening it to the template's value.

The two Secrets are created by hand and never committed. The `rpcauth` line
and its password come from Core's own generator. Run with shell tracing off.
The private temporary directory is removed on success, failure or interruption;
cleanup preserves a failed command's exit status. The stored auth value is
checked without printing it, only its byte count and last byte in hex:

```bash
(
set -eu
set +x
umask 077
d=$(mktemp -d)
cleanup() {
    status=$?
    trap - EXIT HUP INT QUIT PIPE TERM
    for file in "$d/rpcauth.out" "$d/rpcauth.txt" "$d/rpccredentials.conf"; do
        if [ -f "$file" ]; then
            shred -u -- "$file" || { [ "$status" -ne 0 ] || status=1; }
        fi
    done
    rmdir -- "$d" || { [ "$status" -ne 0 ] || status=1; }
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 131' QUIT
trap 'exit 141' PIPE
trap 'exit 143' TERM
python3 ~/bitcoin-p2mr/share/rpcauth/rpcauth.py ark0 > "$d/rpcauth.out"
count=$(grep -c '^rpcauth=' "$d/rpcauth.out")
[ "$count" -eq 1 ] || { echo "expected exactly one rpcauth entry" >&2; exit 1; }
auth=$(sed -n 's/^rpcauth=//p' "$d/rpcauth.out")
printf '%s\n' "$auth" | LC_ALL=C grep -Eq '^ark0:[0-9a-f]+\$[0-9a-f]{64}$' \
    || { echo "invalid rpcauth entry" >&2; exit 1; }
printf '%s' "$auth" > "$d/rpcauth.txt"
printf 'rpcuser=ark0\nrpcpassword=%s\n' "$(tail -1 "$d/rpcauth.out")" > "$d/rpccredentials.conf"
sudo k3s kubectl -n ark0 create secret generic ark0-rpc \
    --from-file=rpcauth="$d/rpcauth.txt" \
    --from-file=rpccredentials.conf="$d/rpccredentials.conf"
encoded=$(sudo k3s kubectl -n ark0 get secret ark0-rpc -o jsonpath='{.data.rpcauth}')
printf '%s' "$encoded" | python3 -c '
import base64, sys
value = base64.b64decode(sys.stdin.buffer.read(), validate=True)
if not value or b"\n" in value or b"\r" in value or value[-1:] not in b"0123456789abcdef":
    sys.exit("invalid stored rpcauth bytes")
print("rpcauth: %d bytes; last byte: %02x" % (len(value), value[-1]))
'
sudo k3s kubectl -n ark0 create secret generic ark0-signer \
    --from-file=signer.wif="$HOME/.ark0/signer.wif"
)
```

Everything goes in through `--from-file` so that no secret ever reaches the
shell history, and `rpcauth.txt` holds the line without its `rpcauth=` prefix
or a trailing newline. The StatefulSets add the prefix themselves and pass the
remaining bytes unchanged; a trailing newline would prevent authentication.

The nodes take the `rpcauth` line as an argument expanded from the Secret, so
the password itself never reaches a pod's command line; only the salted hash
does, which cannot be used to authenticate.

`ark0-signer` is insurance. The `ark0` wallet inside node A's data directory
already holds the signer key and is migrated with it in step 5, so the miner
does not read the WIF in normal operation. It is there so the wallet can be
rebuilt without going back to the host.

### 4. Pre-create the volumes and load the chain data

Creating the PVCs by hand, with the names a StatefulSet will look for
(`<volumeClaimTemplate>-<statefulset>-<ordinal>`), means the nodes never start
on an empty chain. A StatefulSet adopts a PVC that already exists.

```bash
sudo k3s kubectl apply -f contrib/k3s/ark0/20-pvcs.yaml
sudo k3s kubectl apply -f contrib/k3s/ark0/25-seed-pod.yaml
sudo k3s kubectl -n ark0 wait --for=condition=Ready pod/ark0-seed --timeout=300s
```

local-path binds a volume on first use, which is why the helper pod comes up
now: until something mounts both claims, there is nowhere to write.

**Now stop the network**, producer first, so no block is mined into a data
directory that is being copied:

```bash
sudo systemctl stop ark0-miner
sudo systemctl stop ark0-nodeB ark0-nodeA
systemctl is-active ark0-miner ark0-nodeA ark0-nodeB   # all three: inactive
pgrep -af 'bitcoind -datadir=$HOME/.ark0'       # no output
```

The units stop with `SIGTERM` and `TimeoutStopSec=180`; wait for `bitcoind` to
be gone rather than assuming, because a node killed mid-flush has to reindex.

Copy each `signet/` directory into its volume. The stale pid, cookie and lock
files belong to the stopped processes and are left behind:

```bash
for pair in "nodeA /a" "nodeB /b"; do
  set -- $pair
  tar -C "$HOME/.ark0/$1" --exclude=./signet/bitcoind.pid \
      --exclude=./signet/.cookie --exclude=./signet/.lock -cf - ./signet \
    | sudo k3s kubectl -n ark0 exec -i ark0-seed -- tar -C "$2" -xf -
done
sudo k3s kubectl -n ark0 exec ark0-seed -- chown -R 0:0 /a /b
sudo k3s kubectl -n ark0 exec ark0-seed -- sh -c 'du -sh /a/signet /b/signet; ls /a/signet/wallets'
```

**`0:0` because step 5 applies the `root-sockets` overlay**, under which the
nodes run as root. Ownership has to match whichever uid the nodes actually
run as, and root is not a way around that here: the container drops every
capability, so it has no `DAC_OVERRIDE` to read an owner-only data directory
and an owner-only wallet with. Under the unprivileged base the value is
`10000:10000`, and the choice belongs with the overlay rather than with this
command -- `contrib/k3s/overlays/root-sockets/README.md` says which cluster
needs which, and switching a running network between them means chowning the
volumes and not just re-applying. This step said `10000:10000` while step 5
always selected the root overlay, which is a mismatch that shows up as a node
that starts and cannot open its own chain.

The sizes must match `du -sh ~/.ark0/nodeA/signet ~/.ark0/nodeB/signet` to
within rounding, and `/a/signet/wallets` must list `ark0`. Then:

```bash
sudo k3s kubectl -n ark0 delete pod ark0-seed
```

### 5. Start the nodes

One `apply -k`, of the maintenance overlay, which is the same set as the
ordinary one with the producer declared at zero:

```bash
sudo k3s kubectl apply --dry-run=server -k contrib/k3s/overlays/root-sockets-maintenance
sudo k3s kubectl apply             -k contrib/k3s/overlays/root-sockets-maintenance
```

Per-file `apply -f` is not an option here and not merely discouraged: the
workload files name an image without a tag and the tag comes from the
kustomization. Which leaves the ordering to kustomize, which is why the
producer has to be declared at zero for this step. Kustomize emits Services
before workloads, so the names the configurations use resolve first, but it
emits the producer's Deployment before the two StatefulSets, and a producer
that starts against a node A which is not answering RPC yet is the failure this
whole document keeps coming back to. At zero it is created and does not run.

This also creates the two CronJobs and the three NetworkPolicies, which the
older per-file sequence left out. They are not equivalent to each other.
`ark0-observe` runs every ten minutes and only reads: heights, hashes, peer
counts and pod readiness, written to the observation volume. `ark0-soak` runs
every six hours and does change the chain. It loads a wallet on node B, asks
node A to fund an address, and broadcasts a spend of it, so it produces
transactions that the producer then mines. On a network that is still coming
up it will fail against nodes that do not answer yet, which is harmless, but it
is not an observer and should not be read as one. Suspend it if a bring-up is
going to sit half-finished:

```bash
sudo k3s kubectl -n ark0 patch cronjob ark0-soak -p '{"spec":{"suspend":true}}'
```

and set it back to `false` the same way once both nodes are up. Re-applying
does not clear it: `70-soak.yaml` does not declare `suspend`, so an apply has
no opinion about a field it never set, and a suspended CronJob stays suspended
through every apply until somebody unsuspends it.

`terminationGracePeriodSeconds: 180` mirrors the units' `TimeoutStopSec=180`:
`bitcoind` has to finish flushing before the kubelet gives up on it.

Each node's start-up probe calls `bitcoin-cli uptime` against itself, so a node
counts as ready only once it answers RPC, and `rollout status` waits for a
chain that is still loading rather than returning the moment the process
starts. Wait for both, then confirm the volumes were adopted rather than
recreated:

```bash
sudo k3s kubectl -n ark0 rollout status statefulset/nodea --timeout=300s
sudo k3s kubectl -n ark0 rollout status statefulset/nodeb --timeout=300s
sudo k3s kubectl -n ark0 get pvc      # data-nodea-0 and data-nodeb-0, Bound, no new claims
```

### 6. Start the block producer

Only after the previous step's `rollout status` has returned for node A. The
producer exists already; the ordinary overlay is the same set with
`replicas: 1`, so applying it is what starts it.

```bash
sudo k3s kubectl apply -k contrib/k3s/overlays/root-sockets
sudo k3s kubectl -n ark0 rollout status deployment/ark0-miner --timeout=300s
sudo k3s kubectl -n ark0 logs -f deployment/ark0-miner      # one "height N <hash>" line per block
```

`strategy: Recreate` in that manifest is not a detail. A rolling update would
briefly run two producers against the same chain with the same signing key,
which is how a signet forks itself.

The producer image already carries `ark0.py`, `miner_loop.sh`, the upstream
signet miner and the functional test framework, and its entry point writes the
two `bitcoin-cli` client configurations from the environment: node A's RPC
endpoint, node B's, and the credentials from the Secret. So the producer needs
no data directory of its own and no cookie file. What it does need is the
`ark0` wallet, which lives in node A's data directory and arrived with it in
step 4; the producer never reads `signer.wif`.

Its `$ARK0_HOME` is an `emptyDir`, so `ark0.py`'s evidence log does not survive
a restart. The loop writes nothing else, and the evidence pack on the host is
unaffected. Give it a volume if that log ever has to be kept.

### 7. Verify

```bash
A="sudo k3s kubectl -n ark0 exec nodea-0 -- bitcoin-cli -conf=/config/nodea.conf -datadir=/data"
B="sudo k3s kubectl -n ark0 exec nodeb-0 -- bitcoin-cli -conf=/config/nodeb.conf -datadir=/data"
$A getblockcount; $A getbestblockhash; $A getblockhash 0; $A getchaintips
$B getblockcount; $B getbestblockhash; $B getblockhash 0; $B getchaintips
$A getpeerinfo | grep '"addr"'
$A listwallets
$A -rpcwallet=ark0 getwalletinfo
$A getdeploymentinfo | grep -A4 p2mr
```

Against `~/ark0-premigration.txt`:

- the genesis hash of both nodes is unchanged;
- each node's block count is at least what it was, and never lower;
- if the miner is not running yet, `getbestblockhash` equals the recorded one on
  both nodes; once it is running, both nodes agree with each other and the
  count climbs by one roughly every 90 seconds;
- `getchaintips` shows exactly one tip with `status: active` on each node, and
  no `valid-fork` or `valid-headers` entry that was not there before;
- node A has one peer, node B, and node B has one peer, node A;
- `listwallets` contains `ark0` and its `getwalletinfo` reports the same key
  pool and transaction count as before;
- `getdeploymentinfo` still shows `p2mr` active at height 1.

Watch two full block intervals before calling it done:

```bash
for i in 1 2 3 4 5 6; do
  echo "$(date -u +%H:%M:%S) A=$($A getblockcount) B=$($B getblockcount)"
  sleep 45
done
```

The two counts may differ by one for a few seconds after a block; they must not
stay apart, and the hashes at equal heights must match:

```bash
H=$($A getblockcount); [ "$($A getblockhash $H)" = "$($B getblockhash $H)" ] && echo "tips agree"
```

### 8. Retire the host units

Only after the cluster nodes have produced and relayed blocks for a while.
Disabling and masking is what stops a reboot from starting a second producer on
the same chain, which is the one failure mode that cannot be undone.

```bash
sudo systemctl disable --now ark0-miner ark0-nodeB ark0-nodeA
sudo systemctl mask ark0-miner ark0-nodeB ark0-nodeA
rm -rf ~/ark0-migration        # the rendered ConfigMap; the Secrets are already shredded
```

Leave `~/.ark0` in place: it is the rollback, and it is 40 MB.

## Maintenance: every apply is a producer start

Read this before changing anything on a running network.

`50-miner.yaml` declares `replicas: 1`. Scaling the producer to zero by hand
does not change that declaration, so the next `kubectl apply -k` puts it back
and the producer starts. "Scale to nothing, apply, verify, scale back" reads
like a safe sequence and is not one: the apply in the middle undoes the first
step. This is ordinary Kubernetes behaviour, described in the
[declarative configuration guidance](https://kubernetes.io/docs/tasks/manage-kubernetes-objects/declarative-config/),
and it bit the 2026-09-16 release roll, where the producer restarted mid-apply
and mined a block against a node A that was not answering RPC yet.

`strategy: Recreate` does not help. It prevents two producer revisions
overlapping; it has nothing to say about a replica count being restored.

So maintenance uses an overlay that declares the producer at zero:

```bash
K="sudo k3s kubectl"
M=contrib/k3s/overlays/root-sockets-maintenance

$K -n ark0 scale deployment/ark0-miner --replicas=0   # stop it, as its own step
$K -n ark0 rollout status deployment/ark0-miner --timeout=120s
$K -n ark0 get pods                 # no ark0-miner pod: the tip is frozen now
$K apply --dry-run=server -k $M     # always, before the real one
$K apply             -k $M          # producer declared at 0, so the scale stands
```

The order matters and the scale is not redundant. The overlay would stop the
producer by itself, but then the apply that stops it is the apply that carries
whatever else changed, and a node being replaced while the producer is still
terminating is the 13:21Z failure on 2026-09-16. Stopping first and declaring
zero second gives a tip that is frozen before anything else moves, and the
declaration is what stops a later apply from undoing the scale.

The tip stays frozen across further applies. Do the work: change images, apply
configuration through `ark0/render-config.sh`, restart a node, verify heights
and hashes against a reading taken before. Re-applying `$M` as many times as
needed is safe, because zero is what it declares.

Then start the producer, explicitly, as its own decision:

```bash
$K -n ark0 rollout status statefulset/nodea --timeout=900s   # node A answering first
$K -n ark0 scale deployment/ark0-miner --replicas=1
$K -n ark0 logs -f deployment/ark0-miner                     # one "height N <hash>" per block
```

Going back to `contrib/k3s/overlays/root-sockets` also restores `replicas: 1`,
so on a day with no maintenance the ordinary overlay both applies and starts
the producer. That is the whole difference between the two.

Two more things an apply does **not** carry, and which therefore have to be
done separately:

- **the node configuration**, because `10-configmap.yaml` is a template and is
  not in any kustomization. Use `ark0/render-config.sh`, which diffs first.
- **a node restart after a configuration change.** `bitcoind` reads its
  configuration at start-up, so an applied ConfigMap changes nothing until the
  pod is replaced. Do that with the producer already at zero.

### Rolling a workload onto a new build

Building an image no longer changes what anything runs. `build-image.sh`
imports under `<image>:<series>-<head12>`, a tag it has never written before
and will never write again, so a build adds content to containerd and leaves
every running pod naming exactly what it named. Moving a workload onto that
content is a separate, explicit edit, in the one file that records what runs.

**Stop the producer before changing anything, in its own step.** The edit and
the apply are one action, and the apply that carries a new node image is the
same apply that takes the producer away: done together, node A is being
replaced while the producer is still terminating, which is the race that put a
block against an unanswering node A at 13:21Z on 2026-09-16. The maintenance
overlay declaring zero is what makes stopping first stick, because the apply
that follows does not undo it.

```bash
K="sudo k3s kubectl"
M=contrib/k3s/overlays/root-sockets-maintenance

# 1. Freeze the tip. Nothing about the images has changed yet.
$K -n ark0 scale deployment/ark0-miner --replicas=0
$K -n ark0 rollout status deployment/ark0-miner --timeout=120s
$K -n ark0 get pods                                   # no ark0-miner pod
$K -n ark0 exec nodea-0 -- bitcoin-cli -conf=/config/nodea.conf -datadir=/data getbestblockhash
$K -n ark0 exec nodeb-0 -- bitcoin-cli -conf=/config/nodeb.conf -datadir=/data getbestblockhash

# 2. Now edit the pin. One entry per workload: p2mr-node-m0 is node A,
#    p2mr-node-m05 is node B, p2mr-miner is the producer, the probe and the
#    soak job together.
#    In a subshell: kustomize edit runs beside the file, and everything else
#    in this block is relative to the repository root.
( cd contrib/k3s/ark0 && kustomize edit set image \
      p2mr-node-m05=p2mr-node:v31.1-p2mr-m05-spacing-<head12> )

# 3. Apply it. The producer is already gone and this declares it at zero, so
#    the only thing moving is the node.
$K apply --dry-run=server -k $M
$K apply             -k $M
$K -n ark0 rollout status statefulset/nodeb --timeout=900s

# 4. Verify against the two hashes from step 1, then start the producer.
$K apply -k contrib/k3s/overlays/root-sockets
```

The edit in step 2 is the same change typed into the `newTag:` of that entry in
`kustomization.yaml`, which is all `kustomize edit` does and needs no extra
tool.

`rollout restart` is no longer part of it. The reason it used to be needed was
that a rebuild changed a tag's content without changing its string, so the pod
spec was identical and the apply was a no-op. An immutable tag changes the
string, so the apply is the rollout.

**Rolling back is the same edit with the previous tag, in the same order.**
Every roll below records the tag it moved off, and that tag still names the
same content it named on the day, because nothing overwrites a tag any more.
Stop the producer and read the tip first, exactly as above, then:

```bash
( cd contrib/k3s/ark0
  kustomize edit set image p2mr-node-m05=p2mr-node:v31.1-p2mr-m05-a64bad420d00 )
```

and apply the maintenance overlay, wait for the node, and start the producer
with `root-sockets`. A rollback is a roll in the other direction and has the
same race in it.

Two properties this relies on. A tag is only as immutable as containerd's copy
of it, so an image the roll table names must not be removed while it is
somebody's way back; `README.md` has the pruning rule. And the edit is in the
base, so both overlays inherit it and cannot disagree about what a workload
runs.

## Rollback

The host data directories are copied, never moved, so the host can take the
network back. The cost is the blocks the cluster mined in the meantime: the
host's copy is a strict prefix of the cluster's chain, so restarting the host
nodes from their own data would mine a competing branch from an older tip.

Stop the cluster side first, always, and in that order: the producer by itself,
confirmed gone, and only then an apply. The maintenance overlay would stop it
too, but an apply is a whole-set reconciliation, and if a pin or a pod spec in
this checkout differs from what the cluster is running, that same apply starts
replacing nodes while the producer is still terminating. That is the race the
roll recipe is written around, and a rollback is not exempt from it.

```bash
K="sudo k3s kubectl"
$K -n ark0 scale deployment/ark0-miner --replicas=0
$K -n ark0 rollout status deployment/ark0-miner --timeout=120s
$K -n ark0 get pods                          # no ark0-miner pod: the tip is frozen
# Now the apply, whose job here is to declare zero so nothing below restarts it.
$K apply --dry-run=server -k contrib/k3s/overlays/root-sockets-maintenance
$K apply             -k contrib/k3s/overlays/root-sockets-maintenance
$K -n ark0 scale statefulset/nodea statefulset/nodeb --replicas=0
$K -n ark0 get pods                          # none
```

The seed pod applied two steps below is a plain `-f`, so it cannot restore the
producer. Applying any overlay other than the maintenance one during a rollback
would.

Then copy the chain back, so the host resumes from the tip the cluster reached
instead of from where it left off. Re-create the helper pod and reverse the
direction:

```bash
sudo k3s kubectl apply -f contrib/k3s/ark0/25-seed-pod.yaml
sudo k3s kubectl -n ark0 wait --for=condition=Ready pod/ark0-seed --timeout=300s
mv ~/.ark0/nodeA/signet ~/.ark0/nodeA/signet.pre-migration
mv ~/.ark0/nodeB/signet ~/.ark0/nodeB/signet.pre-migration
sudo k3s kubectl -n ark0 exec ark0-seed -- tar -C /a -cf - ./signet | tar -C ~/.ark0/nodeA -xf -
sudo k3s kubectl -n ark0 exec ark0-seed -- tar -C /b -cf - ./signet | tar -C ~/.ark0/nodeB -xf -
sudo chown -R "$(id -un):$(id -gn)" ~/.ark0/nodeA/signet ~/.ark0/nodeB/signet
sudo k3s kubectl -n ark0 delete pod ark0-seed
sudo systemctl unmask ark0-nodeA ark0-nodeB ark0-miner
sudo systemctl start ark0-nodeA ark0-nodeB
# check the height matches what the cluster last reported, then:
sudo systemctl start ark0-miner
```

If the cluster never produced a block, the copy back is unnecessary: unmask and
start the units, and the `.pre-migration` directories are not needed at all.

Removing the cluster side entirely, once the host is confirmed healthy:

```bash
sudo k3s kubectl delete namespace ark0        # takes both 20Gi volumes with it
```

## Things that will bite

- **Two producers.** Exactly one `ark0.py mine` loop may exist at any moment.
  The window to watch is between step 6 and step 8, when the host units are
  stopped but not yet masked and a reboot would start them.
- **An apply starts the producer.** `replicas: 1` is declared in
  `50-miner.yaml`, so scaling to zero by hand survives exactly until the next
  `apply -k`. Every apply during maintenance goes through
  `contrib/k3s/overlays/root-sockets-maintenance`, which declares zero. The
  section above spells out the sequence.
- **An apply does not change the node configuration, and changing it does not
  restart a node.** `10-configmap.yaml` is a template and is in no
  kustomization; it goes through `ark0/render-config.sh`. `bitcoind` reads its
  configuration at start-up, so an applied ConfigMap does nothing until the pod
  is replaced.
- **A different binary.** The node image must be built from the same patch
  series as the chain it extends. A node enforcing different consensus rules
  will reject the other's blocks, and on a two-node network that is a permanent
  split. The producer image is built from the same tree and carries the copies
  of `ark0.py` and `miner_loop.sh` in `contrib/k3s/ark0/producer/`, so it has to
  be rebuilt when either script changes in the repository.
- **DNS caching.** `connect=ark0-nodea:38433` is resolved when node B dials. If
  node A's pod is replaced and takes a new IP, node B reconnects to the new one
  on its next attempt, but an established connection to the old address is
  dropped first; a minute of no peer after a node A restart is expected, longer
  is not.
- **Ownership on a populated volume.** The `chown -R` in step 4 has to happen
  and has to match the overlay step 5 applies, or `bitcoind` starts against
  files it cannot open and exits. Under `root-sockets` that is `0:0`; under
  the unprivileged base it is `10000:10000`. Running as root does not make
  the mismatch survivable, because the container drops every capability and
  so has no `DAC_OVERRIDE`.
- **Nothing is exposed.** There is no NodePort and no Ingress. Reaching an RPC
  from the host is `kubectl exec`, or
  `sudo k3s kubectl -n ark0 port-forward nodea-0 38432:38432` for a session.

## Executed on 2026-09-16

Carried out between 10:51Z and 11:16Z, on the same node the build namespace
runs on. The network was moved without losing a block: the chain the cluster
extends is the one the host left, from the same genesis, with the same wallet.

### Image parity, settled before anything was stopped

The host's `~/bitcoin-p2mr` is not ten commits on top of `v31.1`. It is one,
`3d070af p2mr: integrated (squashed for build)`, so the commit count this plan
suggests comparing says 1 on the host and 10 in the cluster and proves nothing.
The content does: the two trees hash to the same git tree object.

| | host `~/bitcoin-p2mr` | cluster build |
|---|---|---|
| HEAD | `3d070af`, one squashed commit | `37752a2`, ten commits |
| commits past `v31.1` | 1 | 10 |
| `git rev-parse HEAD^{tree}` | `2a416c8befaab7e01762d148b6f0f181f412181f` | `2a416c8befaab7e01762d148b6f0f181f412181f` |
| `bitcoind -version` | `v31.1.0` | `v31.1.0` |

Identical trees, so identical consensus code, whatever the history above them
looks like. That is the check worth repeating; the commit count is not.

The build was Job `p2mr-build-m0-parity`: the ordinary build Job with `WORK`
pointed at `/work/m0` and `/work/patches/master` copied to
`/work/m0/patches/master`, so it cloned, patched and built in its own tree and
never touched the M0.5 tree at `/work/src` — confirmed afterwards, still
`d879208`, 28 commits, tree `07fd5ba3e2619c6a4cad3d070cd9e664497b1300`. It took
3 m 26 s: ten patches applied, `test_bitcoin` 740 cases passed, and
`feature_p2mr.py`, `feature_p2mr_signet.py` and `p2p_segwit.py` passed.

The image was built from `/work/imgctx/node-m0`, a copy of `Dockerfile.node`
beside that build's `bin/`, with the same kaniko pod template and the same
`ctr images import`.

| Tag | Built from | Runs |
|---|---|---|
| `p2mr-node:v31.1-p2mr-m0` | the ten consensus patches | `nodea-0` |
| `p2mr-node:v31.1-p2mr-m05` | M0.5; an alias of the existing `p2mr-node:v31.1-p2mr` | `nodeb-0` |
| `p2mr-node:v31.1-p2mr` | unchanged, kept | nothing |
| `p2mr-miner:v31.1-p2mr` | unchanged | `ark0-miner`, `ark0-observe` |

Node B on M0.5 is the point, not a compromise. M0.5 adds wallet and descriptor
code and changes no consensus rule, so it should accept every block the m0
producer makes. Divergence between the two pods is the result this network
exists to look for.

### Before and after

| | before, 11:05:36Z, producer stopped | after, 11:15:35Z |
|---|---|---|
| block count, node A | 1290 | 1295 |
| block count, node B | 1290 | 1295 |
| best hash, both | `0000024241a925e0f4041b06ee5a0b323aaf63995ffc78d7dd84726ff7b5d506` | `00000093f52ccbebc0bd9d991ace64e1cf14ae9d693e51a6b28f6c301e4a1114` |
| genesis, both | `00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6` | unchanged |
| chain tips, each node | 1 `active`, 3 `invalid` at height 127 | 1 `active`, 3 `invalid` at height 127 |
| `p2mr`, each node | buried, active, height 1 | buried, active, height 1 |
| connections, each node | 2 | 2 |
| `ark0` wallet on node A | loaded, txcount 1301, keypool 4000 | loaded, txcount 1306, keypool 4000 |

The three `invalid` tips at height 127 are the P2MR rejection demonstrations
from the network's first day. They were there before and they are there now,
and nothing `valid-fork` or `valid-headers` appeared.

An earlier reading at 10:54:11Z, with everything still running, had both nodes
agreeing at height 1282. That is the health check step 1 asks for, and it is
kept here as that. The 1290 row is what the cluster had to reproduce, and did.

Both nodes flushed and exited cleanly at 11:05:36Z, each logging
`ChainStateFlushed: block hash=0000024241a9...` and then `Shutdown done`, so
neither needed a reindex.

### The copy

`signet/` was streamed into each volume through `ark0-seed` and verified by
comparing a `sha256sum` manifest of every file on both sides, rather than by
size:

| | files | result |
|---|---|---|
| node A | 23 | every hash identical |
| node B | 21 | every hash identical |

`blk00000.dat` is `2025573c58d673ee56c9ef5f91c64f18acac7ec1b7321e530aba90269d10625a`
and `rev00000.dat` is `21f3db0831a50f85d2f69e669696f954cebb6ee370784bed4ea23a2e7c29ad08`
on both sides, with `chainstate/` matching file for file. `du -sb` differs by
about 30 KB between host and volume because the two filesystems size
directories differently; no file differs.

### Blocks after the cutover

The producer was applied at 11:08Z, and the first five blocks arrived at the
interval they were meant to:

| height | hash | seen at |
|---|---|---|
| 1291 | `0000026de7c946e5a9f7fa2bb00ade2737b6eb61069bd11b17cb3e38df444e2a` | 11:08:4xZ |
| 1292 | `00000324bfb9e69805d978eede48e46d9c2781e004e684468667e312dbfb239b` | 11:10:13Z |
| 1293 | `000000c300025d1e7159390e4ffa436bc923174dbfe7d7037d880c4c99268905` | 11:11:28Z |
| 1294 | `0000031eb69b4696cc14271ab43c657cfae8d34282a6f31b8b48684e9713d9ee` | 11:13:00Z |
| 1295 | `00000093f52ccbebc0bd9d991ace64e1cf14ae9d693e51a6b28f6c301e4a1114` | 11:14:31Z |

91 and 92 seconds between the last three, against a 90 second target, and node
B carried the same height and the same hash at every sample. The producer is
still spending from node A's `ark0` wallet: its transaction count went from
1301 to 1306 across those five coinbases.

### Observation

The crontab line running `~/.ark0/observe.sh` every ten minutes was removed,
and the other sixteen entries in that crontab were left alone.
`CronJob/ark0-observe` took over on the same period with the same twelve
fields, so the cluster's log reads as a continuation of `~/.ark0/observe.log`
rather than a new format. Its first line, from a manual run:

```
2026-09-16T11:10:33Z | 1292 | 1292 | 00000324bfb9e698 | 00000324bfb9e698 | 2 | 2 | 4 | 0 | Running | Running | Running
```

The last three fields were `systemctl is-active` on the host and are pod phases
now. The log is at `/observe/observe.log` on its own 1Gi claim.

### Where this departed from the plan

1. **The nodes run as root, not as uid 10000.** This cluster carries a BPF
   program attached to the root cgroup at `cgroup_inet_sock_create`, alongside
   `cgroup_inet4_bind` and `cgroup_inet6_bind` programs, and it denies
   `socket(AF_INET)` and `socket(AF_INET6)` to uid 10000. `bitcoind` starts and
   then fails every bind with `libevent: socket: Operation not permitted`,
   followed by `Unable to bind any endpoint for RPC server`. `AF_UNIX` is
   unaffected, and adding `NET_RAW`, `NET_ADMIN` and `NET_BIND_SERVICE` changes
   nothing, so it is not a capability problem and no change to the image can
   fix it. uid 0 and uid 1000 are both permitted. Root was chosen because it is
   the one verified end to end against these exact ports, binding
   `0.0.0.0:38433` and `0.0.0.0:38432` and reaching `Done loading`. `fsGroup`
   went with it, and the seeded chain was chowned `0:0` rather than
   `10000:10000`. This is a property of the cluster, not of this workload: it
   will bite anything else deployed here that runs as a high uid and opens a
   socket.
2. **Two node images instead of one**, as described above.
3. **`rpcallowip=10.42.0.0/24`**, not `/16`. That is this node's actual
   `podCIDR`, which is what the plan says to match it to.
4. **The tar exclusion had to be widened** from `./signet/.lock` to `*/.lock`.
   There is a second lock file, `./signet/blocks/.lock`, which the first copy
   carried into node A's volume and the checksum comparison caught. That copy
   was wiped and redone rather than patched.
5. **A second, frozen reading was taken** after stopping the producer and
   before stopping the nodes. The step 1 reading is taken while blocks are
   still being made, so it is stale by the time anything stops. The frozen
   reading is what the cluster was held to.
6. **The units were disabled but not masked.** Disabling removes the
   `multi-user.target.wants` symlinks, which is what stops a reboot from
   starting a second producer. Masking would also have to be undone before the
   rollback below could run.
7. **The observation log lives on its own claim**, not in node A's data
   directory. A second writer inside a running `bitcoind`'s datadir buys
   nothing, and a separate claim can be rotated or deleted without touching the
   chain.

### What is left on the host

`ark0-miner`, `ark0-nodeA` and `ark0-nodeB` are `inactive` and `disabled`, with
their unit files still in `/etc/systemd/system/`. `~/.ark0` and
`~/bitcoin-p2mr` are untouched: the host tree is still `3d070af`, and the two
data directories hold the chain as it stood at height 1290. Nothing from this
migration runs on the host, and the only `bitcoind` processes on the machine
are the two inside the pods. `~/k3s-build-tmp/` was deleted.

### Rolling back

None of this is needed unless the cluster side has to give the network up. The
host's copy stops at 1290, so the chain has to come back out of the volumes
first, or every block since is lost.

Stop the cluster side, producer first:

```bash
K="sudo -n k3s kubectl"
$K -n ark0 scale deployment/ark0-miner --replicas=0
$K -n ark0 rollout status deployment/ark0-miner --timeout=120s
$K -n ark0 scale statefulset/nodea statefulset/nodeb --replicas=0
$K -n ark0 get pods
```

Take the chain back out:

```bash
$K apply -f contrib/k3s/ark0/25-seed-pod.yaml
$K -n ark0 wait --for=condition=Ready pod/ark0-seed --timeout=300s
mv ~/.ark0/nodeA/signet ~/.ark0/nodeA/signet.pre-migration
mv ~/.ark0/nodeB/signet ~/.ark0/nodeB/signet.pre-migration
$K -n ark0 exec ark0-seed -- tar -C /a -cf - ./signet | tar -C ~/.ark0/nodeA -xf -
$K -n ark0 exec ark0-seed -- tar -C /b -cf - ./signet | tar -C ~/.ark0/nodeB -xf -
sudo chown -R "$(id -un):$(id -gn)" ~/.ark0/nodeA/signet ~/.ark0/nodeB/signet
$K -n ark0 delete pod ark0-seed
```

Hand the network back to systemd, checking the height before the producer
starts:

```bash
sudo systemctl enable ark0-nodeA ark0-nodeB ark0-miner
sudo systemctl start ark0-nodeA ark0-nodeB
~/bitcoin-p2mr/build/bin/bitcoin-cli -datadir=$HOME/.ark0/nodeA -signet getblockcount
sudo systemctl start ark0-miner
```

Put the host probe back by restoring the crontab line that runs
`~/.ark0/observe.sh` every ten minutes, then, only once the host is confirmed
healthy and never before:

```bash
sudo k3s kubectl delete namespace ark0
```

which takes all three volumes with it.

Skipping the copy back is only safe if the cluster produced no block at all,
and it produced one within a minute of starting. Running the host units and the
pods against the same chain at the same time puts two producers on one signing
key, which is the single mistake this plan exists to avoid.

## Executed on 2026-09-16 (release roll)

The second run of the day. The morning moved the network into the cluster on
the images that already existed; this one rebuilt node B and the producer from
the hardened tooling on `infra` and rolled the live workloads onto them.
Carried out between 13:10Z and 13:41Z, on the same node. No block was lost and
the chain was never reorganised: the tip the network was frozen at is still on
both nodes at the same hash.

### The build

Job `p2mr-build-m05-release-0916`, run id `m05-release-0916`, 13:10:05Z to
13:13:45Z. Fresh clone of `v31.1` at `9be056a`, both patch sets, `git am`
applied all thirty patches without a conflict. The ConfigMap the Job runs was
republished from this tree first: the copy on the cluster was the pre-hardening
`build.sh`, which published binaries before the tests ran and wrote no
provenance.

| Phase | Result | Wall time |
|---|---|---|
| clone `v31.1` | ok | 3 s |
| checksums, both sets | ok | — |
| `git am` 10 + 20 patches | ok | 1 s |
| cmake configure | ok | 14 s |
| cmake build `-j32` | ok | 3 s |
| `test_bitcoin --report_level=detailed` | 737 of 743 passed, 5 skipped | 56 s |
| functional, the 7 requested tests, `-j16` | 7 passed, 0 failed, 0 skipped | 22 s |
| functional, default set, `-j16` | 273 passed, 0 failed, 17 skipped | 2 m 01 s |
| total | ok | 3 m 40 s |

The three second build is a full compile and link of 483 translation units at a
100 % ccache hit rate, not a skipped step: `build.log` carries every
`Building CXX object` line through `[100%] Linking CXX executable`, and
`ccache.log` reads `Hits: 483 / 483 (100.0%)`. A hit rate that high is itself a
result, because the cache was filled by a different run of the same series: it
says this tree preprocesses to exactly what the earlier one did.

The seven were `wallet_p2mr.py`, `wallet_p2mr_multisig.py`,
`wallet_p2mr_timelock.py`, `wallet_p2mr_signet.py`, `feature_p2mr.py`,
`feature_p2mr_signet.py` and `rpc_psbt.py`. `rpc_psbt.py` is in the list
because the M0.5 series changes PSBT sighash handling for P2MR inputs and the
default set alone would have run it without anyone looking. The 17 default
skips are the usual ones: USDT tracepoints, `interface_zmq.py`, the tests that
want a previous release downloaded, and `tool_bench_sanity_check.py`.

`PROVENANCE.txt` beside the published binaries records the series:

```
result              : pass
run id              : m05-release-0916
patch sets          : master m05
patches applied     : 30
head                : 69ab43d0fa792ae9beb10c277f830fe35d03ddda
commit list sha256  : bdde3e4dd50f4136c21eb94b60451d725104d49c59fe68b431a225df847b5c87
```

Toolchain, from the builder image: `ubuntu:24.04@sha256:224a1869...`, cmake
3.28.3, g++ 13.3.0, python 3.12.3.

### Images

Neither `build-image.sh` invocation named a tag. The node tag came out of
`PROVENANCE.txt` by way of `node_image_for_patch_sets`, which is what it is
for. This was the first build of the producer image from `ark0/producer/`
rather than from an operator's home directory, and `stage-miner.sh` read
nothing outside this repository and the work volume.

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0` | `p2mr-node:v31.1-p2mr-m0`, unchanged | `sha256:b120da303df805d13bc52e0ed9ab1f41173f61172f4c2a299421bf7fac66305f` | `sha256:44faa26d7d2980292d402d5d7329f4c8e8699a18c10e3c35e8395fd52c224593` |
| `nodeb-0` | `p2mr-node:v31.1-p2mr-m05`, rebuilt | `sha256:5fe7f4330940cef279a88e976a1c258c739120ef534a973fcfe9fc5f8e45bbaf` | `sha256:3fcf5dfdc2f61f8c11a62d0f859258250cbdb964e1988b217f159b381ffb4853` |
| `ark0-miner`, `ark0-observe`, `ark0-soak` | `p2mr-miner:v31.1-p2mr`, rebuilt | `sha256:7946a77fe2496e0047134840282597dc9931e1d7000c4ff3cf13b84ee6203949` | `sha256:bd8d5f7d5acf75e5d26a70fd9a5f7c99ad39e25462a0cd5cca3286a43ba454bd` |
| nothing | `p2mr-node:v31.1-p2mr`, kept | `sha256:1e2305cbdf9ceed81a15a4cb570b7886f0ec7fb7c3dee93f62ceaf23220108d9` | node B's rollback image |
| nothing | `p2mr-miner:v31.1-p2mr-pre-release`, kept | `sha256:2384d8d3c799ab8bf6eab5ef6a1f06f9ce080cb91675d78199625d76c9bbc702` | the producer's rollback image |

The two node digests differ, which is the check worth making: equal digests
would mean one build had been tagged twice and node B was not running M0.5 at
all. The morning's `-m05` was an alias of `p2mr-node:v31.1-p2mr`; it is a
separate image now, and that older tag is left in place as the way back.

Both images were started in a throwaway pod before anything live was touched.
The node image printed `Bitcoin Core daemon version v31.1.0`. The producer
image printed the `ark0.py` usage, which means the signet miner module loaded
and every `test_framework` import it pulls in resolved.

#### A content check that does not depend on digests

Digests say two images are different. They do not say which series each one
carries. `tmr()` does, because it exists only in the M0.5 series:

```
node B: tmr(pk(...)) -> error -5, "a single-leaf tree is anyone-can-spend ...
                        Use at least two leaves"
node A: tmr(pk(...)) -> error -5, "is not a valid descriptor function"
```

Node B knows the descriptor and rejects a one-leaf tree for the right reason.
Node A has never heard of it. That is the difference the two tags claim, tested
against the running pods rather than inferred from the build.

### Before and after

The first reading is the health check this plan's step 1 asks for, taken with
the producer still running. The frozen reading is the one the roll was held to.

| | health check, 13:19:46Z | frozen, 13:20:25Z, producer stopped | after the apply, 13:22:02Z | 13:40:59Z |
|---|---|---|---|---|
| block count, node A | 1374 | 1375 | 1376 | 1388 |
| block count, node B | 1374 | 1375 | 1376 | 1388 |
| best hash, both | `000000fddd9cb0bab1efd9159bb8addf940ca282819074e6e6640d13094c9a2e` | `0000033655c2ee7c4542a99ef1bcb4cb9208fc0559a193236985a77a22da2c39` | `000001496d10d545d6f39f4511f960061b9482b4aa1ccf04f8f85ac16e2364ef` | `0000028be02550eb59008681c48b55f477bf23b1e09d3e977d5c596d4e32ed6a` |
| genesis, both | `00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6` | unchanged | unchanged | unchanged |
| chain tips, each node | 1 `active`, 3 `invalid` at 127 | 1 `active`, 3 `invalid` at 127 | 1 `active`, 3 `invalid` at 127 | — |
| `p2mr`, each node | buried, active, height 1 | buried, active, height 1 | buried, active, height 1 | — |
| connections, each node | 2 | 2 | 2 | 2 |
| `ark0` wallet on node A | — | txcount 1399, keypool 4000 | — | txcount 1414 |

The frozen tip is the value that matters, and it survived the roll: after both
pods were replaced, `getblockhash 1375` on each node still returned
`0000033655c2ee7c4542a99ef1bcb4cb9208fc0559a193236985a77a22da2c39`. Nothing was
reorganised; the chain only grew. Both nodes report `/Satoshi:31.1.0/`, and the
three `invalid` tips at height 127 are the first day's P2MR rejection
demonstrations, still there, with nothing `valid-fork` or `valid-headers`
alongside them.

### Blocks after the roll

| height | hash | seen at |
|---|---|---|
| 1376 | `000001496d10d545d6f39f4511f960061b9482b4aa1ccf04f8f85ac16e2364ef` | before 13:21:29Z |
| 1377 | `0000034f2db04bafb5732985b6281671bbcf052b7598a809de773b1886589286` | 13:22:34Z |
| 1378 | `00000186934b5d1db502db98f74b84f2ef9c7a78608e6c09ef5a48abd562b26e` | 13:24:07Z |
| 1379 | `00000318653843ad55cef02d9c22429506a64300e10d6ae962d2005fdd7c2a6e` | 13:25:38Z |
| 1380 | `000002a6fef104f279bb1a886304b5b8ff99968dea3a17fddc4bda4fb06a73b2` | 13:27:10Z |
| 1381 | `000000d329b34cf2440cc7a6911a8bc15ad3bc5e632cf42cc0dd52e81fd5b13d` | 13:28:43Z |

93, 91, 92 and 93 seconds between the last five, against a 90 second target,
and node B carried the same height and the same hash at every sample. Node A's
`ark0` wallet went from txcount 1399 to 1414 over the run, so the producer on
the new image is still spending from the same wallet.

### The soak

`ark0-soak-release-0916`, created from the CronJob by hand, on the new producer
image. It funds from node A and spends from node B, so it exercises the M0.5
wallet code in the image this roll installed:

```
2026-09-16T13:30:34Z | b9e28edfda598fb2115dba3865d9831f38febed2bb697af257dce76061587611 | f2141a42c1653b17cbe25ad1dbf74815ba7d94fbebd7303aa7385122f422b12c | 1383/1384 | ok (index 103, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

`dims PASS` is the part that is new today. The job used to log the witness
dimensions; it asserts them now, so a spend that confirmed but paid for a
bigger control block or a more expensive leaf fails the Job instead of being
written down as a success. 64, 34 and 33 bytes are a Schnorr signature over
`SIGHASH_DEFAULT`, an `OP_PUSHBYTES_32 <xonly> OP_CHECKSIG` leaf, and a depth
one control block, which is the two leaf tree the job imported.

### Observation

The first line the probe wrote after the roll, from the 13:40Z run:

```
2026-09-16T13:40:00Z | 1388 | 1388 | 0000028be02550eb | 0000028be02550eb | 2 | 2 | 4 | 0 | Running | Running | Running | ok | ok | ready:yes restarts:0 | ready:yes restarts:0 | ready:yes restarts:0
```

Twelve fields became seventeen. The two `ok` are an explicit `uptime` against
each node, so a wedged node is told apart from one that is merely behind, and
the three `ready:... restarts:...` pairs are what a bare pod phase could not
show: a pod stays `Running` while its container fails readiness, and it stays
`Running` across a crash loop.

### Where this departed from the plan

1. **`kubectl apply -k` restarts the producer.** `50-miner.yaml` declares
   `replicas: 1`, so the apply put the replica count back and the producer
   started while node A was still coming up. It mined 1376 against a node that
   was not answering yet, logged one `getblocktemplate` failure, retried
   fifteen seconds later and succeeded. No harm was done: exactly one producer
   existed throughout, and the retry is the loop working as designed. But the
   sequence "scale to nothing, apply, verify, scale back" cannot hold across an
   apply as written. The producer was scaled back to nothing, the nodes were
   verified against the frozen reading, and only then was it scaled up again.

   **Since fixed.** `contrib/k3s/overlays/root-sockets-maintenance` declares the
   producer at zero, so an apply during maintenance keeps it stopped rather than
   starting it. The maintenance section above and the rollback below both use
   it, and starting the producer is now a separate command. Disclosing this
   hazard was not enough while the written instructions still reproduced it.
2. **The two configuration placeholders were filled from the cluster, not the
   host.** `~/.ark0` was out of bounds for this run, and the values are already
   in the live `ark0-conf`, which is the better source anyway because it is
   what the running nodes actually read. `rpcallowip` was set to the live
   `10.42.0.0/24` rather than the file's `/16`. `kubectl diff -k` then reported
   `configmap/ark0-conf unchanged`, which is the check that the substitution
   reproduced the running configuration exactly rather than approximately.
   Applying the file as it stands in the repository would have overwritten both
   node configurations with `REPLACE_WITH_SIGNET_CHALLENGE`.

   **Since fixed.** The template is out of every kustomization, so no apply can
   reach it, and `ark0/render-config.sh` does by script what was done by hand
   here: reads the values from the live ConfigMap with `--from-live`, refuses a
   placeholder or an implausible value, takes `rpcallowip` from the cluster's
   own pod CIDR rather than the file's wider `/16`, and shows the diff before
   anything is applied. Run against this cluster it reports no difference.
3. **Node B's tag did not change, so the apply alone would not have replaced
   the pod.** The spec said `p2mr-node:v31.1-p2mr-m05` before and after; only
   what the tag points at changed. What recreated both node pods was the
   overlay's other change, the container level `securityContext` that the base
   gained today, and a recreated pod resolves the tag afresh. Rebuilding an
   image behind an unchanged tag is not by itself a rollout, and on a day
   without that securityContext change it would have needed a
   `rollout restart`.
4. **A rollback reference was made before the producer image was rebuilt.**
   `p2mr-miner:v31.1-p2mr` was the only name the running producer had, and
   rebuilding it replaces the only way back. `p2mr-miner:v31.1-p2mr-pre-release`
   now names the morning's image. It is a second name for content that was
   already there; nothing running was retagged.
5. **Three NetworkPolicies were created**, because they are in the base now and
   were not on the cluster. Whether this cluster enforces them was not
   re-tested; as of this morning kube-router could not program its ipsets here,
   so treat them as declared rather than enforced until the check in
   `ark0/README.md` says otherwise.
6. **The M0.5 patch count in the tooling's prose was wrong**, eighteen where
   the series is twenty. Corrected in the same commit as this record, except in
   the 2026-09-15 verification record in `README.md`, which describes a run that
   really did apply 28 patches and is left as the historical reading it is.

### Rolling back this roll

Not the migration rollback above, which hands the network back to the host.
This is the smaller one: undo the images and keep the network in the cluster.

```bash
K="sudo -n k3s kubectl"
# Declare the producer at zero rather than scaling it, so that any apply
# between here and the last line leaves it stopped.
$K apply -k contrib/k3s/overlays/root-sockets-maintenance
$K -n ark0 rollout status deployment/ark0-miner --timeout=120s
$K -n ark0 set image statefulset/nodeb bitcoind=p2mr-node:v31.1-p2mr
$K -n ark0 set image deployment/ark0-miner miner=p2mr-miner:v31.1-p2mr-pre-release
$K -n ark0 rollout status statefulset/nodeb --timeout=900s
# Verify the tip against the reading taken before, then start the producer as
# its own decision.
$K -n ark0 scale deployment/ark0-miner --replicas=1
```

Node A is untouched by this roll and stays where it is. Do not re-apply the
overlay afterwards without repeating the image edits: the manifests name the
new tags, and an apply would put them straight back. That is true of the
maintenance overlay as well, which changes only the replica count.

## Executed on 2026-09-16 (final tree, node B re-roll)

The third run of the day, and the first to follow the maintenance sequence
rather than discover why one was needed. Node B was rebuilt from the final
32-patch tree and the producer image from the repository's updated `ark0.py`;
node A was not touched. Carried out between 14:36Z and 17:50Z, most of that
spent building and waiting rather than changing anything. This run is also the
live validation of `render-config.sh`, the maintenance overlay and the series
verification, all of which behaved as documented.

### The build

Job `p2mr-build-m05-rel2-0916`, run id `m05-rel2-0916`, 14:48:21Z to 14:52:40Z.
Fresh clone of `v31.1` at `9be056a`, both patch sets, `git am` applied all
thirty-two patches without a conflict.

| Phase | Result | Wall time |
|---|---|---|
| clone `v31.1` | ok | 4 s |
| checksums, both sets | ok | — |
| `git am` 10 + 22 patches | ok | 1 s |
| series identification | `master m05`, 32 commits | — |
| cmake configure | ok | 14 s |
| cmake build `-j32` | ok | 4 s |
| `test_bitcoin --report_level=detailed` | 737 of 743 passed, 5 skipped | 55 s |
| functional, the 9 requested tests, `-j16` | 9 passed, 0 failed, 0 skipped | 1 m 01 s |
| functional, default set, `-j16` | 273 passed, 0 failed, 17 skipped | 2 m 00 s |
| total | ok | 4 m 19 s |

The nine were the seven this series owns, `wallet_p2mr.py`,
`wallet_p2mr_multisig.py`, `wallet_p2mr_timelock.py`, `wallet_p2mr_signet.py`,
`feature_p2mr.py`, `feature_p2mr_signet.py` and `p2p_segwit.py`, plus
`rpc_psbt.py` and `wallet_taproot.py`. The last two are there because the
series touches PSBT sighash handling for P2MR inputs and the Taproot builder's
tweak initialisation, and neither is P2MR-named, so neither would be looked at
if only the P2MR tests were run.

Four seconds of build is 483 translation units at a 100 % ccache hit rate,
compiled and linked; `build.log` ends at `[100%] Linking CXX executable`.

The new phase is `series`. `build.sh` no longer takes `PATCH_SETS` on trust: it
compares the `git patch-id` of every commit above `v31.1` with the patch-id of
every patch file on the volume, and the job log reads `tree matches patch sets
'master m05' (32 commits)`. The provenance records the comparison rather than
the claim:

```
patch sets requested: master m05
patch sets verified : master m05
series verified     : yes
commits over tag    : 32
patches applied     : 32
head                : fb0dfacf55d8edffff04e04b782f76f24679a40c
commit list sha256  : 48cf3bab72754f58c1664a7f5ea72c9fbaf0fe07ed1d1256040937995cc5e979
```

`build-image.sh` refuses to derive a tag unless `series verified` is `yes`, so
the tag on the image below is a measurement of the source, not a label typed
beside it.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodeb-0` | `p2mr-node:v31.1-p2mr-m05`, rebuilt | `sha256:a97926175af2bfdcd983564413642a2ce92c0dbc81d5711a5b6b3c5a195e6993` | `sha256:cc233058ee31ee037b2effd62bd3d7c8b7f021292be781a890d1024459d0772b` |
| `nodea-0` | `p2mr-node:v31.1-p2mr-m0`, untouched | `sha256:b120da303df805d13bc52e0ed9ab1f41173f61172f4c2a299421bf7fac66305f` | `sha256:44faa26d7d2980292d402d5d7329f4c8e8699a18c10e3c35e8395fd52c224593` |
| `ark0-miner`, `ark0-observe`, `ark0-soak` | `p2mr-miner:v31.1-p2mr`, rebuilt | `sha256:ed54f802502c0d7324e887b59c16169b2b7ccc41a1629e97a61cd3feecff2e6c` | `sha256:356c396122e24adb484500b72e62403dc263bb25df063ce546c24438784dc0c6` |
| nothing | `p2mr-miner:v31.1-p2mr-previous`, kept | `sha256:7946a77fe2496e0047134840282597dc9931e1d7000c4ff3cf13b84ee6203949` | the producer's rollback, made by the guard below |
| nothing | `p2mr-miner:v31.1-p2mr-pre-release`, kept | `sha256:2384d8d3c799ab8bf6eab5ef6a1f06f9ce080cb91675d78199625d76c9bbc702` | the 2026-09-16 morning producer |
| nothing | `p2mr-node:v31.1-p2mr`, kept | `sha256:1e2305cbdf9ceed81a15a4cb570b7886f0ec7fb7c3dee93f62ceaf23220108d9` | the 18-patch node build |

The producer image was rebuilt because `ark0/producer/ark0.py` changed:
`cmd_badblock` now asserts what it records, so a block refused for an unrelated
reason, or refused by node A while node B accepted it, fails instead of being
written into the evidence pack. `bitcoin-cli` and `bitcoin-util` hash the same
as in the previous release build, so that script is the only thing inside the
image that moved.

`shell.yaml` and `25-seed-pod.yaml` are pinned by digest now. Applying the
pinned `shell.yaml` did not restart the helper pod and did not change what it
runs: `ubuntu:22.04` on this node already resolved to
`sha256:3ba65aa2...`, which is the digest that was pinned. A pin that changes
nothing is the only kind worth trusting on the day it lands.

#### Node B's rollback image is the consensus build

The previous `-m05` image, the 20-patch build from the 13:16Z roll, no longer
has a name. `ctr images import` moves a tag onto new content in place, and
rebuilding `p2mr-node:v31.1-p2mr-m05` took the only name that content had while
`nodeb-0` was still running it. Recovering it was judged not worth the effort,
so node B's documented fallback is now `p2mr-node:v31.1-p2mr-m0`:

```bash
sudo k3s kubectl -n ark0 set image statefulset/nodeb bitcoind=p2mr-node:v31.1-p2mr-m0
```

Node B only verifies, so the consensus-only build keeps it validating every
block node A produces. What stops is the soak, because `tmr()` does not exist
in that build and the round trip has nothing to spend. That is a degraded
fallback rather than an equivalent one, and it is the price of having
overwritten the tag.

So that this cannot happen again, `build-image.sh` now protects a tag in use.
Before an import it asks the cluster whether any pod, by spec or by container
status, names the tag about to be replaced; if one does, it gives the current
content another name and only then imports. It is a new name for content
already on the node, so nothing running changes. Its first live use was the
producer build in this run:

```
==> p2mr-miner:v31.1-p2mr is in use by a pod; keeping its current content as p2mr-miner:v31.1-p2mr-previous
```

That first version kept one name, `<tag>-previous`, and it was not enough. On a
second rebuild it would be moved again while a pod was still running what it
named, deleting that content's last name and reintroducing the problem it was
written to solve. It also read a failed `ctr` or `kubectl` query as "nothing is
using this", which is the opposite of what an unanswerable question means here.

Since corrected. The guard now writes `<tag>-running-<digest12>` as well, whose
name contains the digest and therefore cannot be overwritten by a later
rebuild; moves `-previous` only when the content it names is not still running;
fails closed on any query error; and reads the saved reference back before
importing. The line above would now read
`keeping its current content as p2mr-miner:v31.1-p2mr-running-<digest12>`,
followed by `rollback reference ready`.

### The sequence, and whether it held

The order was the one in "Maintenance: every apply is a producer start" above,
and each step is recorded here because this run was its first use.

1. **`render-config.sh --from-live`** read the challenge, the reward address
   and `rpcallowip` off the running `ark0-conf`, refused nothing, and reported
   `no difference: the live configuration is exactly this render`. Nothing was
   applied, because nothing needed to be. A zero diff is the useful result: it
   says the template plus the live values reproduces the running configuration
   exactly, which is the property the old hand-edited substitution could only
   be assumed to have.
2. **The maintenance overlay** was dry-run first. Its only substantive change
   was `replicas: 1` to `replicas: 0` on the producer; the two StatefulSets
   reported `configured` solely because their last-applied annotation changed
   when `10-configmap.yaml` left the kustomization, with no field difference in
   the diff. Applying it stopped the producer and did not restart either node:
   both kept `startTime: 2026-09-16T13:20:55Z` and `restartCount: 0`.
3. **Re-applying it kept the producer at zero.** This is the claim the overlay
   exists to make, so it was tested rather than assumed: a second
   `kubectl apply -k` left `spec.replicas` at 0 and no miner pod running.
4. **Node B was restarted explicitly**, with `kubectl rollout restart
   statefulset/nodeb`. The tag string did not change, only what it points at,
   so an apply would not have replaced the pod. The previous roll got this for
   free from an unrelated `securityContext` change and the record said so; this
   time there was no such change and the restart had to be asked for.
5. **The producer was started by applying `root-sockets`**, which restores
   `replicas: 1`. Node A was confirmed to be answering RPC first.

### Before and after

| | health check, 17:33:48Z | frozen, 17:35:07Z, producer at zero | node B on the new image, 17:36:02Z | 17:49:31Z |
|---|---|---|---|---|
| block count, node A | 1535 | 1536 | 1536 | 1544 |
| block count, node B | 1535 | 1536 | 1536 | 1544 |
| best hash, both | `000001fbe0c3fbfe11f8860cf5cd7cf8ce4b07023a941f24e596c480d7883001` | `000001527535f8339a2da53e885761b865f23cfb8c27abc30f0eb584c00e270b` | `000001527535f8339a2da53e885761b865f23cfb8c27abc30f0eb584c00e270b` | `0000018df8f8fbc7e78c94766862b10b592e9249655e83c5400a1b3fcdbb3753` |
| genesis, both | `00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6` | unchanged | unchanged | unchanged |
| chain tips, each node | — | 1 `active`, 3 `invalid` at 127 | 1 `active` at 1536, 3 `invalid` at 127 | — |
| `p2mr`, each node | — | buried, active, height 1 | buried, active, height 1 | — |
| connections, each node | 2 | 2 | 1 | 2 |
| `ark0` wallet on node A | — | txcount 1562 | — | txcount 1572 |

Node B came back on the new image at the frozen tip exactly, hash for hash,
inside the fifteen minutes the rollback condition allows; it took about
twenty-five seconds. The single connection at 17:36:02Z is the expected half of
the pair: node A dials node B and node B dials node A, and only one had
re-established that soon after node B's pod was replaced. Both were back by the
first block.

`tmr()` was checked against both running pods again, because it is the only
test that says which series each image carries rather than that they differ:
node B rejects a one-leaf tree with the M0.5 explanation, node A answers that
`tmr` is not a valid descriptor function.

### Blocks after the roll

Header times from node A, which are the producer's own, rather than poll
timestamps.

| height | hash | header time | gap |
|---|---|---|---|
| 1536 | `000001527535f8339a2da53e885761b865f23cfb8c27abc30f0eb584c00e270b` | 17:33:58Z | the frozen tip |
| 1537 | `0000026d22e774d9ccf60208fb661fb916ee70d0cbf629c4ac439422fe927691` | 17:37:47Z | 229 s |
| 1538 | `0000001afc2aa4611e92f12af3ed3feacdf9e54666cf74e63efb4199842482c0` | 17:39:21Z | 94 s |
| 1539 | `000000de3ae07c93a1618ec187d5537c10383765b16ed354a3fb75b8b24771b5` | 17:40:52Z | 91 s |
| 1540 | `000001208ee038467e408eb3d43ac05f4788d8e5cf8897ba44853dd3ba4d15ef` | 17:42:31Z | 99 s |
| 1541 | `00000102b3f048cb643e3f153eababd39efba734a06f57deed151871660dceb5` | 17:44:09Z | 98 s |

The 229 second gap is the maintenance window itself, from the producer being
declared at zero at 17:34:18Z to `root-sockets` starting it again at 17:37:45Z.
That is what a deliberate pause looks like in the block times, and it is the
only gap: 94, 91, 99 and 98 seconds follow, against a 90 second target, and
node B carried the same height and the same hash at every sample.

### The soak

`ark0-soak-rel2-0916`, on the new producer image, funding from node A and
spending from node B's new build:

```
2026-09-16T17:46:30Z | fc96eb09df9c7188be2afcd190df5a0e9e607fba931ac43571f986a4356e0140 | e70fd57b0cbb9babcb4117247f050b48ef56bd2b18a735c3a4c2c9c359be8fdf | 1543/1544 | ok (index 104, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

Same witness dimensions as the 13:30Z run, 64, 34 and 33 bytes, asserted rather
than logged. The two M0.5 patches added since that run change which control
block a signer keeps, and the dimensions not moving is exactly what should
happen: one leaf per control block is a constraint on which one is kept, not on
how large it is.

### Observation

```
2026-09-16T17:40:00Z | 1538 | 1538 | 0000001afc2aa461 | 0000001afc2aa461 | 2 | 2 | 4 | 0 | Running | Running | Running | ok | ok | ready:yes restarts:0 | ready:yes restarts:0 | ready:yes restarts:0
```

Both nodes at the same height and hash, both answering RPC, all three pods
ready with no restarts, four chain tips and an empty mempool.

### Where this departed from the plan

1. **The producer image was rebuilt**, which the instructions made conditional
   on `stage-miner.sh` inputs having changed. They had: `ark0/producer/ark0.py`
   gained the malformed-block assertions described above. It was rebuilt inside
   the maintenance window, while the producer was already at zero, so it cost
   no additional pause, and it was checked in a throwaway pod before anything
   used it.
2. **Node B's rollback is a different image than the one it replaced**, for the
   reason in the images section. `build-image.sh` gained the guard that
   prevents the next occurrence, and that guard ran for the first time in this
   run.
3. **Nothing else.** `render-config.sh` reported no difference, the maintenance
   overlay held the producer at zero across a second apply, neither node
   restarted from an apply, node B reached the frozen tip well inside the
   window, and the soak passed on the first attempt.

## Executed on 2026-09-16 (34-patch tree, node B re-roll)

The fourth run of the day and the second to follow the maintenance sequence.
Node B was rebuilt from the 34-patch tree; node A and the producer image were
not touched. Carried out between 18:36Z and 19:00Z. This run was also the live
exercise of the round-four tooling: the address decoder in
`ark0/render-config.sh`, the clean-tree requirement in `build.sh`, and the
`<tag>-running-<digest12>` guard in `build-image.sh`. All three did what they
were written to do, and the third had a defect that this run found.

### The build

Job `p2mr-build-m05-rel3-0916`, run id `m05-rel3-0916`, 18:37:18Z to 18:41:46Z.
Fresh clone of `v31.1` at `9be056a`, both patch sets, `git am` applied all
thirty-four patches without a conflict.

| Phase | Result | Wall time |
|---|---|---|
| clone `v31.1` | ok | 3 s |
| checksums, both sets | ok | — |
| `git am` 10 + 24 patches | ok | 1 s |
| series identification | `master m05`, 34 commits, clean | — |
| cmake configure | ok | 14 s |
| cmake build `-j32` | ok | 4 s |
| `test_bitcoin --report_level=detailed` | 737 of 743 passed, 5 skipped | 54 s |
| functional, the 9 requested tests, `-j16` | 9 passed, 0 failed, 0 skipped | 1 m 02 s |
| functional, default set, `-j16` | 273 passed, 0 failed, 17 skipped | 2 m 09 s |
| total | ok | 4 m 28 s |

The job log reads `tree matches patch sets 'master m05' (34 commits, clean)`,
and the provenance carries the clean-tree result as its own field:

```
patch sets requested: master m05
patch sets verified : master m05
series verified     : yes
series note         : clean tree, patch-ids match
commits over tag    : 34
patches applied     : 34
head                : b53af660dad6c50824468bf0f644a236a3eddbdc
commit list sha256  : bd67e1067845a344141eb226384ee769a8f0b97d9be4ccbed7456ddf6a5a4396
```

With `FRESH_CLONE=1` the tree is clean by construction, so this run exercised
the check rather than tested it. The case it exists for is `APPLY_PATCHES=0`
against a tree someone has since edited, which this run had no reason to
produce.

### Images

Only the node image was rebuilt. The producer image's inputs were compared
rather than assumed, and every one of them was unchanged:

| Input | Running image | This build |
|---|---|---|
| `contrib/signet/miner` + `test_framework`, hashed as a set | `24c3c7b7461fc933` | `24c3c7b7461fc933` |
| `bitcoin-cli` | `14f67ade8723fd31` | `14f67ade8723fd31` |
| `bitcoin-util` | `37cd17c0822cec61` | `37cd17c0822cec61` |
| `ark0.py`, `miner_loop.sh`, the entry point | match `ark0/producer/` at this commit | unchanged since `c675293` |

No patch in either set touches `contrib/signet/miner`, and the two patches
added since the 32-patch tree do not touch `test_framework/p2mr.py`, which is
the only framework file the series adds. So a rebuild would have produced the
same image, and the producer was left alone.

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodeb-0` | `p2mr-node:v31.1-p2mr-m05`, rebuilt | `sha256:a64bad420d00462db66c9ec28477c2df56d036c311a42b2f070a4115ddc266dd` | `sha256:790785687d86cb9cefbb0993cd729e019b283c3aa726ef3982a17e77219bc606` |
| `nodea-0` | `p2mr-node:v31.1-p2mr-m0`, untouched | `sha256:b120da303df805d13bc52e0ed9ab1f41173f61172f4c2a299421bf7fac66305f` | `sha256:44faa26d7d2980292d402d5d7329f4c8e8699a18c10e3c35e8395fd52c224593` |
| `ark0-miner`, `ark0-observe`, `ark0-soak` | `p2mr-miner:v31.1-p2mr`, not rebuilt | `sha256:ed54f802502c0d7324e887b59c16169b2b7ccc41a1629e97a61cd3feecff2e6c` | `sha256:356c396122e24adb484500b72e62403dc263bb25df063ce546c24438784dc0c6` |
| nothing | `p2mr-node:v31.1-p2mr-m05-running-a97926175af2`, new | `sha256:a97926175af2bfdcd983564413642a2ce92c0dbc81d5711a5b6b3c5a195e6993` | node B's rollback, immutable |
| nothing | `p2mr-node:v31.1-p2mr-m05-previous`, new | `sha256:a97926175af2bfdcd983564413642a2ce92c0dbc81d5711a5b6b3c5a195e6993` | the same content, movable name |

Node B has a real rollback again, for the first time since the tag was
overwritten at 13:16Z:

```bash
sudo k3s kubectl -n ark0 set image statefulset/nodeb \
    bitcoind=p2mr-node:v31.1-p2mr-m05-running-a97926175af2
```

That is the 32-patch M0.5 build, so unlike the `-m0` fallback recorded above it
keeps `tmr()` and keeps the soak running. The `-m0` image remains the second
fallback.

#### The guard stopped the run, and was right to, for the wrong reason

`build-image.sh` exited 141 between kaniko finishing and the import: a built
tarball on the volume, no image, and the tag still pointing at the old content.
141 is 128 plus SIGPIPE.

Four of the guard's helpers were written as `printf '%s\n' "$BIG_STRING" |
consumer`, where the consumer stops reading as soon as it has an answer:
`grep -q`, or `awk` with `exit` inside a rule. The producer is then killed by
SIGPIPE, `set -o pipefail` makes the pipeline report 141, and a function whose
answer was *yes* returns *failure*. It only appears once the data outgrows a
pipe buffer, which is why it read correctly: on this node `ctr images ls` is
122 KB, and `ctr_ref_digest` printed the right digest and still killed the
script.

That direction is harmless. The other one is not. `image_in_use` has the same
shape, is called as `if ! image_in_use "$image"`, and a 141 there reads as "no
pod is using this tag" — so on a cluster with enough pods to fill the buffer,
the function whose whole purpose is to keep a rollback reference would have
skipped it and said so cheerfully. The guard was designed to fail closed; a
pipeline status had turned one of its questions into fail-open.

Fixed in the same commit as this record: all four helpers now read a
here-string instead of a pipe, and none of them stops reading before end of
input, so neither the signal nor the status can arise. Re-run afterwards, the
guard did exactly what it documents:

```
==> p2mr-node:v31.1-p2mr-m05 is in use; keeping its current content as p2mr-node:v31.1-p2mr-m05-running-a97926175af2
==> rollback reference ready: p2mr-node:v31.1-p2mr-m05-running-a97926175af2
```

One weakness was left, and is recorded here because it was live during this
run. `digest_in_use` decides whether `-previous` may be moved, and it compared
the manifest digest that `ctr images ls` reports against the `imageID` values
the kubelet reports, which are config digests. Those never match, so the "a pod
is still running what `-previous` names" branch could not fire and `-previous`
always moved. The consequence was bounded: `-previous` means "the build before
this one", which is what its name says, and the immutable
`-running-<digest12>` reference is the one a rollback should use. Worth
correcting, not worth correcting mid-roll.

That correction was attempted, and the attempt was itself wrong: the loop that
was to resolve `crictl inspecti` output never resolved anything and appended a
stale digest twice, while logging lines that looked right. Review caught it,
not the tooling. Three further rounds found three further holes in the same
function. The guard was removed on 2026-09-17 and replaced by tags that are
never overwritten, which is recorded at the end of this document; the paragraph
above is left as the reading it was on the day.

### The sequence

1. **`render-config.sh --from-live`** reported `no difference: the live
   configuration is exactly this render`. Nothing was applied. The round-four
   decoder validated the reward address by bech32m checksum, human-readable
   part and witness program length rather than by regular expression, and
   accepted the live address; no value was echoed by any check that did not
   pass.
2. **The maintenance overlay** was dry-run first. Its only substantive change
   was the producer's `replicas: 1` to `replicas: 0`; the StatefulSets reported
   `configured` from annotation churn alone, with no field difference. Applying
   it stopped the producer and restarted neither node.
3. **Re-applying it kept the producer at zero**, tested again rather than
   assumed.
4. **Node B was restarted explicitly** with `kubectl rollout restart
   statefulset/nodeb`, because the tag string does not change when only its
   content does.
5. **`root-sockets` started the producer**, after node A was confirmed to be
   answering RPC.

### Before and after

| | health check, 18:48:35Z | frozen, 18:49:37Z, producer at zero | node B on the new image, 18:50:08Z | 19:00:37Z |
|---|---|---|---|---|
| block count, node A | 1581 | 1582 | 1582 | 1589 |
| block count, node B | 1581 | 1582 | 1582 | 1589 |
| best hash, both | `000001315154287d7aa33940d4757c50ced992c5561bd09c2e49fa1969fbb4e7` | `000001b05223b761a67d87a22e09eeb9a69288a72a84b6943c0e19423b3adcbc` | `000001b05223b761a67d87a22e09eeb9a69288a72a84b6943c0e19423b3adcbc` | `000002e52b922b362a30422c9e0bbab8068348aa9fea11ee8d7d359e618e7b02` |
| genesis, both | `00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6` | unchanged | unchanged | unchanged |
| chain tips, each node | — | 1 `active` at 1582, 3 `invalid` at 127 | — | — |
| `p2mr`, each node | — | buried, active, height 1 | buried, active, height 1 | — |
| connections, each node | 2 | 2 | 1 | 2 |
| `ark0` wallet on node A | — | txcount 1612 | — | txcount 1621 |

Node B reached the frozen tip about eleven seconds after its pod was replaced,
against a fifteen minute allowance. The single connection immediately
afterwards is the expected half of the pair and both were back by the second
block. `tmr()` was checked against both running pods again: node B rejects a
one-leaf tree with the M0.5 explanation, node A does not know the function.

### Blocks after the roll

| height | hash | header time | gap |
|---|---|---|---|
| 1582 | `000001b05223b761a67d87a22e09eeb9a69288a72a84b6943c0e19423b3adcbc` | 18:48:57Z | the frozen tip |
| 1583 | `0000015594e2bfa8e573f97ed330f9bb66cbe26448b3eff9b1bd191a4c247b93` | 18:50:28Z | 91 s |
| 1584 | `00000103ea6ca65bd895da56669b5dc4281a1b7b997407411888acd086206b70` | 18:52:01Z | 93 s |
| 1585 | `000002d8d97840be8a04b9d3d85875e292c6df37abd5231f60b52b31db15257e` | 18:53:33Z | 92 s |
| 1586 | `000001d4bd1f403bf9e6c57cb5bba32d6716cebdaf711903cb5b9259093d51ce` | 18:55:06Z | 93 s |
| 1587 | `000002fa67e4afaae4c198d224368e60745d44165931345fe1c9abc73c06f2f6` | 18:56:52Z | 106 s |

Unlike the 17:37Z roll there is no visible pause. The producer was down 107
seconds, from the maintenance apply at 18:48:39Z to `root-sockets` at
18:50:26Z, which fitted inside one block interval; node B's own restart took
eleven seconds of that. A maintenance window that leaves no gap in the block
times is what this sequence is for.

### The soak

`ark0-soak-rel3-0916`, funding from node A and spending from node B's new
build:

```
2026-09-16T18:58:09Z | 9c3d8d984b2bf04978e6158dac6313be34d3880423d2651d988cc3b506d21526 | ef9cc6d2cfb898ca7791689da2896137f3b0d33ae24fec1d9ed8632c648c445f | 1588/1589 | ok (index 106, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

64, 34 and 33 bytes again. The two patches added since the 32-patch tree change
how a P2MR input's spent output is located when the input names only the
previous transaction, which is a lookup question rather than a witness one, so
unchanged dimensions are the expected result and not merely an acceptable one.

### Observation

```
2026-09-16T19:00:00Z | 1589 | 1589 | 000002e52b922b36 | 000002e52b922b36 | 2 | 2 | 4 | 0 | Running | Running | Running | ok | ok | ready:yes restarts:0 | ready:yes restarts:0 | ready:yes restarts:0
```

### Where this departed from the plan

1. **`build-image.sh` had to be fixed before the image could be imported**, for
   the SIGPIPE reason above. The fix is in the commit that carries this record,
   and the corrected guard then ran and produced node B's rollback reference.
2. **The producer image was not rebuilt.** Its inputs were compared file by
   file against the running image and every one matched, so the condition for
   rebuilding was not met.
3. **The M0.5 count in the tooling's prose was stale again**, at two different
   vintages: twenty in some files and twenty-two in others, against a series of
   twenty-four. Corrected wherever it describes the current series, and left
   alone inside the three dated records, which describe the series as it was on
   the day each was written.

## Executed on 2026-09-17 (the rollback guard replaced by immutable tags)

No workload changed. This entry records a change to the tooling and the
manifests, and the one manual step the cluster still needs before the next
apply.

### Why

`ctr images import` moves a tag onto new content in place. Rebuilding
`p2mr-node:v31.1-p2mr-m05` on 2026-09-16 while `nodeb-0` was running it took
away the only name that pod's image had, and the roll fell back to the `-m0`
build. The answer then was a guard: before importing, ask the cluster which
images are in use and copy those to a second name first.

That guard was rewritten four times and was wrong each time. It compared
manifest digests against config digests, so its "still running" branch could
not fire. It treated any `/` in a reference as meaning the reference was
already registry-qualified, so `rancher/…` never resolved. It read
`ctr images ls` through `grep -q` and `awk … exit`, so on an output larger than
a pipe buffer the producer took SIGPIPE, `pipefail` reported 141, and the
function whose answer was *yes* returned *failure* — in one place that read as
"no pod is using this tag". It filtered pods by `status.phase=Running`, which
omits a Pending pod whose container is running. Each of those was found in
review rather than by the tooling, and each fix was smaller than the next hole.

The question "what is running right now" has no answer that is both complete
and small. So the guard is gone, and with it `--check-guard`, the `-previous`
and `-running-<digest12>` names, and every use of `crictl` in this tooling.

### What replaced it

`build-image.sh` imports under one immutable tag per build:

```
p2mr-node:v31.1-p2mr-m05-<head12>
```

`<head12>` is the first twelve hex digits of the commit its `PROVENANCE.txt`
records, taken from the verified series; an unverified provenance still refuses
to build. The builder image, which has no provenance, is suffixed with the hash
of its Dockerfile. If the tag exists already the script compares digests and
exits 0 on a match and 1 on a difference. It writes no other tag, and reads,
moves and deletes nothing. Its last two lines are the tag and the digest.

Which build a workload runs is now a fact about `ark0/kustomization.yaml`,
whose `images:` block both overlays inherit. The workload files name an image
without a tag, so they are applied through `apply -k` and not `apply -f`.
Rolling and rolling back are one line each, under
[Rolling a workload onto a new build](#rolling-a-workload-onto-a-new-build).

### The initial values, and the one manual step

The three `newTag` values were taken from what the cluster is running today, so
that the first apply of the new manifests is a no-op in content:

| `images:` entry | Tag | containerd manifest digest |
|---|---|---|
| `p2mr-node-m0` | `p2mr-node:v31.1-p2mr-m0-b120da303df8` | `sha256:b120da303df805d13bc52e0ed9ab1f41173f61172f4c2a299421bf7fac66305f` |
| `p2mr-node-m05` | `p2mr-node:v31.1-p2mr-m05-a64bad420d00` | `sha256:a64bad420d00462db66c9ec28477c2df56d036c311a42b2f070a4115ddc266dd` |
| `p2mr-miner` | `p2mr-miner:v31.1-p2mr-ed54f802502c` | `sha256:ed54f802502c0d7324e887b59c16169b2b7ccc41a1629e97a61cd3feecff2e6c` |

Those three tags do not exist on the cluster yet. The content does, under the
old shared names, so the step is three aliases and no rebuild. **Run these
before the next `apply -k`, or the pods will go to `ImagePullBackOff` on tags
containerd does not have.** They were not run as part of this change:

```bash
sudo k3s ctr -n k8s.io images tag --local \
    docker.io/library/p2mr-node:v31.1-p2mr-m0 \
    docker.io/library/p2mr-node:v31.1-p2mr-m0-b120da303df8
sudo k3s ctr -n k8s.io images tag --local \
    docker.io/library/p2mr-node:v31.1-p2mr-m05 \
    docker.io/library/p2mr-node:v31.1-p2mr-m05-a64bad420d00
sudo k3s ctr -n k8s.io images tag --local \
    docker.io/library/p2mr-miner:v31.1-p2mr \
    docker.io/library/p2mr-miner:v31.1-p2mr-ed54f802502c
```

`--local`, and never `--force`. Without it the command goes through
containerd's transfer service, whose image store updates an entry that already
exists, so a command written to create three names can replace three instead
and exit 0 either way. With it, a destination that exists fails and changes
nothing, and the answer to that failure is to compare digests, not to force.
The three above were run at 20:35:50Z in their earlier form, without the flag;
all three destinations were absent, so the result was the same, but that was an
observation about the cluster rather than a property of the command.

Then confirm each new name reports the digest in the table above:

```bash
sudo k3s ctr -n k8s.io images ls \
  | awk '$1 ~ /p2mr-(node|miner):v31\.1-p2mr-.*[0-9a-f]{12}$/ { print $1, $3 }'
```

The match is on `$1` and not on the whole line, and there is no hyphen before
the twelve hex digits. Both matter, and the first version of this command had
neither: `$` anchored past the digest, size and platform columns, so it matched
nothing at all, and `-[0-9a-f]{12}` required a hyphen-separated component
between `v31.1-p2mr-` and the digits, which the producer tag
`v31.1-p2mr-ed54f802502c` does not have. A verification command that silently
matches nothing is worse than no command, because an empty result reads like a
clean one. If this prints fewer than three lines, the aliases are not there.

It also prints `p2mr-node:v31.1-p2mr-m05-running-a97926175af2`, which ends in
twelve hex digits by coincidence of naming. That is the old guard's reference
to the 32-patch build, still node B's way back to it, and it is expected here
until it is pruned.

A tag is content-addressed here, so these add names and change nothing a pod is
using. After them, the first `apply -k` replaces each pod spec's image string
with a tag naming the content that pod is already running. The pods are
recreated, because the string changed; they come back on the same build. Do it
inside the maintenance sequence like any other roll, and expect the tips to be
where they were.

### What this document no longer says

The enumerated table of guard failure branches is gone from here and from
`README.md`, along with the `--check-guard` invocation, because the code it
enumerated is gone. The 2026-09-16 records keep their descriptions of the guard
as it behaved on the day, including the SIGPIPE stall and the rollback
references it wrote; `p2mr-node:v31.1-p2mr-m05-running-a97926175af2` is still on
the cluster and is still node B's way back to the 32-patch build.

## Executed on 2026-09-16 (switch to immutable tags)

This is the manual step the entry above leaves open, carried out on the
cluster. It appears to be dated a day earlier than that entry and is not: every
timestamp in this document is UTC, the cluster read `2026-09-16T20:52Z` while
this was written, and the heading above was dated from a clock ahead of UTC.
Read the two in the order they appear.

The first apply of the pinned manifests. No image was built and no build
changed: this moved every workload's image string from a shared mutable tag to
the immutable tag naming the content it was already running. Carried out
between 20:35Z and 20:50Z. The chain did not move across the switch and no pod
changed what it runs.

### The three aliases

Run at 20:35:50Z, in the form the section above then carried, which did not yet
have `--local`. All three destinations were absent, so the three names were
created and nothing was replaced; the flag was added afterwards to make that a
property of the command rather than of the day. Each new name reports the
digest the table predicts, and each matches the mutable tag it was made from:

| New name | containerd manifest digest | Same digest as |
|---|---|---|
| `p2mr-node:v31.1-p2mr-m0-b120da303df8` | `sha256:b120da303df805d13bc52e0ed9ab1f41173f61172f4c2a299421bf7fac66305f` | `p2mr-node:v31.1-p2mr-m0` |
| `p2mr-node:v31.1-p2mr-m05-a64bad420d00` | `sha256:a64bad420d00462db66c9ec28477c2df56d036c311a42b2f070a4115ddc266dd` | `p2mr-node:v31.1-p2mr-m05` |
| `p2mr-miner:v31.1-p2mr-ed54f802502c` | `sha256:ed54f802502c0d7324e887b59c16169b2b7ccc41a1629e97a61cd3feecff2e6c` | `p2mr-miner:v31.1-p2mr` |

The three `ctr images tag` commands worked. The verification command beside
them did not: it matched nothing, on a cluster where all three aliases existed.
The corrected version is above, with the two reasons. This is the failure mode
worth naming: the aliases were in fact correct, and an empty result from a
check that cannot match looks exactly like an empty result from a check that
found no problem. Every claim in the table above was made with a command that
was tested against a case it should reject.

### What the apply changed

Five image strings and one replica count, and nothing else:

| Workload | From | To |
|---|---|---|
| `nodea` | `p2mr-node:v31.1-p2mr-m0` | `p2mr-node:v31.1-p2mr-m0-b120da303df8` |
| `nodeb` | `p2mr-node:v31.1-p2mr-m05` | `p2mr-node:v31.1-p2mr-m05-a64bad420d00` |
| `ark0-miner` | `p2mr-miner:v31.1-p2mr` | `p2mr-miner:v31.1-p2mr-ed54f802502c` |
| `ark0-observe` | `p2mr-miner:v31.1-p2mr` | `p2mr-miner:v31.1-p2mr-ed54f802502c` |
| `ark0-soak` | `p2mr-miner:v31.1-p2mr` | `p2mr-miner:v31.1-p2mr-ed54f802502c` |

`render-config.sh --from-live` reported `no difference` beforehand, so the node
configuration was not part of this and nothing was applied through it.

### The same content, confirmed per pod

This is the property the switch has to have, and the one worth checking rather
than reasoning about: a new image string, the same bytes underneath.

| Pod | imageID before | imageID after |
|---|---|---|
| `nodea-0` | `sha256:44faa26d7d2980292d402d5d7329f4c8e8699a18c10e3c35e8395fd52c224593` | unchanged |
| `nodeb-0` | `sha256:790785687d86cb9cefbb0993cd729e019b283c3aa726ef3982a17e77219bc606` | unchanged |
| `ark0-miner` | `sha256:356c396122e24adb484500b72e62403dc263bb25df063ce546c24438784dc0c6` | unchanged |

The kubelet keeps reporting the *old* tag in `status.containerStatuses[].image`
even after the switch, because two names now point at one digest and it reports
whichever it resolved. `spec.template.spec.containers[].image` is where the
pinning shows, and all five read the immutable tag. Read the spec for what a
workload is pinned to and the imageID for what it is running; the status image
string answers neither question reliably.

### Before and after

| | frozen, 20:38:26Z, producer at zero | both nodes back, 20:39:18Z | 20:50:13Z |
|---|---|---|---|
| block count, node A | 1651 | 1651 | 1658 |
| block count, node B | 1651 | 1651 | 1658 |
| best hash, both | `0000032a42da83f8658b609bf1e5f8ffa66447d5eff403f15ce84f1da90460cc` | unchanged | `0000031d941424d0068adf7cd98999da5dd711b3e404dfc92ff6e9b4e59a5600` |
| genesis, both | `00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6` | unchanged | unchanged |
| chain tips, each node | 1 `active` at 1651, 3 `invalid` at 127 | 1 `active` at 1651, 3 `invalid` at 127 | — |
| `p2mr`, each node | buried, active, height 1 | buried, active, height 1 | — |
| connections, each node | 2 | 1 | 2 |
| `ark0` wallet on node A | txcount 1683 | — | txcount 1692 |

Both pods were replaced at 20:38:45Z and were Ready twelve seconds later, at
the same height and the same hash, with zero container restarts since. The
`tmr()` differential was checked again against the running pods: node B rejects
a one-leaf tree with the M0.5 explanation, node A does not know the function.
So the switch moved the names and not the builds.

### Blocks after the switch

| height | hash | header time | gap |
|---|---|---|---|
| 1651 | `0000032a42da83f8658b609bf1e5f8ffa66447d5eff403f15ce84f1da90460cc` | 20:37:54Z | the frozen tip |
| 1652 | `000002ca2f05e1301c921aa6b5153b6d171f46987c56262f7fe4fe95dc222813` | 20:39:37Z | 103 s |
| 1653 | `0000002bfd80d20f488a8be8b1a7e0722e58fb870fd357335e4e6da1e2b47f1e` | 20:41:10Z | 93 s |
| 1654 | `000000e44578066b8601951ea3b81b97c3136aa46627dcb4cb2c3470cf3fbbab` | 20:43:22Z | 132 s |
| 1655 | `000000959405c30bee031e4164b6fa4c2244689e8d7955c177c4f870b9002eac` | 20:44:55Z | 93 s |

The producer was down 112 seconds, from 20:37:43Z to the `root-sockets` apply
at 20:39:35Z, and 1652 absorbed it at 103 seconds. The 132 second gap at 1654
is grinding, not a fault: the producer log for that period is five consecutive
`height N <hash>` lines with no retry and no error between them, and the time
to find a nonce is a random variable whose tail looks exactly like this. A
failure would have left `block production failed; retrying in 15s` in the log,
as the 2026-09-16 release roll did.

### The soak

`ark0-soak-immutable-0916`, on the pinned producer tag:

```
2026-09-16T20:47:46Z | 63776840e88d2e15dced7c1e9ab271054bebd01a2c8ac5023d7cbe6482424369 | eaba57c805bcd4f379a2ca3ca3ea878cdcb3ed02ba80628a159795ff3bbc3866 | 1657/1658 | ok (index 107, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

The Job's pod spec names `p2mr-miner:v31.1-p2mr-ed54f802502c`, so the CronJob
inherited the pin without being touched separately.

### Observation

```
2026-09-16T20:50:00Z | 1658 | 1658 | 0000031d941424d0 | 0000031d941424d0 | 2 | 2 | 4 | 0 | Running | Running | Running | ok | ok | ready:yes restarts:0 | ready:yes restarts:0 | ready:yes restarts:0
```

### Where this departed from the plan

1. **The producer was stopped before the apply, not by it.** The maintenance
   overlay declares `replicas: 0`, so scaling to zero first is not undone by
   the apply that follows, and the tip was genuinely frozen before either node
   was replaced. Doing it in one step would have had the producer terminating
   while node A was restarting, which is the race that put a block against an
   unanswering node A at 13:21Z. One extra command buys the frozen reading its
   name claims.
2. **The verification command for the aliases was broken**, as described above.
   Corrected in the same commit as this record.
3. **Nothing else.** `render-config.sh` reported no difference, the apply
   changed five image strings and one replica count, both nodes came back on
   the same tip with the same imageIDs, and the soak passed first time.

### What to prune, and what not to

Nothing was removed. The old mutable tags `p2mr-node:v31.1-p2mr-m0`,
`p2mr-node:v31.1-p2mr-m05` and `p2mr-miner:v31.1-p2mr` still exist and still
name the same content as their immutable aliases, which is what makes the
rollback in this section's instructions work. They are no longer referenced by
any workload. `p2mr-node:v31.1-p2mr-m05-running-a97926175af2` and
`p2mr-node:v31.1-p2mr-m05-previous` are the old guard's names for the 32-patch
build, which is node B's way back one step; `p2mr-miner:v31.1-p2mr-previous`
and `-pre-release` are the same for the producer. None of them should be
removed while it is somebody's way back.

## Executed on 2026-09-22 (retarget spacing roll)

Both nodes moved onto builds that also carry `patches-spacing/`, and both now
run with `-signetpowtargetspacing=90@8064`, so the retargets from height 8064
on measure each period against 90 s per block. Why, with the numbers, is in
`ark0/NETWORK.md`. The option is a consensus rule of this network, which is
why it went onto both nodes in one roll, with the producer stopped, and 1,684
blocks before the first retarget it changes. Node A stays on the consensus
series and node B on the M0.5 series; each gained the one patch. Carried out
between 20:03Z and 20:29Z, following "Rolling a workload onto a new build" and
the maintenance sequence above.

### The builds

| Run | Patch sets | Job | Result |
|---|---|---|---|
| `roll-m0s-0922` | `master spacing`, 11 commits | 20:03:06Z to 20:05:12Z | `test_bitcoin` 736 of 742 passed, 5 skipped; `feature_p2mr_signet`, `feature_p2mr`, `feature_signet`, `tool_signet_miner` and `p2p_segwit` passed |
| `roll-m05s-0922` | `master m05 spacing`, 35 commits | 20:06:46Z to 20:10:52Z | `test_bitcoin` 739 of 745 passed, 5 skipped; the four `wallet_p2mr*` tests, `feature_p2mr`, `feature_p2mr_signet` and `p2p_segwit` passed; the default functional suite passed, 273 tests, 17 skipped |

Both runs reset the reused source clone to `v31.1` before `git am`, and both
trees were identified by patch-id as the series they were asked for. `seed.sh`
published `patches-spacing/` as `spacing` beside the two existing sets. Each
image answers `-version` with v31.1.0 and lists the new option in `-help`.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0` | `p2mr-node:v31.1-p2mr-m0-spacing-b366cab55464`, new | `sha256:0c9e73ad76112ee0237dd2bee50ef3161d28203aee04cd95b640f63459308388` | `sha256:08ffc8f53be01a5330b087c9a8041121da71dded65c01927e74c54d766a8f034` |
| `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-b0cf3ef36747`, new | `sha256:cc1f30bb19f7815ba8038639f8908f2c11e34c0fe8e1e4304e6a1b946f4b440d` | `sha256:68b5624d4d39d931bb33fdfb681f10be4320b06e3f8a8e6cb0fb17a4430300f6` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-ed54f802502c`, unchanged | — | — |
| nothing | `p2mr-node:v31.1-p2mr-m0-b120da303df8`, kept | — | node A's way back, see below |
| nothing | `p2mr-node:v31.1-p2mr-m05-a64bad420d00`, kept | — | node B's way back |

The kubelet's imageIDs were checked against `crictl inspecti` of the two new
tags, and match. The producer image was not rebuilt: it takes each block's
nBits from node A's `getblocktemplate` and grinds with `bitcoin-util`, and
neither step reads the option.

### The sequence

1. **`render-config.sh --from-live`** rendered the template with its one new
   setting. The diff against the live ConfigMap was exactly that setting and
   its three-line comment, once in `nodea.conf` and once in `nodeb.conf`.
   **`kubectl diff -k` of the maintenance overlay** showed exactly three
   changes: the producer's `replicas` from 1 to 0 and the two node images.
2. **The producer was scaled to zero on its own** at 20:14:50Z. Its pod was in
   the middle of a grind and took until 20:15:23Z to terminate; nothing was
   applied before it was gone. The tip was then frozen at 6380 on both nodes.
3. **The rendered ConfigMap was applied, then the maintenance overlay**, at
   20:15:37Z. Both StatefulSets rolled, and both pods were ready at 20:15:51Z.
4. **Both nodes logged** `Signet difficulty retargets against 90 s per block
   from height 8064` at start, and neither logged `Ignoring unknown
   configuration value`, which is what a node without the patch does with the
   same configuration. Both loaded the frozen tip, and the startup retarget
   check found nothing to refuse. `tmr()` still tells the two series apart:
   node A does not know the descriptor function, and node B rejects a one-leaf
   tree with the M0.5 explanation.
5. **The ordinary overlay**, whose diff was only the producer's `replicas` from
   0 to 1, started the producer at 20:16:55Z.

### Before and after

| | 20:08:23Z, health check | 20:14:53Z, frozen | 20:16:23Z, both nodes on the new images | 20:21:09Z |
|---|---|---|---|---|
| block count, both nodes | 6377 | 6380 | 6380 | 6381 |
| best hash, both | `0000002939db40f44212366d5e5221b78dc018c7112161f7d7d8bdf41238b7df` | `0000001558b52849a1f1628b3d223486ad136062bad860218d912ec8e015c823` | the frozen one | `0000001f32200b22205d653b3efa1092925da71388c168b4b68c360cad8d05e3` |
| nBits at the tip | `1d377ac0` | `1d377ac0` | `1d377ac0` | `1d377ac0` |
| chain tips, each node | 1 `active`, 3 `invalid` at 127 | same | same | same |
| `p2mr`, each node | buried, active, height 1 | same | same | same |
| connections, each node | 2 | 2 | 1 | 2 |
| `ark0` wallet txcount on node A | 6451 | 6454 | 6454 | 6455 |

Nothing about the chain moved during the window: both nodes loaded the frozen
tip hash for hash, and the difficulty at the tip is unchanged, as it has to be,
because the option changes nothing below height 8064. The single connection
at 20:16:23Z is the half of the pair that had re-established by then.

### Blocks after the roll

Header times from node A, which are the producer's own.

| height | hash | header time | gap |
|---|---|---|---|
| 6380 | `0000001558b52849a1f1628b3d223486ad136062bad860218d912ec8e015c823` | 20:12:17Z | the frozen tip |
| 6381 | `0000001f32200b22205d653b3efa1092925da71388c168b4b68c360cad8d05e3` | 20:17:12Z | 295 s |
| 6382 | `00000033f7988a3967e8b708a032891c1fcf8fe94c0e56df4e5c6ac090522afa` | 20:21:20Z | 248 s |
| 6383 | `00000024242c8c57975d1cd57e8d279fdaa9b0c576ad48a6feb146fdc1c85ea2` | 20:23:13Z | 113 s |
| 6384 | `0000002861556eee5c69374b0cc1ca74f3ebf3466cf32a32fa414d3a441162ec` | 20:24:48Z | 95 s |

The 295 s gap contains the window: the producer was stopped from 20:14:50Z to
20:16:55Z, block 6381's header time is when the restarted producer took its
template, and its grind finished at 20:19:50Z. The gaps after it are the
current difficulty's, whose average over 6048 to 6295 was 168.4 s. Node B
carried the same height and hash at every reading.

### The soak

`soak-roll-0922`, funding from node A and spending from node B, both on the new
builds:

```
2026-09-22T20:25:46Z | 5fe8d35f35c3e94182af5dffc57b1363bb053e8b0525f0c63fb012a8c99cefa5 | 1f823b24b3e52cc53494d3c1d0a81566d63c441ea2ec9f43762653785e597fb6 | 6385/6386 | ok (index 134, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

The job finished at 20:29:10Z, the last step of the roll. A manual observe run
at 20:25:42Z read 6384 on both nodes with the same tip, two connections each,
and both RPC checks `ok`.

### Where this departed from the plan

Neither build used `FRESH_CLONE=1`, which step 2 gives node B's build and
`contrib/k3s/README.md` asks of every build whose image is deployed. Both
reused the source clone on the volume: the tree was reset to `v31.1` before
`git am`, it was clean, and its patch-ids matched the requested series, which
is what `series verified: yes` records. That does not show that the bytes the
compiler read were the ones the check saw, so both series were built again
afterwards from a fresh clone with the same tests, as `fresh-m0s-0922` and
`fresh-m05s-0922`. Both passed with the roll builds' counts, and all five
binaries of each came out byte for byte the same as the roll build's; the
`bitcoind` each node runs hashes to its roll build's:

| Series | `bitcoind` SHA-256 of the roll build | fresh clone | running |
|---|---|---|---|
| `master spacing` | `b2114341dce0a549b183c873bbfcb7f1c3fb57fc43fcb9e883b53753871f4635` | the same | `nodea-0`, the same |
| `master m05 spacing` | `03289079d911ba173ad993b6eb986ad47c59fd4cb5dbbf372061cd7db3fbaa65` | the same | `nodeb-0`, the same |

The two fresh builds were not imported as images. Like every build that passes,
each published its binaries to `/work/imgctx/node/bin`, so that context now
holds the second one's: node B's binaries, under a `PROVENANCE.txt` naming
`fresh-m05s-0922`.

### What this roll does not show yet

The option changes nothing until the retarget at 8064, expected around
2026-09-26 at the current spacing. What to check then, on both nodes: that the
header of block 8064 carries the nBits the 90 s rule gives, which is block
8063's target multiplied by the time from block 6048 to block 8063 over
181,440 s, with the usual clamp; that both nodes hold 8064 on their active
chain, with no `invalid` tip at that height; and that the spacing falls over
the period that follows.

### Rolling back this roll

Below height 8064 the roll is fully reversible, because the two rules agree on
every block below it. Stop the producer, set the two node pins back to
`p2mr-node:v31.1-p2mr-m0-b120da303df8` and
`p2mr-node:v31.1-p2mr-m05-a64bad420d00`, apply the maintenance overlay, and
start the producer. The configuration line may stay, since an older bitcoind
ignores it with a warning, or be removed by rendering a copy of the template
with the line deleted.

From height 8064 on there is no rollback in that sense. A node on the old rule
that syncs the chain rejects block 8064, and one rolled back onto an existing
block index keeps the blocks it has but rejects the next retarget whose
difficulty the two rules set differently. The option has to stay on both
nodes.

## Executed on 2026-09-23 (the producer image gains CA certificates, for alerts)

On 2026-09-21 a reboot left the observe and soak jobs failing for 36 hours
before anyone noticed. `ark0/README.md`, "Alerts", describes what reports such
a failure now: `alert.py`, run by the observe job, posts to an HTTPS webhook.
The observe job runs the producer image, and that image had no CA
certificates, so every HTTPS request from it that relied on the system's trust
store failed certificate verification. (The probe's call to the API server
names its own CA and was not affected.)
`Dockerfile.miner` now installs `ca-certificates`, and the producer, the probe
and the soak job moved onto the rebuilt image. Carried out between 02:12Z and
02:15Z, following the maintenance sequence above; the two nodes were not
touched.

### The build

`stage-miner.sh` staged the binaries of `fresh-m05s-0922`, the last passing
build on the volume (`master m05 spacing`, see the 2026-09-22 record), and
`build-image.sh miner` built and imported the image:

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-d3ac79467cea`, new | `sha256:e5001ed79a525e3e5dc6676709f9fcc42f515d9ac2dbeb9fca4229915ee98841` | `sha256:4e68de3905cfc1190a8d29b49e698aacbd2dff5d0d0ab7685d9b9956fd3eb19f` |
| nothing | `p2mr-miner:v31.1-p2mr-ed54f802502c`, kept | — | the producer's way back |

Checked in a throwaway pod before any workload used it: `bitcoin-cli` and
`bitcoin-util` answer v31.1.0, and `/etc/ssl/certs/ca-certificates.crt` is
there. `ark0.py`, `miner_loop.sh` and the entry point hash the same as in the
image it replaces, and so do the upstream miner and `test_framework` taken as
a set, so the only change to what the producer runs is its two CLI binaries,
now from the spacing build. The `ARK0_*` environment is unchanged, and an
HTTPS request to the webhook's host succeeds.

### The sequence

1. **`kubectl diff -k` of the maintenance overlay** showed four objects: the
   producer's `replicas` from 1 to 0 and its image, the image of both
   CronJobs, the `alert` volume on `ark0-observe`, and `alert.py` with the
   corrected `observe.sh` in `ark0-observe-script`.
2. **The producer was scaled to zero on its own** at 02:13:03Z and was gone at
   02:13:34Z. Both nodes held 6506,
   `00000010fa63e007f047fbdbe3f00f27909b84774c0c7d5e5aa11c3c002f020a`.
3. **The maintenance overlay** at 02:13:46Z. The two StatefulSets printed
   `configured`, as they do for a rewritten annotation; their generation and
   revision did not move, and both node pods kept their start times of
   2026-09-22 20:15Z and zero restarts.
4. **The ordinary overlay** at 02:14:01Z started the producer on the new
   image. Its first `getblocktemplate` was refused, as a new pod's connections
   are for about two seconds until the policy sets list its address
   (`ark0/README.md`, "Network isolation"); the loop retried after 15 s, and
   block 6507,
   `0000001d16f9a5a2cae66c056bd2f33b85f418c48a2499dea4346746bc8b5fec`, has a
   header time of 02:14:18Z. Node B carried the same tip.

### Checks after the roll

A manual observe run at 02:14:52Z wrote a well-formed line: 6507 on both
nodes, the same tip, both RPC checks `ok`, three pods ready. `alert.py`, with
nothing to report, sent nothing. The Secret `ark0-alert` was created by hand
from an existing Slack incoming webhook, and a Job running `alert.py --test`
at 02:14:56Z posted its one line. The first scheduled soak on the new image
is the one at 06:00Z.

Review then changed `alert.py` six times: no path prints the webhook, only
a post that went through is recorded and the state it leaves is written before
the post, a missing `soak.log` is reported, the state file is validated before
use, runs take a lock so that a Job made by hand cannot interleave with a
scheduled one, a run that cannot take the lock keeps no state, a volume that
cannot be written no longer stops the alert, a failure of the evaluation
itself is posted, and a diagnostic that cannot be written changes nothing.
The ConfigMap was re-applied at 02:45Z, 03:01:49Z, 03:19:26Z, 03:26:41Z,
03:34:35Z and 03:41:41Z; each time `kubectl diff` showed that object alone,
and the nodes and the producer kept their pods. Two manual observe runs
started together at 03:19:27Z both wrote a well-formed line, 6530 on both
nodes, and sent nothing, and so did one at 03:41:46Z, at 6537.

### Rolling back this roll

Set `p2mr-miner` back to `p2mr-miner:v31.1-p2mr-ed54f802502c` and follow the
maintenance sequence. The producer and the soak job then run as before. The
observe job still runs `alert.py`, whose posts would then fail certificate
verification and be retried every run, so if alerts are not wanted either,
revert `60-observe.yaml` as well, or delete the Secret, which leaves
`alert.py` printing rather than posting.

## Executed on 2026-09-23 (a heartbeat from outside the cluster)

The alerts of the previous record cannot report their own absence: with the
host or the cluster down, or the observe CronJob not running, nothing runs
`alert.py`. A run that gets to the end now fetches a heartbeat URL, and a
check on healthchecks.io, which expects a fetch every ten minutes and allows
30 minutes' grace, reports through a Slack webhook of its own when the
fetches stop (`ark0/README.md`, "Alerts"). A test notification through that
webhook was delivered before anything in the cluster changed.

The scenario tests, eleven of them new for the heartbeat, pass on Windows
with a stand-in for `fcntl` (64) and on Linux in the producer image with the
real one (63), where they also read the current logs: 394 observations, no
problems.

1. **`kubectl diff -k` of the ordinary overlay** showed two objects: `alert.py`
   in `ark0-observe-script`, and the `heartbeat-url` item on the `alert`
   volume of `ark0-observe`. Applied at 04:30:10Z. The two StatefulSets
   printed `configured`, and the node and producer pods kept their start
   times and zero restarts.
2. **Before the Secret had the key**, the scheduled run at 04:40Z started
   without a mount error, wrote a well-formed line at 6559 and printed no
   heartbeat line: an item naming a key that an optional Secret lacks is left
   out of the volume.
3. **The key was added** to `ark0-alert` at 04:42:00Z with `kubectl patch`,
   the patch read from standard input, so the URL was on no command line and
   in no file on the host. The stored value was compared by its hash with the
   copy it came from.
4. **The scheduled run at 04:50Z** printed `alert: heartbeat sent`, and the
   check went from `new` to `up`, with its one ping at 04:50:02Z.
5. **Review** asked that what bounds the fetch be stated: the timeout bounds
   each network step, the Job's deadline the whole fetch. The ConfigMap with
   that docstring was applied at 04:50:29Z, again that object alone, with
   the pods unchanged. The scheduled run at 05:00Z, the first to use it,
   sent the check its second ping.

### Rolling back

Remove the `heartbeat-url` key from the Secret, or revert `60-observe.yaml`.
Pause the check first, or it reports the silence about 40 minutes later.

## Executed on 2026-09-25 (M1 roll)

Both nodes moved onto one build that also carries `patches-m1/`: `OP_CHECKMLDSA44`, an experimental
ML-DSA-44 signature check in executed P2MR leaves, a buried deployment `p2mr_mldsa44` that applies
from height 8600 on this network only (`ARK0_MLDSA44_HEIGHT` in the series, `ark0/NETWORK.md` "Rule
change at height 8600 (M1)"). Node A now runs the M0.5 wallet series too: both nodes carry the same
consensus code, all of the series' test evidence is on this build, and M0.5 had run on node B since
2026-09-16. Both nodes also gained `discover=0` (`10-configmap.yaml`). Carried out between 00:01Z and
00:18Z, following "Rolling a workload onto a new build" and the maintenance sequence above, with the
producer stopped once more afterwards for one demonstration block.

### The builds

| Run | Patch sets | Result |
|---|---|---|
| `m1-h8600-0924a` | `master m05 spacing m1`, 48 commits, fresh clone | every test passed, `series UNVERIFIED`: see below |
| `m1-h8600-0924b` | the same, fresh clone | `series ok`, 48 commits; `test_bitcoin` 744 of 750 passed, 1 passed with warnings, 5 skipped; 13 P2MR and neighbouring functional scripts passed (14 runs: `rpc_blockchain.py` with v1 and v2 transport), among them `feature_p2mr_mldsa44`, `feature_p2mr_signet`, `feature_signet`, `tool_signet_miner`, the four `wallet_p2mr*`; the default functional suite passed, 274 tests, 17 skipped |
| `m1-repro-cold-0925` | the same, fresh clone, empty compiler cache (2026-09-25, after the roll) | `series ok`, 48 commits; `test_bitcoin` as above; `feature_p2mr_mldsa44` and `feature_p2mr` passed; the five binaries are those of `m1-h8600-0924b`, byte for byte |
| `m1-pub-cold-0927` | the same from the files published in this repository (patch 0040 reworded, below), fresh clone, empty compiler cache (2026-09-27) | checksums and `series ok`, 48 commits; `test_bitcoin` as above; `feature_p2mr_mldsa44` and `feature_p2mr` passed; the five binaries are those of `m1-h8600-0924b`, byte for byte |

The first run failed nothing but the series check. Patch 0046 adds a binary file
(`src/bench/data/p2mr_mldsa44_spends.raw`), and for a binary diff `git patch-id` hashes the object
ids on the diff's `index` line, which `format-patch` writes in full and a plain `git show` abbreviates,
so the tree's patch-id of that commit never matched its own file. `build.sh` now takes the tree's
patch-ids from `git show --binary`; text diffs are unaffected, since patch-id ignores their `index`
lines.

The five binaries of the first two runs are byte for byte the same, but that alone shows little: the
second run found all 487 of its compilations in the compiler cache that the first had filled. The
third run repeated the second with `/work/ccache` moved aside, so that every one of the 487 was
compiled (its cache log shows no hit), and it produced the same five binaries, as did the fourth,
from the published files and again with no cache hit; `bitcoind` hashes to
`02548ece2c34d69f5f3221cf895049aa67884d42eeb36f0f3ca4c0d5700c95ba`. `USE_CCACHE=0` would not have
done this. The Job sets `CCACHE_DIR` in any case, and Core's own build uses ccache whenever it finds
it; turning that off with `-DWITH_CCACHE=OFF` also drops `-fmacro-prefix-map` from the compiler flags,
which changes the binaries. The cache was put back afterwards, and so were `/work/out/bin` and
`/work/imgctx/node`, with the second run's binaries and provenance.

Two things about reproducing these binaries elsewhere. The applied commits differ from run to run,
since `git am` stamps each with the time it ran, so the `head` in `PROVENANCE.txt` and the suffix of the
image tag name one run and cannot be reproduced; the binaries do not contain them. And the binaries do
contain the build path, `/work/src`, in the debug information of libsecp256k1, so a rebuild matches
byte for byte only at that path.

The `patches-m1/` published in this repository differs from the files these runs applied in the
message of patch 0040 only. That message still said the height was not set, which stopped being true
when it was; the reworded commit has the same patch-id and the series the same tree, and the
checksums in `SHA256SUMS-m1` are those of the published files.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-369f88ce867e`, new | `sha256:1f18537509dc35325133f51f78215f484d06ee43643aa6bd40c473638d0a94d8` | `sha256:384ad29c6a3bb524fa0a041bb9525605a7b6c04373c49de255d599b27ffb8e93` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-d3ac79467cea`, unchanged | — | — |
| nothing | `p2mr-node:v31.1-p2mr-m0-spacing-b366cab55464`, kept | — | node A's way back |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-b0cf3ef36747`, kept | — | node B's way back |

Before the roll the image was started once on an empty data directory with the Ark-0 challenge: it
logged the three rule lines below and reported `p2mr_mldsa44` buried at 8600, not active.

### The sequence

1. **`render-config.sh --from-live`**: the diff against the live ConfigMap was `discover=0` and its
   comment, once in each configuration. **`kubectl diff -k` of the maintenance overlay**: the
   producer's `replicas` from 1 to 0 and the two node images, nothing else.
2. **The producer was scaled to zero on its own** at 00:01:48Z and was gone at 00:02:21Z. The tip was
   frozen at 7475 on both nodes.
3. **The rendered ConfigMap, then the maintenance overlay**, at 00:02:30Z. Both pods started at
   00:02:35Z and were ready at 00:02:46Z.
4. **Checks on the frozen tip**, both nodes: `imageID` equal to the image's id above; the log lines
   `Signet difficulty retargets against 90 s per block from height 8064`, `P2MR consensus rules active
   from height 1`, `P2MR ML-DSA-44 rules active from height 8600`, `Config file arg: [signet]
   discover="0"`, and no `Ignoring unknown configuration value`; `getdeploymentinfo` `p2mr` buried,
   height 1, active, and `p2mr_mldsa44` buried, height 8600, not active; chain tips unchanged (one
   `active`, three `invalid` at 127); `localaddresses` empty; the public node connected by name; node
   A's wallet `ark0` loaded.
5. **The ordinary overlay** started the producer at 00:03:17Z. The node pods did not roll again.

### Before and after

| | 00:01:36Z | 00:02:54Z, both nodes on the new image | after block 7477 |
|---|---|---|---|
| block count, both nodes | 7475 | 7475 | 7477 |
| best hash, both | `000000240b903cdfe0d03266836a40d33bcd47a9bc9aa822f8325a9e1471eac5` | the same | `0000000fa01690cb6936e59daca734200ec0bd930f21138f22d9d9472d08c585` |
| connections, each node | 3 | 2 | 3 |

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 7475 | `000000240b903cdfe0d03266836a40d33bcd47a9bc9aa822f8325a9e1471eac5` | 23:59:50Z (09-24) | the frozen tip |
| 7476 | `000000052036c1ed699f57705957cd336ce5d4ded50636901a38aaac37f8fc1d` | 00:03:32Z | the first block node A signed with the M0.5 wallet code |
| 7477 | `0000000fa01690cb6936e59daca734200ec0bd930f21138f22d9d9472d08c585` | 00:05:33Z | |

Node B carried the same height and hash at every reading.

### The soak

`soak-roll-0925`, funding from node A and spending from node B, both on the new build:

```
2026-09-25T00:06:17Z | f62d1f496487e7566683af8d8b2cedeab196e0b412b0aa1a5348c3f063dc0d81 | 6430696952ff006965d3c9786a7802445431017050e023dedc0fd80bd1cd6e3d | 7478/7479 | ok (index 143, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

### The two external nodes

Both moved onto the same `bitcoind` and `bitcoin-cli` (hashes checked against the build, `ldd`
resolved on Debian 13); the previous binaries are kept beside them as `*.m0-spacing`. The public node
at 00:13:26Z, the relay at 00:14:17Z: each logged the three rule lines, reported `p2mr_mldsa44` at 8600,
and followed the tip. The public node's three peers are the two cluster nodes and the relay, all
inbound with `noban`. The explorer's settings gained `MLDSA44_HEIGHT=8600` after its node had moved.

### A block below the height

A spend that executes the opcode with an invalid signature is valid below 8600, where the byte is still
`OP_SUCCESS240`, and no node relays it (`mempool-script-verify-flag-failed (OP_SUCCESSx reserved for
soft-fork upgrades)` on both nodes; before the roll both answered `bad-witness-nonstandard`). To show
that on the chain, two template outputs of test keys were funded the day before, at 7278
(`bb7be821d552491aaa89111b22b8e6acbd07c7bb3ceefeeb173d44a000e516b9`, outputs 0 and 2), and with the
producer stopped from 00:15:54Z to 00:17:20Z a block was assembled from a one-off pod of the producer
image, holding a spend of output 0 with one bit of its ML-DSA-44 signature flipped:

| height | hash | spend |
|---|---|---|
| 7481 | `0000000d5b3e0b1524c593d31bba696c383dd6d19958be2225c430908592e220` | `7cbbe7f3d6d7a0f752b39b8d85fa4f803e3176d4839995df92abf775450dae40` |

Node A accepted it, node B already had it when it was submitted there (`duplicate`), and both external
nodes hold it at 7481. Output 2 is kept for the other half: from 8600 on, a block holding a spend of it
with an invalid signature has to be refused by every node, and a spend with a valid one relayed.

### What this roll does not show yet

The rule does nothing until height 8600, expected on 2026-09-26 or early 2026-09-27 (UTC). What to
check then, on all four nodes: `getdeploymentinfo` shows `p2mr_mldsa44` active; a block with an invalid
ML-DSA-44 spend is refused for a script failure; a valid spend is relayed and mined. The retarget at
8064 comes first and is checked as the 2026-09-22 record describes.

### Rolling back this roll

Below height 8600 the roll is fully reversible, because M1 changes nothing there. Stop the producer,
set the two node pins back to `p2mr-node:v31.1-p2mr-m0-spacing-b366cab55464` and
`p2mr-node:v31.1-p2mr-m05-spacing-b0cf3ef36747`, apply the maintenance overlay, and start the producer;
`discover=0` may stay, both old builds know it. The external nodes get their `*.m0-spacing` binaries
back the same way.

From 8600 on, a node rolled back stops enforcing the rule but keeps following the chain. If it is node
A, its own policy still keeps every spend that executes the byte out of its mempool and templates, so
the likely result is that such spends stop being mined; a block the other nodes refuse needs a
non-standard transaction to reach node A's template. Both results are reasons not to roll node A back
alone after 8600.

## Executed on 2026-09-26 and 2026-09-27 (the retarget at 8064, M1 active at 8600)

Nothing was rolled; this records what the two earlier sections left to be shown.

### The retarget at 8064

Block 8064, `000000471b85a422db9f1d1be893acb4ca5f3fc594beaa01b739c643effcfee5`, came at
04:41:49Z on 2026-09-26. Blocks 6048 to 8063 had taken 346,241 s against the 181,440 s of 2016 blocks
at 90 s, so the rule of 2026-09-22 set its `nBits` to `1d69df08`, from `1d377ac0`: the target 1.91
times larger, the difficulty from 0.0180 to 0.0094. Both nodes, the public node and the relay hold that
block with that `nBits`, and none of them then had a tip other than the active one at 8063 or above. The
same check, run on the retargets at 2016, 4032 and 6048 under the 600 s rule, matched all three. From
8064 to 8600 blocks came 127.2 s apart on average.

### The host restarted

At 20:10Z on 2026-09-26 the cluster host restarted without shutting down: its journal stops in the
middle of ordinary activity, and the next boot follows two minutes later. Both nodes and the producer
started again on their own and went on from the tip; the chain lost nothing. The scratch directory the
roll had used on the host was gone afterwards, so the demonstrations below ran from copies kept
elsewhere.

### M1 active at 8600

Block 8600, `0000001d55f182b7fe90f69a6ed37e21169d99607416184d8fffee7a01afff95`, came at 23:38:02Z.
From then on all four nodes report `p2mr_mldsa44` as buried, active from height 8600, and
`P2MR_MLDSA44` among the script flags of the next block.

### A block above the height

Output 2 of `bb7be821d552491aaa89111b22b8e6acbd07c7bb3ceefeeb173d44a000e516b9`, kept for this, was
spent with one bit of its ML-DSA-44 signature flipped, in a block made from a one-off pod of the
producer image while the producer was stopped with `kubectl scale`:

| height | hash | |
|---|---|---|
| 8712 | `00000029f45b9b5714862743e024fbd0956ddfd9717494225aef50a0c79d57b3` | first attempt, refused by nodes A and B |
| 8714 | `00000054a2b26fd2cfb2d4ab0a271b619ec0ba382c2216ce85e4b88ac1841182` | refused by all four nodes; `ark0/evidence/m1_badblock_mldsa44.hex` |

Every node that validated either block logged `block-script-verify-flag-failed (Invalid ML-DSA-44
signature)` for input 0 of `467300d5b4bfdcf94c9f2127b59dd5e71829228f3ab9ab9dbdc06de0dcd191db`, and no
tip moved. The first attempt stopped halfway. Node A relays a block whose proof of work checks out
before it has validated it (BIP 152 allows that), so node B refused the block from that relay and
answered the demonstration's own `submitblock` with `duplicate-invalid`; the demonstration expected
the script failure itself, stopped there, and started the producer again before the block could go to
the public node and the relay. The second attempt accepted `duplicate-invalid` from a node whose chain
tips list the block as invalid, and went on: node A and the public node refused it when it was
submitted, node B and the relay when a peer relayed it to them. The producer was stopped for about one
minute and about one and a half.

Then the same spend with a valid signature (wtxid
`f60d33f0e8f35e33f659059266e6f190378c9ee5b0c8ae3e9e63b546295288b7`) was sent to the public node at
03:38:47Z. It reached the mempools of both nodes and of the relay within 20 seconds and was mined at
8715, `0000004813f99aa8205b33255208fd9191d989fbe6b2efd9f58aadac17a4e481`. The explorer shows the spend
as one whose signature the nodes that enforce the rule checked.

A new node, started on an empty data directory in the cluster and synced from the public node, refused
the block at 8714 the same way once `invalidateblock` had put its tip back at 8713, and returned to the
tip with `reconsiderblock`. `ark0/NETWORK.md` gives those three commands.

## Executed on 2026-09-28 (the network moves to another host)

The two nodes, the producer, the observe and soak jobs and the build namespace moved to a cluster on a
host dedicated to this work. The cluster they left had restarted twice without shutting down
(2026-09-21 and 2026-09-26) and is shared with unrelated workloads.

### What changed, and what did not

- **The same builds.** The three images were exported from the old cluster's containerd and imported
  on the new one, and the manifest digests are the ones recorded above: `sha256:1f18537509dc…` for
  both nodes, `sha256:e5001ed79a52…` for the producer, the probe and the soak job. The kubelet
  reports the same image ids as before, `sha256:384ad29c6a3b…` for the nodes and
  `sha256:4e68de3905cf…` for the producer.
- **The same configuration and credentials.** `ark0-conf` and the three Secrets were copied object by
  object and compared key by key by hash: eight keys, all equal. The new cluster's `spec.podCIDR` is
  the same `/24`, so `rpcallowip` did not change.
- **The same chain.** The data directories were copied with both nodes stopped; see the sequence.
- **No root workaround.** The new host carries no cgroup BPF program that refuses sockets to uid
  10000: a pod running as uid 10000 opened TCP connections to the internet and to the API server, the
  check in `overlays/root-sockets/README.md`. So the new cluster runs the base, unprivileged: every
  workload as uid 10000, with `runAsNonRoot`, `fsGroup` and the seccomp profile back, and the volumes
  owned by `10000:10000`. Maintenance uses `overlays/maintenance`, the base with the producer declared
  at zero, where it used `overlays/root-sockets-maintenance`.
- **Secrets encrypted at rest** on the new cluster (k3s `secrets-encryption`). Nothing in the
  manifests depends on it.

### The sequence

All times UTC.

1. **Ahead of the stop.** The namespace, `ark0-conf`, the three Secrets and the three volumes
   (`data-nodea-0`, `data-nodeb-0` and `ark0-observe`) were created on the new cluster, the volumes
   bound by a helper pod, and `kubectl apply --dry-run=server -k contrib/k3s/overlays/maintenance`
   passed. The public node's configuration gained a `noban` whitelist entry for the new host's
   address, as it had one for the old cluster's, and the public node was restarted at about 16:31;
   the old cluster's nodes and the relay were connected again within 20 seconds. The heartbeat check
   that the observe job pings was paused.
2. **16:34:03.** Both CronJobs suspended on the old cluster, then the producer scaled to zero on its
   own. It was gone at 16:34:35. The frozen tip, on both nodes: 9763,
   `0000006246c9b209965b66e0cc22b7556e72176e8e8523d87fdbf5b1db45984e`, both mempools empty.
3. **16:34:37.** Both nodes scaled to zero. They were gone at 16:34:44 and neither left a
   `bitcoind.pid` behind: clean stops.
4. **16:35:06.** The three volumes packed, each with the sha256 of every file in it (`.cookie` and
   `.lock` left out, as in step 4 of the first move): node A 30 files, node B 34, the observation
   volume 4. Unpacked on the new host, chowned to `10000:10000` and hashed again: all 68 equal.
5. **16:36:43.** The maintenance overlay applied on the new cluster and both CronJobs suspended there
   at once. Both nodes were ready at 16:37:27. On both: the frozen tip and the genesis hash as above;
   the chain tips as before, one `active` and the invalid blocks at 127, 8712 and 8714; node A's
   wallet `ark0` loaded with the same transaction count and key pool; `p2mr` active from 1 and
   `p2mr_mldsa44` from 8600; `localaddresses` empty; each node connected to the other and, by name, to
   the public node.
6. **16:38.** The producer scaled to one. Its first `getblocktemplate` was refused, for the reason
   `ark0/README.md` gives for a new pod; the loop retried 15 seconds later and mined 9764. The one
   transaction in the public node's mempool was in node A's too, so nothing had to be broadcast again.
7. **16:45:02.** With the CronJobs resumed, the first observe run on the new cluster wrote a
   well-formed line at 9767, both nodes on the same tip and three pods ready, and fetched the
   heartbeat; the paused check resumed on that ping.

Once 9764 was on the public node and the relay, the old cluster's producer Deployment, the two
StatefulSets, both CronJobs and the three Secrets were deleted. Its three volumes and the two
Services are still there. Without the Secrets none of the workloads could start again.

### Before and after

| | old cluster, 16:34:35 | new cluster, 16:37:56 | 16:45:02 |
|---|---|---|---|
| block count, both nodes | 9763 | 9763 | 9767 |
| best hash, both | `0000006246c9b209…db45984e` | the same | `000000142e4a7537…368a3793` |
| wallet `ark0` on node A | txcount 9891, key pool 4000 | the same | |
| workloads run as | uid 0 | uid 10000 | uid 10000 |

### Blocks after the move

| height | hash | header time | |
|---|---|---|---|
| 9763 | `0000006246c9b209965b66e0cc22b7556e72176e8e8523d87fdbf5b1db45984e` | 16:32:20 | the frozen tip |
| 9764 | `0000004cb59519ffecdd9d53df4fc47ba22d1698cbc7c61e71f233e02a1dc818` | 16:38:34 | the first block from the new cluster |
| 9765 | `000000307215813b9c6c720f3db56a3e39d28e4061185c42b14b2124e67e8e9d` | 16:40:08 | |

The public node and the relay held 9764 with that hash.

### Checks on the new cluster

- **Network isolation.** The probe in `ark0/README.md`, from a pod in another namespace against node
  A's RPC port, read `0/0/1`, and kube-router's rules on the node name all three policies.
- **The soak.** A soak run started by hand at 16:57 funded and spent from P2MR in blocks 9775 and
  9776: `ok (index 159, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)`. Node B loads its
  wallet itself, as it did on the old cluster.
- **A restart.** The host was restarted once, at 17:02. Both nodes and the producer came back on
  their own: 9776 came at 17:00:32, and 9777,
  `0000004e4f33455d561a46ceda2f34f87505f41e04e607e5e10be3a28dc592bb`, at 17:04:29.
- **The build.** The build namespace was set up the same way (`namespace.yaml`, `pvc.yaml`,
  `shell.yaml`, the builder image imported with its digest) and seeded from the published tree at
  `5677973`. A cold build of `master m05 spacing m1` from a fresh clone, with the unit tests and the
  two P2MR functional scripts, produced five binaries that are byte for byte those of the cold build
  of 2026-09-27; `bitcoind` hashes to `02548ece…`, the binary both nodes run. The
  head commit differs from run to run because `git am` records when it ran; the binaries do not.

### Rolling back

The same move in the other direction, with the same care about producers: exactly one may run at any
moment. Stop the producer on the new cluster and apply `overlays/maintenance`; stop both nodes; copy
the three volumes back into the old cluster's claims, chowned to `0:0` for `root-sockets`; create the
three Secrets there again from the new cluster's copies; apply `root-sockets-maintenance`, check the
tip, and start the producer.

## Executed on 2026-09-30 (M2 roll)

Both nodes moved onto one build that also carries `patches-m2/`: from height 20000 every block needs an
ML-DSA-44 signature by one fixed key, in the coinbase output that holds the witness commitment, next to
the signet solution (`ARK0_PQ_BLOCK_HEIGHT` and `ARK0_PQ_BLOCK_PUBKEY` in the series, `ark0/NETWORK.md`
"Rule change at height 20000 (M2)"). The producer moved onto an image whose `ark0.py` signs every block
with that key from height 18000, from the Secret `ark0-pq-signer`, and refuses to mine an Ark-0 block
without it; node A's templates reserve 16000 weight units for the coinbase (`10-configmap.yaml`).
Carried out between 12:56 and 13:03 UTC, following "Rolling a workload onto a new build" and the
maintenance sequence above, with `overlays/maintenance` and the base, as on this cluster since
2026-09-28.

### The builds

| Run | Patch sets | Result |
|---|---|---|
| `de1-m2-0929j` | `master m05 spacing m1 m2`, 53 commits, the existing clone | `series ok`; `test_bitcoin` 750 of 756 passed, 1 passed with warnings, 5 skipped; 7 P2MR and signet functional scripts passed (`feature_signet_pqblock`, `feature_signet`, `feature_p2mr`, `feature_p2mr_mldsa44`, `feature_p2mr_signet`, `wallet_p2mr_signet`, `tool_signet_miner`); the default functional suite passed, 275 tests, 17 skipped |
| `m2-repro-cold-0929` | the same from the files published in this repository, fresh clone, empty compiler cache (2026-09-29) | checksums and `series ok`, 53 commits; `test_bitcoin` as above; `feature_signet_pqblock` and `feature_p2mr_mldsa44` passed; none of the 488 compilations found in the cache; the five binaries are those of `de1-m2-0929j`, byte for byte |

`bitcoind` hashes to `1dcb70773d4a4882fb1dfba2ef2126b5789ad9e5b76a87bec998a7098ce76684`. The cold run
was made the way the M1 record above describes, with `/work/ccache` moved aside; the cache, and
`/work/out/bin` and `/work/imgctx/node` with the release run's binaries and provenance, were put back
afterwards.

### Before the roll

- **The live chain on the new build.** A node of the new image, started on 2026-09-29 on an empty
  data directory outside the network's namespace, with `-debug=validation` and `connect=` to the public
  node only, synced the chain from height 1 and kept following it. It logged the M2 rule line with the
  key's SHA256. Shortly before the roll it was at 11180 with the same hash as both nodes; its log held
  one `CheckSignetPQBlock` verdict per block hash, all "absent or not in the required form", and no
  refused block.
- **The producer image on a staging signet.** The staging signet of this candidate (`ark0-m2a`, rule
  from height 300, signatures from 200) ran the new producer image from height 757 on: 1,671 blocks
  up to 2427, counted before the roll, with one failed attempt (its first, which could not connect to
  the node's RPC). Checked before the roll: its three nodes on one tip; both M2 nodes had logged blocks
  200 to 299 with a valid signature, and had refused no block from 300 on apart from the refusal tests
  of 2026-09-29.
- **The key.** Its restore was rehearsed on the day of the roll: the encrypted off-site backup,
  fetched and decrypted in memory, gives the seed whose public key is `ARK0_PQ_BLOCK_PUBKEY`, and the
  Secret `ark0-pq-signer` holds that seed; the backup of the classical key matches the Secret
  `ark0-signer` too.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-0954c5cca219`, new | `sha256:5698383fb5fab25302886d73baf868859420a66bb59befbaabd3183b1838c5ab` | `sha256:e3ffe032d4607b606d04c1fef605461874e0bb6578fac7e00cb15ef584ee8db6` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-0954c5cca219`, new | `sha256:299cb73b8842da748b30881e53c798fa3bc4be70e04fac604e0307daafec9409` | `sha256:19e997f0d4affb24783c7b1f2c4a7fa75d75a794f35662ae8fe89cf93100df58` |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-m1-369f88ce867e`, kept | — | both nodes' way back |
| nothing | `p2mr-miner:v31.1-p2mr-d3ac79467cea`, kept | — | the producer's way back |

The producer image's `ark0.py`, `miner_loop.sh`, entry point, `test_framework/signet_pq.py`,
`contrib/signet/miner`, `bitcoin-cli` and `bitcoin-util` were compared by hash with their sources when
the image was built, and again in the running producer pod after the roll: `ark0.py`, `miner_loop.sh`
and the entry point (`contrib/k3s/miner-entrypoint.sh`) with this tree, the two Python files with the
series' commit, the two binaries with the release build's; all equal.

### The sequence

All times UTC.

1. **Ahead of the stop.** The three `newTag` values in `kustomization.yaml` moved to the new builds,
   and the manifests on the host were compared by hash with this tree before and after they were
   copied over. `render-config.sh --from-live`: the diff against the live ConfigMap was node A's
   `blockreservedweight=16000` and its comment, nothing else. No observe or soak run was in progress.
2. **12:56:09.** The producer scaled to zero on its own; it was gone at 12:56:40. The frozen tip, on
   both nodes: 11184, `000000340f67aac48cb872c54238a66257a5901e6941fba95ce831eb66cf4972`.
3. **12:56:53.** The rendered ConfigMap applied. Then `kubectl diff -k` of the maintenance overlay: the
   two node images; the producer's image, its three `ARK0_PQ_BLOCK_*` variables and the `pq` volume
   from the Secret `ark0-pq-signer`; the observe and soak images; nothing else.
4. **12:57:08.** A server-side dry run of the maintenance overlay passed, and at 12:57:09 it was
   applied. Node B started at 12:57:13 and node A at 12:57:15; both were ready at 12:57:26.
5. **Checks on the frozen tip**, from 12:57:41 to 12:57:52, both nodes: `imageID` equal to the new
   image's id above; the log lines
   `Signet difficulty retargets against 90 s per block from height 8064`, `Signet blocks need an
   ML-DSA-44 block signature from height 20000, by the key whose SHA256 is
   eee8548f51f25492de3ae430b7ce7ec549edfaa663b8f577f026ce0498fdd6ad`, `P2MR consensus rules active
   from height 1` and `P2MR ML-DSA-44 rules active from height 8600`; on node A, `Config file arg:
   [signet] blockreservedweight="16000"`; no `Ignoring unknown configuration value`; the frozen tip,
   and `getchaintips` as before (one `active`, and `invalid` at 127, 8712 and 8714); each node
   connected to the other and, by name, to the public node.
6. **12:58:16.** The ordinary overlay started the producer; its `kubectl diff -k` had been the
   producer's `replicas` from 0 to 1, and the node pods did not roll again. Its first attempt could
   not connect to node A's RPC; the loop retried 15 seconds later and mined 11185 at 12:58:47.
7. **Checks after the first block.** The producer's `imageID` equal to the new image's id above; both
   nodes on 11185, each logging `CheckSignetPQBlock: block
   0000002f1200f41328d59d0c79aaccd21b4657691570cff642e8e31a1a6f38ce below height 20000, ML-DSA-44
   block signature absent or not in the required form`, as it should be before 18000. The observe run
   at 13:05:03 was the first on the new image: both nodes on the same tip, the three pods ready with no
   restarts, the heartbeat sent.

### Before and after

| | 12:56:40 | 12:57:52, both nodes on the new image | 13:05:03 |
|---|---|---|---|
| block count, both nodes | 11184 | 11184 | 11188 |
| best hash, both | `000000340f67aac4…66cf4972` | the same | `00000001c8e09283…502a969c` |
| connections, each node | 3 | 2 | 3 |

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 11184 | `000000340f67aac48cb872c54238a66257a5901e6941fba95ce831eb66cf4972` | 12:54:58 | the frozen tip |
| 11185 | `0000002f1200f41328d59d0c79aaccd21b4657691570cff642e8e31a1a6f38ce` | 12:58:33 | the first block from the new producer image |
| 11186 | `0000006b44bea6306d9a47cc9a01d31a869e8d5891e6803e96676737a422c419` | 13:00:18 | |

Node B carried the same height and hash at every reading.

### The soak

`soak-roll-0930`, started by hand on the new producer image, funding from node A and spending from node
B, both on the new build:

```
2026-09-30T13:06:23Z | dc46ab96a4bad4b64fb6f7a840f8d5dc13d54207cc8e2b05629a16331c5c808f | 5ce2af6dc56186d70f38138c69c180ffeece158bf78d143dfc9e8639a8669753 | 11190/11191 | ok (index 167, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

### The two external nodes

Both moved onto the `bitcoind` and `bitcoin-cli` of the release package `ark0-node-m2` (checked against
its `SHA256SUMS`; `ldd` resolved on Debian 13); the M1 binaries are kept beside them as `*.m1`. The
public node was stopped at 13:01:52 and answered again at 13:01:59, the relay at 13:02:37 and 13:02:41.
Each logged the rule lines above, the M2 line with the key's SHA256 among them, and followed the tip:
at about 13:04 all four nodes held 11188,
`00000001c8e09283dca698c5a0038493f22ca0bd4da50f426eb60e7e502a969c`.
The relay's RPC whitelists gained three calls for the web services it backs, applied by the same
restart: `gettransaction` for the faucet's user, `getrawmempool` and `getrawtransaction` for the web
wallet's.

### What this roll does not show yet

The producer signs from height 18000 and the rule applies from 20000. What to check then, on all four
nodes: at 18000, that each node's validation log calls the signatures valid; from 20000, that blocks
without a valid signature are refused (`bad-signet-pqblk`) and signed blocks are accepted. A block made
to be refused is submitted only to nodes that carry the rule. A node without it would take such a block
as its tip, and a node with the rule that keeps a manual connection to it (`addnode` or `connect`), or
grants it `noban`, would fetch the block and refuse it again and again: a block that fails
`CheckBlock` is not marked invalid, and such a peer is not disconnected for sending it. On the staging
signets, whose nodes had both, each node with the rule refused the one block the node without it had
taken as its tip about 150,000 to 220,000 times, in bursts of under two minutes that stopped once the
valid chain had overtaken that block there.

### Rolling back this roll

Below height 18000 the roll is fully reversible. Stop the producer, set the two node pins back to
`p2mr-node:v31.1-p2mr-m05-spacing-m1-369f88ce867e` and the producer's to
`p2mr-miner:v31.1-p2mr-d3ac79467cea`, apply the maintenance overlay, and start the producer. The old
producer ignores the three `ARK0_PQ_BLOCK_*` variables, and the old node builds know
`blockreservedweight`. The external nodes get their `*.m1` binaries back the same way.

From 18000 to 19999 the old producer image would still make valid blocks, but without the signature,
and the evidence of the signatures verifying before they are enforced would stop there. From 20000 on,
a producer without the block key stops the chain, since the nodes with the rule refuse its blocks, and
a node rolled back to the M1 build keeps following the chain but no longer checks the signatures.
Neither is a way back after 20000.

## Height 18000: the first block signatures (2026-10-08)

From height 18000 the producer adds an ML-DSA-44 block signature to every block; the rule that
requires it applies from 20000. The blocks around it, header times in UTC:

| height | hash | header time | |
|---|---|---|---|
| 17999 | `000000d4cb9bf31b0c04adda2863a597b078325b2ce8f5761fb17d3f002b3f69` | 20:46:52 | the last block without the signature: `absent or not in the required form` |
| 18000 | `000000100bb3026a2303ce46839febbe47c3d50150cec0d137b2324a3f493dfb` | 20:48:23 | the first block with it |
| 18006 | `0000005bf5c3b4113a55f21caaefc0aeeb208a2c65996a7080c12f2f8c347fea` | 20:58:19 | |

Checked between 21:40 and 21:43, and again from the same logs on 2026-10-11, on each of the four
nodes the operator runs: every block from 18000 to 18032, 33 blocks, has exactly one line
`CheckSignetPQBlock: block <hash> below height 20000, ML-DSA-44 block signature valid` in the node's
`debug.log`, and no block has any other verdict. Nodes A and B log the `validation` category by their
configuration (`debug=validation`). On the public node and the relay it was switched on with
`bitcoin-cli logging '["validation"]'` before block 17968 arrived at 19:57, and off again with
`bitcoin-cli logging '[]' '["validation"]'` at 21:42, between blocks 18032 and 18033; their logs hold
that category from 17968 to 18032, so their check covers 18000 to 18032. The monitor that reads the
logs of nodes A and B every 30 minutes had found
nothing but valid signatures up to 18024 by 21:29, and had reported the first six blocks, with the
two external nodes' verdicts on them, to the operator's alert channel.

The producer logged one line per block, `height <n> <hash>`, through 18031, with no error and no
retry; the producer and both nodes had run for eight days without a restart. The observe job at
21:25 and at 21:35 found both nodes on the same tip, 18021 and then 18027, with three connections
each, and its checks ok.

What remains is 20000: from that height a block without a valid signature is refused, which five
blocks made to be refused will show, given only to nodes that carry the rule (see "What this roll
does not show yet" above).

## Height 20000: the rule applies (2026-10-11)

From height 20000 a node built with `patches-m2/` refuses a block whose ML-DSA-44 block signature is
missing, malformed or invalid. The blocks around it, header times in UTC:

| height | hash | header time | |
|---|---|---|---|
| 19999 | `000000841874616836f0908d4e6bb2ef8cd55ea0b9323e7084f857d69b2abdb1` | 04:39:14 | the last block below the rule |
| 20000 | `000001153177f182a96b4ad6903ed9279cef82b0cfd340f85b55d1ac81ccc1d4` | 04:41:28 | the first block under it |
| 20006 | `000000f552dfdd2de26f4ecf23d804019adbfba85aa63ef9646c7f0de930316f` | 04:51:56 | |

By 05:07 the monitor that reads the logs of nodes A and B every 30 minutes had checked every block
from 18000 to 19999: each node had logged a verdict on each block, and every verdict was valid. With
the chain at 20015 it reported the rule in force to the operator's alert channel and stopped. From
20000 on a node logs no verdict line for a valid signature; it accepts the block or refuses it. The
producer logged one line per block, `height <n> <hash>`, with no error and no retry; the producer and
both nodes had run since the roll of 2026-09-30 without a restart. The observe job at 04:35, 04:45
and 04:55 found both nodes on the same tip, 19996, 20002 and then 20007, with three connections
each, and its checks ok. At 07:18 all four nodes were on the same tip at 20093, with the same block at
20000.

### The five refused blocks

At 07:19:52 the operator started the check: a script in the producer pod built five blocks and gave
them to nodes A and B, and the same blocks then went to the public node and the relay over SSH, all
by `submitblock`; the producer kept running throughout. The blocks are at height 20095, on
20094, `00000107c067fe63e95dab9c05783e221b8be0024a7c79059c9811bd7a40695f`, each with valid proof of
work and a valid classical signet solution, and with an ML-DSA-44 block signature missing or wrong
in one of five ways; they are `ark0/evidence/m2_badblock_*.hex`, and `ark0/evidence/EVIDENCE.md`
describes each. Nodes A and B were given them at 07:20:54, the public node and the relay between
07:20:57 and 07:21:56.

All four nodes answered `bad-signet-pqblk` to all five blocks, and none kept anything of any of
them: `getchaintips` listing none of them, `getblockheader` answering `Block not found`. Nodes A and B
logged
`BlockChecked: block hash=<hash> state=bad-signet-pqblk, signet ML-DSA-44 block signature validation
failure` for each, and all four `ProcessNewBlock: AcceptBlock FAILED (bad-signet-pqblk, signet
ML-DSA-44 block signature validation failure)`. Meanwhile the producer mined its own 20095,
`000000cbc10a3a5314bc52f7c0a5d44c566e505ebb42c0eb65043573d2859b5f`, and the chain went on: the observe
run at 07:25:03 found both nodes on the same tip at 20097, and six chain tips on node A, as at
07:15:04.

The node of the new image that had followed the chain from the public node since 2026-09-29 (see
"Before the roll" above) was at 20096 shortly afterwards, with the same blocks at 20000 and 20096 as
nodes A and B, and no other chain tip. It has since been removed.

This closes what "What this roll does not show yet" above left open.

## Executed on 2026-10-12 (M3 roll)

Both nodes moved onto one build that also carries `patches-m3/`: from height 30000, P2MR leaves of
version `0xe0` are executed as tapscript, and their elliptic curve signature checks stop working from
the block after one of two tripwire outputs fixed in the build is spent (`ARK0_TRIPWIRE_HEIGHT` and
the two outpoints in the series, `ark0/NETWORK.md` "Rule change at height 30000 (M3)"). The
producer, the probe and the soak job kept their image: the series changes neither the coinbase nor
the RPC calls they make. Carried out between 16:13 and 16:18 UTC, following "Rolling a workload onto
a new build" and the maintenance sequence above, with `overlays/maintenance` and the base, as on this
cluster since 2026-09-28.

### The builds

| Run | Patch sets | Result |
|---|---|---|
| `de1-m3rc2-1008` | `master m05 spacing m1 m2 m3`, 65 commits, the existing clone | `series ok`; `test_bitcoin` 758 of 764 passed, 1 passed with warnings, 5 skipped; 10 P2MR and signet functional scripts passed (`feature_p2mr`, `feature_p2mr_signet`, `feature_p2mr_mldsa44`, `feature_p2mr_tripwire`, `feature_signet_pqblock`, `feature_signet_pqblock_edges`, `wallet_p2mr`, `wallet_p2mr_multisig`, `wallet_p2mr_signet`, `wallet_p2mr_timelock`); the default functional suite with the extended tests passed, 280 tests, 17 skipped |
| `m3rc2-repro-cold-1008` | the same from a fresh clone with an empty compiler cache, its patch files identical to those published in this repository (2026-10-08) | checksums and `series ok`, 65 commits; `test_bitcoin` as above; `feature_p2mr_tripwire`, `feature_signet_pqblock` and `feature_p2mr_mldsa44` passed; none of the 489 compilations found in the cache; the five binaries are those of `de1-m3rc2-1008`, byte for byte |

`bitcoind` hashes to `cd74395fac4387623419a317df70a30973a5c2d2c548da89b1f22e8362579bf0`.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-478595d27488`, new | `sha256:f28a0a5ef4231e43be42e3b499af1ee9658fbd283b77212a51c4e0bb39f707d7` | `sha256:5d2ee1139a17c22b84f67cc968a1166fe920af84afc33d54f735988a8ce698b2` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-0954c5cca219`, kept | `sha256:299cb73b8842da748b30881e53c798fa3bc4be70e04fac604e0307daafec9409` | `sha256:19e997f0d4affb24783c7b1f2c4a7fa75d75a794f35662ae8fe89cf93100df58` |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-0954c5cca219`, kept | `sha256:5698383fb5fab25302886d73baf868859420a66bb59befbaabd3183b1838c5ab` | both nodes' way back |

The node image was built and imported for the release candidate as
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-rc2-478595d27488`. The tag above follows the
`<series>-<head12>` rule of `kustomization.yaml`; it was added to the same manifest before the roll.

### The sequence

All times UTC.

1. **Ahead of the stop.** `render-config.sh --from-live` found no difference against the live
   ConfigMap, so none was applied: M3 needs no new setting on these nodes. The soak run of 16:07 had
   finished, and no observe run was in progress.
2. **16:13:16.** The producer scaled to zero on its own; it was gone by 16:13:51. The frozen tip, on
   both nodes: 21283, `000000fcd02483ae9ad83106d5c05449431b630812527ee9e350997ebc6a9412`, with the
   same `getchaintips` (one `active`, five `invalid`).
3. **16:14.** The two node tags in `kustomization.yaml` moved to the new build, and the copy on the host
   was compared by hash with this tree. `kubectl diff -k` of the maintenance overlay showed the two
   node images and nothing else. A server-side dry run passed.
4. **16:16:00.** The maintenance overlay applied. Both nodes were ready on the new image at 16:16:17.
5. **Checks on the frozen tip**, both nodes: `imageID` equal to the new image's above; the startup
   lines

   ```
   Signet P2MR tripwire rules from height 30000 in leaf version 0xe0; tripwire outputs 4319a38c0842846474ff038b54f22aec844147a97c2abc462bfb92957c1bc3a0:1 (BIP-341 NUMS) and 8991bb83673474b7c324f303365479c093d0b34f5e7d7ddf0648bcfdb1d42495:0 (drill key SHA256 077556bdd8807450ae70c372505543fdce8f6e97b51cc827a576a17233839cc2)
   P2MR tripwire state at height 21283: tripwire outputs 4319a38c0842846474ff038b54f22aec844147a97c2abc462bfb92957c1bc3a0:1 unspent, 8991bb83673474b7c324f303365479c093d0b34f5e7d7ddf0648bcfdb1d42495:0 unspent; elliptic curve checks in leaf version 0xe0 are enabled for the next block
   ```

   with the retarget, M2, P2MR and M1 lines as before and, on node A, `Config file arg: [signet]
   blockreservedweight="16000"`; the frozen tip and `getchaintips` as in step 2; `gettripwireinfo`
   with height 30000, leaf version `e0`, both outputs `unspent` and `ec_disabled_next_block` false;
   `getdeploymentinfo` with `p2mr_tripwire` buried at 30000.
6. **16:17:36.** The base started the producer; its `kubectl diff -k` had been the producer's
   `replicas` from 0 to 1, and the node pods did not roll again. Its first `getblocktemplate` failed,
   as the network policy admits a new pod about a second late; the loop retried 15 seconds later and
   mined 21284.
7. **Checks after the roll.** The producer's `imageID` as before the roll. The observe run at 16:15:02
   saw both nodes on the frozen tip and the producer absent, as it was during the window; the run at
   16:25:01 saw both nodes on 21288 and the three pods ready with no restarts.

### Before and after

| | 16:13:51, producer at zero | 16:16:17, both nodes on the new image | 16:28:05 |
|---|---|---|---|
| block count, both nodes | 21283 | 21283 | 21290 |
| best hash, both | `000000fcd02483ae…ebc6a9412` | the same | `0000006791ff8bf3…b579fea0` |
| connections, each node | 3 | 2 | 3 |

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 21283 | `000000fcd02483ae9ad83106d5c05449431b630812527ee9e350997ebc6a9412` | 16:12:15 | the frozen tip |
| 21284 | `00000041029b9ad837120638b0e8c473eaa3c5ec3b65b629b79a4fea8a628df6` | 16:17:55 | the first block after the roll |
| 21285 | `0000002b7497861d52316087d461084817dc293a643e611f722f8b0a573dafbf` | 16:19:44 | |

Node B carried the same height and hash at every reading.

### The soak

`soak-roll-m3-1012`, started by hand after the roll, funding from node A and spending from node B,
both on the new build:

```
2026-10-12T16:28:42Z | f5079247956d1b7718067a1e59c98d955584ed1607f672736e2c4299d1a52982 | 429501e1970d5129eae743d42787ee97bb4ec8920297504cabc19264e1e196a4 | 21291/21292 | ok (index 217, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

### The two external nodes

Both moved onto the `bitcoind` and `bitcoin-cli` of the release package `ark0-node-m3`, checked against
its `SHA256SUMS`; the M2 binaries are kept beside them as `*.m2`. The public node was restarted at
16:24:11 and the relay at 16:26:11. Each logged the M3 line above with both outputs `unspent`, and
followed the tip: at 16:28:05 all four nodes held 21290,
`0000006791ff8bf38dd68ed196a10cd118561bc552447509735ac119b579fea0`. The relay also gained
`txospenderindex=1`, which the explorer uses to find the transaction that spends a tripwire output; the
index was built and in sync at 21289 within ten seconds. In the same restart its RPC whitelists gained
`gettripwireinfo` for the explorer's and the web wallet's users, and `gettxspendingprevout` for the
explorer's.

### What this roll does not show yet

The rule applies from height 30000, and the operator spends the drill output at 2026-10-30 08:00 UTC.
What to check then, on all four nodes: from 30000, that spends through leaves of version `0xe0` are
executed and accepted with valid signatures; after the drill block, that `gettripwireinfo` reports the
drill output `missing` and `ec_disabled_next_block` true, that elliptic curve spends through such
leaves are refused in the mempool and in blocks with `Elliptic curve signature checks are disabled in
this leaf`, and that ML-DSA-44 spends through them still go through.

### Rolling back this roll

Below height 30000 the roll is fully reversible: stop the producer, set the two node pins back to
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-0954c5cca219`, apply the maintenance overlay, and start the
producer. The external nodes get their `*.m2` binaries back, and the relay's configuration changes are
undone in the same restart. From 30000 on, a node rolled back to the M2 build keeps following the
chain but no longer runs leaves of version `0xe0` or checks the rule, so that is not a way back.

## Executed on 2026-10-19 (M4-S roll)

Both nodes moved onto one build that also carries `patches-m4/`: from height 32000, byte `0xf1` in an
executed P2MR leaf is `OP_CHECKSLHDSA128S`, which checks an SLH-DSA-SHA2-128s signature
(`ARK0_SLHDSA128S_HEIGHT` in the series, `ark0/NETWORK.md` "Rule change at height 32000 (M4-S)"). The
producer, the observe job and the soak job kept their image: the series changes neither the coinbase
nor the RPC calls they make. Carried out between 21:46 and 21:49 UTC, following "Rolling a workload
onto a new build" and the maintenance sequence above, with `overlays/maintenance` and the base, as on
this cluster since 2026-09-28. One script ran the steps: it stops at the first check that fails, and
keeps the producer at zero until its last step. Its first run stopped at such a check: its wait for the
producer's pod to go had ended early (a `grep -q` in a pipe under `pipefail` can end such a wait at
once) while the pod was still shutting down. The second run, with that wait fixed, carried out the roll
a minute later.

### The builds

| Run | Patch sets | Result |
|---|---|---|
| `de1-m4s9-1019` | `master m05 spacing m1 m2 m3 m4`, 78 commits, the existing clone | `series ok`; `test_bitcoin` 781 of 787 passed, 1 passed with warnings, 5 skipped; 12 functional scripts passed (`feature_p2mr`, `feature_p2mr_mldsa44`, `feature_p2mr_signet`, `feature_p2mr_slhdsa128s`, `feature_p2mr_tripwire`, `feature_signet_pqblock`, `feature_signet_pqblock_edges`, `p2p_segwit`, `wallet_p2mr`, `wallet_p2mr_multisig`, `wallet_p2mr_signet`, `wallet_p2mr_timelock`); the default functional suite with the extended tests passed, 281 tests, 17 skipped |
| `m4s9-repro-cold-1019` | the same from a fresh clone with an empty compiler cache, its patch files identical to those published in this repository (2026-10-19) | checksums and `series ok`, 78 commits; `test_bitcoin` as above; `feature_p2mr_mldsa44`, `feature_p2mr_slhdsa128s`, `feature_p2mr_tripwire` and `feature_signet_pqblock` passed; none of the 497 compilations found in the cache; the five binaries are those of `de1-m4s9-1019`, byte for byte |

`bitcoind` hashes to `e946c93594be27e8e2b7448e73c2a41625874aa963ccba5ec307444a13d3ed88`.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-91fe0361e1a2`, new | `sha256:fb069cf748cd63757a9715dba5910cf032ff982bf0b3e9c36cd63c15f8e17233` | `sha256:c706fd57d99762beaf6b60c702a71ad54a7ee6b33cbf8a5204bfbae85e6ce03e` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-0954c5cca219`, kept | `sha256:299cb73b8842da748b30881e53c798fa3bc4be70e04fac604e0307daafec9409` | `sha256:19e997f0d4affb24783c7b1f2c4a7fa75d75a794f35662ae8fe89cf93100df58` |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-478595d27488`, kept | `sha256:f28a0a5ef4231e43be42e3b499af1ee9658fbd283b77212a51c4e0bb39f707d7` | both nodes' way back |

The node image was built and imported for the release candidate as
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-rc1-91fe0361e1a2`. The tag above follows the
`<series>-<head12>` rule of `kustomization.yaml`; it was added to the same manifest before the roll.

### The sequence

All times UTC.

1. **Ahead of the stop.** No observe or soak run was in progress. M4-S needs no new setting on these
   nodes, and the roll applied no ConfigMap.
2. **21:46:22.** The producer scaled to zero. Its pod was still shutting down when the script's first
   run checked, and that run stopped; before it went, the pod mined one more block, 27582, with the
   header time 21:46:32. The second run started at 21:47:49 and found the pod gone at 21:47:50. The
   frozen tip, on both nodes: 27582,
   `000000e9f0e47b72dcd0b9bef246b5f238e91c3ac68684923e5f300d818c2cf3`, with the same `getchaintips`
   (one `active`, five `invalid`) and the same `gettripwireinfo`.
3. **21:47.** The two node tags in `kustomization.yaml` moved to the new build; the copy on the host is
   this tree's file, checked by hash. `kubectl diff -k` of the maintenance overlay showed the two node
   images and nothing else. A server-side dry run passed.
4. **21:47:57.** The maintenance overlay applied. Both nodes were ready on the new image at 21:48:09.
5. **Checks on the frozen tip**, both nodes: `imageID` equal to the new image's above; the startup line

   ```
   P2MR SLH-DSA-SHA2-128s rules active from height 32000 (leaf versions 0xc0, 0xe0)
   ```

   with the tripwire, retarget, M2, P2MR and M1 lines as before and, on node A, `Config file arg:
   [signet] blockreservedweight="16000"`; the frozen tip, and `getchaintips` and `gettripwireinfo` the
   same as in step 2, byte for byte; `getdeploymentinfo` with `p2mr_slhdsa128s` buried at 32000, not
   yet active.
6. **21:48:16.** The base started the producer; its `kubectl diff -k` had been the producer's
   `replicas` from 0 to 1, and the node pods did not roll again. Its first `getblocktemplate` could not
   reach node A, as the network policy admits a new pod about a second late; the loop retried and mined
   27583.
7. **Checks after the roll.** The producer's `imageID` as before the roll. The observe run at 21:55:03
   saw both nodes on 27586 and the three pods ready with no restarts. `render-config.sh --from-live`,
   run after the roll with the copy of the template on the host, found no difference against the live
   ConfigMap. That copy predates the move of the network's names to `ark0.si`: the live ConfigMap still
   has both nodes add the public node under its earlier name, where this tree's template has
   `node.ark0.si:38433`.

### Before and after

| | 21:47:50, producer at zero | 21:48:35, producer back | 22:14:55 |
|---|---|---|---|
| block count, both nodes | 27582 | 27583 | 27599 |
| best hash, both | `000000e9f0e47b72…0d818c2cf3` | `0000001d513f6a9a…e2d51cf1d3e` | `0000018796af4641…04acdebfd0` |
| connections, each node | 3 | 2 | 3 |

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 27582 | `000000e9f0e47b72dcd0b9bef246b5f238e91c3ac68684923e5f300d818c2cf3` | 21:46:32 | the frozen tip |
| 27583 | `0000001d513f6a9a04c33b763ec3e9afb7dfa57e9f4d69f1f9e54e2d51cf1d3e` | 21:48:32 | the first block after the roll |
| 27584 | `00000079d993a0d6d705916db907f4502337d21a82b461c7d256b0edc4d22879` | 21:50:04 | |

Node B carried the same height and hash at every reading.

### The soak

The scheduled soak run of 22:07, the first after the roll, with both nodes on the new build:

```
2026-10-19T22:07:02Z | 15f5ab59c8e8d9975f1539152374f163d965010f2885cd016ff4fa7156b54822 | 756526981b7fea3924465b8732e3b2af2aabb68d8d80b20cec4e2f811c97f0e5 | 27595/27596 | ok (index 246, vsize 117, sig 64B, leaf 34B, control 33B, dims PASS)
```

### The two external nodes

Both moved onto the `bitcoind` and `bitcoin-cli` of the release package `ark0-node-m4s`, checked against
its `SHA256SUMS`; the M3 binaries are kept beside them as `*.m3`. The public node was restarted at
21:54:18 and the relay at 21:55:55. Each logged the M4-S line above and listed `p2mr_slhdsa128s` in
`getdeploymentinfo` as buried at 32000, and followed the tip: at 22:15 all four nodes held 27599,
`0000018796af4641e0b8aa9a5278c74dab67c5ef7a75988d774c2b04acdebfd0`.

### What this roll does not show yet

The rule applies from height 32000. What to check then, on all four nodes: that `getdeploymentinfo`
reports `p2mr_slhdsa128s` active, and, once a wallet makes SLH1 spends, that a spend through an SLH1
leaf with a valid signature goes through and one with an invalid signature is refused, in the mempool
and in blocks. No such spend has been made on Ark-0 yet.

### Rolling back this roll

Below height 32000 the roll is fully reversible: stop the producer, set the two node pins back to
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-478595d27488`, apply the maintenance overlay, and start the
producer. The external nodes get their `*.m3` binaries back. From 32000 on, a node rolled back to the M3
build keeps following the chain but no longer checks the rule, so that is not a way back.

## Height 30000: the rule applies (2026-10-22)

From height 30000 a node built with `patches-m3/` executes P2MR leaves of version `0xe0`, and their
elliptic curve signature checks work until a tripwire output is spent (`ark0/NETWORK.md` "Rule change
at height 30000 (M3)"). The blocks around it, header times in UTC:

| height | hash | header time | |
|---|---|---|---|
| 29999 | `00000076b13fd56651ad5a170a277a586ae2bfbfd6475d7b315cb66accbda511` | 15:15:22 | the last block below the rule |
| 30000 | `000000dfab7651ab742cff238300b273dc72a070bf0b8dc3cab821fd15a6de3c` | 15:17:03 | the first block under it |
| 30006 | `0000017d43f55b3a6a542849334035fd5c9530d62eeb1f71ce44bfbb0a4fb845` | 15:26:52 | |

At 15:17:12 each of the four nodes the operator runs logged

```
P2MR tripwire rules active from height 30000, reached by block 000000dfab7651ab742cff238300b273dc72a070bf0b8dc3cab821fd15a6de3c: tripwire outputs 4319a38c0842846474ff038b54f22aec844147a97c2abc462bfb92957c1bc3a0:1 unspent, 8991bb83673474b7c324f303365479c093d0b34f5e7d7ddf0648bcfdb1d42495:0 unspent; elliptic curve checks in leaf version 0xe0 are enabled for the next block
```

The monitor that reads the four nodes' tips every 30 minutes found all four at 30014 at 15:40, and
reported the rule in force to the operator's alert channel. Between 16:38 and 16:40 all four were on
the same tip at 30050, `00000046fa2dac83daca9005f65bc28ecdb1325dd869a107ba0de4c8ab894d89`, and gave
the same answer to `gettripwireinfo`: height 30000, leaf version `e0`, both tripwire outputs
`unspent`, and `ec_disabled_next_block` false. The explorer's network page showed the same.

### Spends through leaves of version `0xe0`

Between 16:45 and 17:00 the operator paid four outputs of 100,000 sats to one mixed address and spent
two of them, one through each of its leaves. The address is template S3 of `doc/p2mr-tripwire.md`:
the web wallet's mixed address for a seed kept for the drill (derivation version 1 of
`ark0/WEB-WALLET.md`). Each transaction was accepted by `testmempoolaccept` on all four nodes before
it was sent, and was found in the same block on all four. All three pay 10 sat/vB:

| transaction | what it spends | vsize | fee | block |
|---|---|---|---|---|
| `0e4fe95eb985a7f8d1ccd61f584fce36fa7a73920db03fe4143ad7cf0bd8c5f6` | coins of a wallet on node A; it pays the mixed address at vouts 0 to 3 | 294 vB | 2,940 sats | 30058 |
| `c5d2d4602b307cea359a8a16340c8f042cb5d5fe3b6140cc749af846ee13a4cd` | vout 0, through the Schnorr leaf | 129 vB | 1,290 sats | 30061 |
| `b776a28fdde39b280aaf5cecbcd63bdba08a8d2f1479a3458ea64a9d6a37567b` | vout 1, through the ML-DSA-44 leaf | 1,044 vB | 10,440 sats | 30063 |

The explorer's page for each of the two spends names its leaf `Tripwired leaf (leaf version 0xe0)`.

Vout 2 has a spend through the Schnorr leaf that all four nodes accepted with `testmempoolaccept` at
17:01, and again at 17:17. It was signed once and kept, and has not been sent. Once the drill's block
is in the chain, every node with the rule should refuse that same transaction with `Elliptic curve
signature checks are disabled in this leaf`; after the drill the operator will publish it, so that
anyone running such a node can let it judge the transaction. The operator will not spend that output
before 2026-11-30. Vout 3 is kept for after the drill: a spend of it through the Schnorr leaf should
then be refused, in the mempool and in a block, and one through the ML-DSA-44 leaf should go through.

The web wallet offers the mixed address as `ark0/NETWORK.md` describes: a new wallet made at about
17:30, with the chain at 30082, showed it.

What remains is the drill at 2026-10-30 08:00 UTC, and the checks listed under "What this roll does
not show yet" in the M3 roll above.

## Height 32000: the M4-S rule applies (2026-10-24)

From height 32000 a node built with `patches-m4/` checks `OP_CHECKSLHDSA128S` in P2MR leaves
(`ark0/NETWORK.md` "Rule change at height 32000 (M4-S)"). The blocks around it, header times in UTC:

| height | hash | header time | |
|---|---|---|---|
| 31999 | `0000017100c3ea196ab75230c39b643781d5438f02347126d7e1091aeeee8007` | 21:08:48 | the last block below the rule |
| 32000 | `000001a1b87c13af3c90830eca5ebd726d2d0046b0de884251d5fa349784f607` | 21:10:23 | the first block under it |
| 32006 | `000001167445fac9a409ac51d97b98f5d0cd8ca0d0f437c1644840099679b51c` | 21:20:12 | six blocks past it, from which a wallet may hand out SLH1 addresses |

A node logs nothing when the chain reaches the height: the M4-S line comes when it starts. Each of the
four nodes the operator runs logged it at its last start and has not restarted since, node A and node B
on 2026-10-20 at 03:47, the public node on 2026-10-21 at 18:41 and the relay at 18:43:

```
P2MR SLH-DSA-SHA2-128s rules active from height 32000 (leaf versions 0xc0, 0xe0)
```

The restart of node A and node B on 2026-10-20 moved their `addnode` of the public node from its
earlier name to `node.ark0.si:38433`, the name in this tree's template (step 7 of the M4-S roll above).
At 21:11 all four nodes were on the same tip at 32000. At about 21:29 all four listed `p2mr_slhdsa128s`
in `getdeploymentinfo` as buried and active from height 32000, with `P2MR_SLHDSA128S` among the script
flags.

### Spends through an SLH1 leaf

The operator paid two outputs of the tree that `ark0/NETWORK.md` recommends, an SLH1 leaf next to an
`OP_RETURN` leaf, both of leaf version `0xc0` at depth one, and built a spend of each. Their keys are
derived from fixed labels: they are test fixtures, not secrets. The spend of `M4S-V` carries a valid
SLH-DSA-SHA2-128s signature; the spend of `M4S-X` carries the same kind of signature with one bit
flipped, so that it does not verify. Bitcoin Core's wallet does not make SLH1 spends; these were built
with a separate implementation.

1. **A dry run on each side of the height.** In the producer's pod, a block without proof of work held a
   funding transaction, signed and never broadcast, and the invalid spend. Node A judged it as a proposal
   and it was not submitted. At height 31930, at 19:17, node A found it valid, as byte `0xf1` is still
   `OP_SUCCESS241` below 32000. At height 32003, at 21:14, it answered
   `block-script-verify-flag-failed (Invalid SLH-DSA-SHA2-128s signature)`.
2. **The outputs.** Node A's wallet paid 10,000,000 sats to each of them, `M4S-V` at vout 0 and `M4S-X`
   at vout 1, in `6590f1ed6fedbce25146d0fc02521de32f8c62a9d6b9efa144c6df5dc4a085b3` (197 vB, a fee of
   1,980 sats), confirmed in block 32008:
   - `M4S-V`: `tb1zv8xcdqqgtvv4leyervc3hran67u394n8edr6wgw0nzuyr5z2e9wqq6k4ur`
   - `M4S-X`: `tb1zx5zah7dfqgn02faar0knawgkrfvyuyypxeqxnuhmpcccarzmm4rsfqpcq7`
3. **The mempool.** At 21:25, with the tip at 32009, `testmempoolaccept` on each of the four nodes
   allowed the valid spend, `6ae6b5996d9a56993b7eb0fb08604e04143ce1197c5ecf2d74c4f5e954dbc51a`, and
   refused the invalid one, `42535a7f9c5ff9388082e325f2c4314ef9f6a6514820139906da947a7da4c0fc`, with
   `mempool-script-verify-flag-failed (Invalid SLH-DSA-SHA2-128s signature)`.
4. **A block.** At 21:26 the producer's pod built a block at height 32010 on top of 32009,
   `00000067fe11a23de7357807ec7bd07626d19db9929df80a87ad68e2a2490bb8`, from a template as the producer
   builds its own, with the invalid spend added, an ML-DSA-44 block signature and proof of work:
   `000001ca0f8a0be4a83809583ea38da16f8827e8a15f5f72952540e5d3b301ee`. Node A judged it as a proposal
   first, and only when that failed with the script error was the block submitted. Node A refused it with
   `block-script-verify-flag-failed (Invalid SLH-DSA-SHA2-128s signature)`; node B, the public node and
   the relay had it relayed already, had refused it, and answered `duplicate-invalid`. All four kept
   32009 as their best block. A node finds a script failure only after it has stored the block, so all
   four list the test block among their chain tips, as `invalid`.
5. **The valid spend.** Sent to the public node at 21:27, which relayed it, the valid spend is in block
   32011, `0000003166e7781a8256c706e3b1ba517051453e6da88b98a50d20076c74d729`, on all four nodes. It has
   8,068 bytes and 2,088 vB, and pays the output, less a fee of 30,000 sats, back to node A's wallet.
   Its witness has the 7,972 bytes that `ark0/NETWORK.md` gives for a spend through an SLH1 leaf at
   depth one.

At about 21:30 all four nodes were on the same tip at 32012. `M4S-X` stays unspent, locked to a test
key.

This settles what the M4-S roll above listed under "What this roll does not show yet": from height
32000 the four nodes report the rule active, refuse a spend through an SLH1 leaf whose signature does
not verify, in the mempool and in a block, and accept one whose signature does. It does not show that
the signature check is right in general; the ACVP vectors of patch 67 and the other tests of the series
cover that. The operator's web wallet does not make SLH1 addresses yet; its support for them will come
with its own review and release. (Added on 2026-10-25: the web wallet has made SLH1 addresses since
08:38 UTC that day; `ark0/WEB-WALLET.md` says how it makes their key and address.)

## Executed on 2026-10-30 (M4-R roll)

Replaced the same day. The build of this roll set the lane's height at 63000; before that height was
announced, it gave way to one that sets it at 51000, rolled out as the next section records.
This section stands as it was written: its heights, checks and way back are those of the first build.

Both nodes moved onto one build that also carries `patches-m4r/`: from height 63000, an executed P2MR
leaf of version `0xe0` whose elliptic curve signature checks the M3 tripwire has disabled can be spent
with a rescue proof in place of the signature (`ark0/NETWORK.md` "Rule change at height 63000
(M4-R)"). The producer, the observe job and the soak job kept their image. Carried out between 10:09
and 10:11 UTC, two hours after the M3 drill of that morning, following "Rolling a workload onto a new
build" and the maintenance sequence above, with `overlays/maintenance` and the base. One script ran the
steps: it stops at the first check that fails, and keeps the producer at zero until its last step. It
ran through at its first attempt.

### The builds

| Run | Patch sets | Result |
|---|---|---|
| `de1-m4rrc1-1025` | `master m05 spacing m1 m2 m3 m4 m4r`, 94 commits, a fresh clone | `series ok`; `test_bitcoin` 795 of 801 passed, 1 passed with a warning, 5 skipped; 14 functional scripts passed, `feature_p2mr_rescue` with the M4-S release's `bitcoind` as the late node; the default functional suite with the extended tests passed, 283 tests, 17 skipped |
| `de1-m4rcold1-1025` | the same from a fresh clone with an empty compiler cache, its patch files identical to those published in this repository | `series ok`; the unit tests, `feature_p2mr_rescue` (with the M4-S `bitcoind`), `feature_p2mr_rescue_signet`, `feature_p2mr_slhdsa128s` and `feature_p2mr_tripwire` passed; none of the 499 compilations found in the cache; the five binaries are those of `de1-m4rrc1-1025`, byte for byte |

`bitcoind` hashes to `9187ef78f524fb67c02431f63e7caf3fccba72cc07e57950154a12e310625ff9`.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-89a87bf7b3e0`, new | `sha256:fa22126291b691f35259674fac6ddde64cf5ac8295a227f765bea77d694b80e8` | `sha256:953185e13ee236a75bc79e8932370ad83696265d3c6d2d49712f16c420a1c8f9` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-0954c5cca219`, kept | `sha256:299cb73b8842da748b30881e53c798fa3bc4be70e04fac604e0307daafec9409` | `sha256:19e997f0d4affb24783c7b1f2c4a7fa75d75a794f35662ae8fe89cf93100df58` |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-91fe0361e1a2`, kept | `sha256:fb069cf748cd63757a9715dba5910cf032ff982bf0b3e9c36cd63c15f8e17233` | both nodes' way back |

The release candidate's image,
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-rc1-89a87bf7b3e0`
(`sha256:d0b80031c264180d1cec640181b7c9663289fad5a818494c08c475c9b4d48245`), was the one checked
first. The tag above is a second build of an image from the same binaries, after the cold build; image
builds are not byte for byte reproducible here, so its digest differs. It follows the
`<series>-<head12>` rule of `kustomization.yaml`.

### The sequence

All times UTC.

1. **Ahead of the stop.** No observe or soak run was in progress. M4-R needs no new setting on these
   nodes, and the roll applied no ConfigMap. The checks before the stop passed: `kubectl kustomize` of
   the base, with this tree's `kustomization.yaml` in place of the live one, differed from the live
   render in the two node images only.
2. **10:09:23.** The producer scaled to zero; its pod was gone at 10:09:56. The frozen tip, on both
   nodes: 36975, `0000006b87baacc21a309592454551da7caab2f880249fcecb3b2b7a821fbabd`, with the same
   `getchaintips` and the same `gettripwireinfo`.
3. **10:10.** The two node tags in `kustomization.yaml` moved to the new build; the copy on the host is
   this tree's file, checked by hash. `kubectl diff -k` of the maintenance overlay showed the two node
   images and nothing else. A server-side dry run passed.
4. **10:10:06.** The maintenance overlay applied. Both nodes were ready on the new image at 10:10:21.
5. **Checks on the frozen tip**, both nodes: `imageID` equal to the new image's above; the startup line

   ```
   Signet P2MR rescue lane from height 63000 for elliptic curve checks disabled by the tripwire (VOLEitH v0.2, statement 0x01); network id afd1fcbb77d445f14e06eb1a7dff52807c71d7765c311e6181e698734337b38e
   ```

   with the other startup lines as before; the frozen tip, and `getchaintips` the same as in step 2,
   byte for byte; `gettripwireinfo` the same as in step 2 but for one more object, `rescue`, with
   `height` 63000, `active_next_block` and `mempool_accepts` false, that `network_id` and the
   statements `["01"]`; `getdeploymentinfo` with `p2mr_rescue` buried at 63000, not yet active.
6. **10:10:30.** The base started the producer; its `kubectl diff -k` had been the producer's
   `replicas` from 0 to 1, and the node pods did not roll again. It mined 36976.
7. **Checks after the roll.** The producer's `imageID` as before the roll. The observe run at 10:15:01
   saw both nodes on 36978 and the three pods ready with no restarts.

### Before and after

| | 10:09:56, producer at zero | 10:10:53, producer back | 10:23:55 |
|---|---|---|---|
| block count, both nodes | 36975 | 36976 | 36984 |
| best hash, both | `0000006b87baacc2…7a821fbabd` | `00000032ff3d8c3e…3f92e5acda` | `0000000b9b8c2fd6…44e4f89594` |
| connections, each node | 3 | 3 | 3 |

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 36975 | `0000006b87baacc21a309592454551da7caab2f880249fcecb3b2b7a821fbabd` | 10:08:38 | the frozen tip |
| 36976 | `00000032ff3d8c3e64e4f11756277dfdb7ee10ff11f5f979410a8a3f92e5acda` | 10:10:45 | the first block after the roll |
| 36977 | `0000011c4160a83eeab6ff6c311d9cca9cf394451cb2f0a4e1a14d2acecaacdf` | 10:12:20 | |

Node B carried the same height and hash at every reading.

### The two external nodes

Both moved onto the `bitcoind` and `bitcoin-cli` of the release package `ark0-node-m4r`, checked
against its `SHA256SUMS`; the M4-S binaries are kept beside them as `*.m4s`. The public node was
restarted at 10:11:38 and the relay at 10:11:59. Each logged the M4-R line above, listed `p2mr_rescue`
in `getdeploymentinfo` as buried at 63000 and gave the same `rescue` object, and followed the tip: at
10:13:07 all four nodes held 36977,
`0000011c4160a83eeab6ff6c311d9cca9cf394451cb2f0a4e1a14d2acecaacdf`, and at 10:23:55 36984,
`0000000b9b8c2fd6497ae25690ae6a6a168d7f4b5a0bbe1b196a3c44e4f89594`.

### What this roll does not show yet

The rule applies from height 63000. What to check then, on all four nodes: that `getdeploymentinfo`
reports `p2mr_rescue` active, and that a rescue spend with a valid proof goes through while one with
an invalid proof is refused. The operator plans such a spend of its own (`ark0/NETWORK.md`, "The
rescue drill").

### Rolling back this roll

Below height 63000 the roll is fully reversible: stop the producer, set the two node pins back to
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-91fe0361e1a2`, apply the maintenance overlay, and start
the producer. The external nodes get their `*.m4s` binaries back. From 63000 on, a node rolled back to
the M4-S build stops following the chain at the first block with a rescue spend, so that is not a way
back.

## Executed on 2026-10-30 (M4-R roll, the lane at height 51000)

Both nodes moved from the build of the previous section to one whose lane opens at height 51000, about
two weeks ahead, in place of 63000; the series is otherwise the same but for one functional test
(`README.md`, the end of "Experimental M4-R series"). The producer, the observe job and the soak job
kept their image. Carried out between 13:17 and 13:20 UTC with the sequence of the previous section and
a copy of its script, its names and checks moved to the new height. It ran through at its first
attempt.

### The builds

| Run | Patch sets | Result |
|---|---|---|
| `de1-m4rrc2-1030` | `master m05 spacing m1 m2 m3 m4 m4r`, 94 commits, a fresh clone, patch 85 as first published | `series ok`; `test_bitcoin` 795 of 801 passed, 1 passed with a warning, 5 skipped; of the 14 functional scripts, `feature_p2mr_rescue` failed: the M4-S node dropped a connection the test was still checking (`README.md`, the end of "Experimental M4-R series"); the default functional suite passed, 280 tests, 17 skipped |
| `de1-m4rrc3-1030` | the same with patch 85 amended, a fresh clone | `series ok`; `test_bitcoin` as above; 14 functional scripts passed, `feature_p2mr_rescue` with the M4-S release's `bitcoind` as the late node; the default functional suite passed, 280 tests, 17 skipped |
| `de1-m4rcold2-1030` | the same from a fresh clone with an empty compiler cache, its patch files identical to those published in this repository | `series ok`; the unit tests, `feature_p2mr_rescue` (with the M4-S `bitcoind`), `feature_p2mr_rescue_signet`, `feature_p2mr_slhdsa128s` and `feature_p2mr_tripwire` passed; none of the 499 compilations found in the cache; the five binaries are those of `de1-m4rrc3-1030`, byte for byte |

`bitcoind` hashes to `6d4a688b94a1d59dc972815f856c0d5f6853e556188fe304b1feece29ae76331`; `bitcoin-cli` is
the same file as in the previous build.

### Images

| Workload | Tag | containerd manifest digest | imageID as the kubelet reports it |
|---|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-28f575daf92f`, new | `sha256:39850fb22d45a0b9f82b4d98593d6b2d6cdeda7e26e7b55792f6d64733715245` | `sha256:3670a738300a7f9b4bad0eeee8317df731a88efe4386134d7436dc383315ff20` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-0954c5cca219`, kept | `sha256:299cb73b8842da748b30881e53c798fa3bc4be70e04fac604e0307daafec9409` | `sha256:19e997f0d4affb24783c7b1f2c4a7fa75d75a794f35662ae8fe89cf93100df58` |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-89a87bf7b3e0`, kept | `sha256:fa22126291b691f35259674fac6ddde64cf5ac8295a227f765bea77d694b80e8` | both nodes' way back to the build with 63000 |

The release candidate's image,
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-rc3-28f575daf92f`
(`sha256:1f429889ab2e47efe62371b8978dde4bec5b4ff409df88c1b1372b56aebb9312`), was the one checked
first. As before, the tag above is a second build of an image from the same binaries, after the cold
build, so its digest differs.

### The sequence

All times UTC.

1. **Ahead of the stop.** No observe or soak run was in progress, and the roll applied no ConfigMap.
   `kubectl kustomize` of the base, with this tree's `kustomization.yaml` in place of the live one,
   differed from the live render in the two node images only.
2. **13:17:51.** The script started and scaled the producer to zero; its pod was gone at 13:18:24. The
   frozen tip, on both nodes: 37093,
   `00000203004f16c4c5c6ff788b7fb82adaab71ffe92587e52b0f44156d1b356c`, with the same `getchaintips`
   and the same `gettripwireinfo`.
3. **13:18.** The two node tags in `kustomization.yaml` moved to the new build; the copy on the host is
   this tree's file, checked by hash. `kubectl diff -k` of the maintenance overlay showed the two node
   images and nothing else. A server-side dry run passed.
4. **13:18:33.** The maintenance overlay applied. Both nodes were ready on the new image at 13:18:46.
5. **Checks on the frozen tip**, both nodes: `imageID` equal to the new image's above; the startup line

   ```
   Signet P2MR rescue lane from height 51000 for elliptic curve checks disabled by the tripwire (VOLEitH v0.2, statement 0x01); network id afd1fcbb77d445f14e06eb1a7dff52807c71d7765c311e6181e698734337b38e
   ```

   with the other startup lines as before; the frozen tip, and `getchaintips` the same as in step 2,
   byte for byte; `gettripwireinfo` the same as in step 2 but for the `height` of its `rescue` object,
   51000 in place of 63000; `getdeploymentinfo` with `p2mr_rescue` buried at 51000, not yet active.
6. **13:18:55.** The base started the producer; its `kubectl diff -k` had been the producer's
   `replicas` from 0 to 1, and the node pods did not roll again. It mined 37094.
7. **Checks after the roll.** The producer's `imageID` as before the roll. The observe run at 13:25:01
   saw both nodes on 37097 and the three pods ready with no restarts.

### Before and after

| | 13:18:24, producer at zero | 13:19:08, producer back | 13:25:01 |
|---|---|---|---|
| block count, both nodes | 37093 | 37094 | 37097 |
| best hash, both | `00000203004f16c4…156d1b356c` | `00000144cee41488…cb2838c42b` | `000000a17850ef9e…0de718a188` |
| connections, each node | 3 | 2 | 3 |

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 37093 | `00000203004f16c4c5c6ff788b7fb82adaab71ffe92587e52b0f44156d1b356c` | 13:17:07 | the frozen tip |
| 37094 | `00000144cee41488265a692aa654dd65ccc1a08c2b31c1905a0115cb2838c42b` | 13:18:55 | the first block after the roll |
| 37095 | `000001dc9b0e45cd77fd9c366d34cec02bd37ecac62bb6085c57b104d3eb3967` | 13:20:35 | |

Node B carried the same height and hash at every reading.

### The two external nodes

Both moved onto the `bitcoind` and `bitcoin-cli` of the release package `ark0-node-m4r` as it is now
published, checked against its `SHA256SUMS`; the binaries of the previous section are kept beside them
as `*.m4r63`, and the M4-S ones still as `*.m4s`. The public node was restarted at 13:19:47 and the
relay at 13:20:13. Each logged the M4-R line above, listed `p2mr_rescue` in `getdeploymentinfo` as
buried at 51000 and gave the same `rescue` object, and followed the tip: at 13:20:51 all four nodes
held 37095, `000001dc9b0e45cd77fd9c366d34cec02bd37ecac62bb6085c57b104d3eb3967`.

### What this roll does not show yet

The rule applies from height 51000. What to check then, on all four nodes: that `getdeploymentinfo`
reports `p2mr_rescue` active, and that a rescue spend with a valid proof goes through while one with
an invalid proof is refused. The operator plans such a spend of its own (`ark0/NETWORK.md`, "The
rescue drill").

### Rolling back this roll

Below height 51000 the roll is fully reversible: stop the producer, set the two node pins back to
`p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-89a87bf7b3e0`, the build with 63000, or to the M4-S
build of the section before it, apply the maintenance overlay, and start the producer. The external
nodes get their `*.m4r63` or `*.m4s` binaries back. From 51000 on, a node rolled back to either build
stops following the chain at the first block with a rescue spend, so that is not a way back.

## 2026-11-02: a second public node

The network has a second public node, `node2.ark0.si` (`ark0/JOIN.md`). It runs the release package
`ark0-node-m4r` as published, follows the chain and serves peers on port 38433; it holds no wallet and
produces no blocks. It synced from the first public node on 2026-11-01, and its name has resolved since
2026-11-02.

Both cluster nodes and the relay now keep a connection to it as well as to the first public node, so
that each public node gets every block straight from the cluster while the other is down:

- `ark0/10-configmap.yaml` gained `addnode=node2.ark0.si:38433` for both nodes. Rendered with
  `render-config.sh --from-live`, the diff against the live ConfigMap was those two lines and the
  comments in the two configurations that speak of the public node; it was applied at 16:04:28 UTC, and the nodes read it at their next start.
- The running nodes were not restarted. At 16:04:29 both were given the same peer with
  `addnode node2.ark0.si:38433 add`; the relay was given it at 16:05:05, and its configuration also
  gained `connect=node2.ark0.si:38433` for its next start.
- A minute later the new node had the two cluster nodes and the relay as inbound peers, besides its own
  connection to the first public node, all four at the same height.

Nothing about the blocks changed. To undo it, remove the two lines, render and apply as above, take the
`connect=node2.ark0.si:38433` line out of the relay's configuration, and run
`addnode node2.ark0.si:38433 remove` on the two cluster nodes and the relay.

## Height 51000: the rescue lane opens (2026-11-14)

From height 51000 a node built with `patches-m4r/` accepts rescue spends (`ark0/NETWORK.md` "Rule change
at height 51000 (M4-R)"). The blocks around it, header times in UTC:

| height | hash | header time | |
|---|---|---|---|
| 50999 | `00000335e3c8ae49ec4264520632cf85d446cd3a49a808b011e4dffc45d4b49b` | 19:20:13 | the last block below the rule |
| 51000 | `000000c9abd1d74d745881b5af553e98d1aac563add104476f0c0e1367853fb2` | 19:21:48 | the first block under it |
| 51006 | `00000191d12f225b4606244ff8ba8d739f66dc6db95583910d24b5eaed199317` | 19:31:16 | six blocks past it |

A node logs nothing when the chain reaches the height; it logs the rescue lane's line at startup. Each of
the five nodes the operator runs had logged that line at its last start before the height, and each
reached 51000 at 19:21:50. On each node, `getdeploymentinfo` at block 50999 listed `p2mr_rescue` as
active, and at block 50998 it did not, as `active` is for the next block. None had another chain tip near
the height.

### The rescue drill, step R4 (2026-11-16)

The rescue was announced for 2026-11-15 08:00 UTC. The operator could not run it then and moved it to
2026-11-16 18:00 UTC. The steps, in UTC on 2026-11-16:

1. **The monitor.** At 17:37 the operator removed the job that had checked the two drill outputs every ten
   minutes since step R3, so that the rescue would not raise its alert.
2. **The scan.** Three scans with the producer running did not finish: in two, a connection to one of the
   remote nodes stalled, and the operator's machine stopped the third. As in step R3, the operator then
   stopped the producer's loop for the scan: from 18:27 to 18:35 for a scan that ran out of time, and
   from 18:37:20 to 18:40:04 for one that went through. That scan read four of the five nodes; all four
   were at height 52803, each held both outputs unspent, and no transaction in their mempools spent them
   or paid to one of the five addresses of the drill seed.
3. **The test.** At 18:40 `testmempoolaccept` on the same four nodes allowed the transaction.
4. **The send.** At 18:40:43 the operator sent it to node A, which took it; node A's own check of the
   blocks after the scan covered one block, 52804. Block 52805, header time 18:41:49, holds it, and the
   five nodes logged the rescue at 18:41:51 or 18:41:53 (`ark0/NETWORK.md` "What the chain shows" under
   M4-R). A node of the M4-S release that the operator ran for the drill, connected to node A only,
   refused the block and stayed at 52804.
5. **The record.** At 19:16:57, with 23 confirmations on those four nodes, the operator wrote the record
   that `ark0/rescue-drill/` now holds alongside the two proofs.

The transaction is `b60bc54fe4a1e911bd1bef58c32e17d3f47de0e65674a497f6c320b45f2d46d4`; it pays 193,468 sats
to an SLH1 address of a new seed and 6,532 sats of fee.

## Executed on 2026-11-16 (M4-T and M4-B roll)

All five nodes moved onto the build of the release `ark0-node-m4tb`, which also carries
`patches-m4t/` and `patches-m4b/`: from height 55000, P2MR leaves of version `0xe2` and an SLH-DSA
signature on every block (`ark0/NETWORK.md` "Rule change at height 55000 (M4-T and M4-B)"). As in the M2
roll, the producer moved too. Its new image also signs each block with the SLH-DSA key in the Secret
`ark0-slh-signer`, from a height set at the roll: 52860. The observe and soak jobs moved to the same
image. Node A's templates now reserve 48000 weight units for the coinbase in place of 16000, so that a
full template still fits once the producer adds the SLH output (`10-configmap.yaml`).

One script carried out the steps in the cluster between 19:06:46 and 19:08:42 UTC, and went through at
its first attempt. The three external nodes followed one at a time between 20:10 and 20:30, and at 20:37
all five nodes had 52822, the first block mined after the roll, in their active chain.

### Images

| Workload | Tag | containerd manifest digest |
|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-m4t-m4b-f012913c9e22`, new | `sha256:633d8eb8c0a2d90174460a497be0fa370ac123d532e85b45e640ab51ea4e82cb` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-f012913c9e22`, new | `sha256:485fe856977ff51509606126abd517171eebf130867534102651e632455fc654` |
| nothing | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-28f575daf92f`, kept | `sha256:39850fb22d45a0b9f82b4d98593d6b2d6cdeda7e26e7b55792f6d64733715245` |
| nothing | `p2mr-miner:v31.1-p2mr-0954c5cca219`, kept | `sha256:299cb73b8842da748b30881e53c798fa3bc4be70e04fac604e0307daafec9409` |

After the roll the kubelet reported the digests of the two new images for the pods of both nodes and of
the producer. The external nodes run the release's `bitcoind` and `bitcoin-cli`, which hash to
`a352d945fce8498b81b2d9406eb3258bbcada73613630db6cff101507430a246` and
`977c1ab17d4330bcde6c595784197f3ab7eaf402833c0fd50651847f24703551`. `README.md` has the build's
verification record, at the end of "Experimental M4-B series".

### The sequence

All times UTC, on 2026-11-16.

1. **19:06:16.** Node A was at 52820. The operator set `ARK0_SLH_BLOCK_FROM` to 52860, 40 blocks ahead,
   in a copy of this tree's `50-miner.yaml` with its three `ARK0_SLH_BLOCK_*` lines put in. The copy
   differs from this tree's file in those three lines only.
2. **19:06:46.** The script started, with both nodes at 52820. By 19:07:08 its first checks had passed.
   Both nodes were on the same tip, by then 52821. On both, block 52805, which holds the rescue of step
   R4, was in the active chain at least six blocks deep, with the rescue transaction in it. The script
   suspended the soak job.
3. **19:07:40.** The producer, scaled to zero, was gone. The frozen tip, on both nodes: 52821,
   `0000000cc6b1df5f8a9c8f748a1d430410856f67e58ff0ce95354c694c4b94a3`.
4. **The configuration.** The ConfigMap, rendered from this tree's `10-configmap.yaml` with
   `render-config.sh --from-live`, differed from the live one only in node A's `blockreservedweight`,
   16000 to 48000, and its comment. It was applied.
5. **The images.** The three tags in `kustomization.yaml` moved to the new build; the rest of the file
   was this tree's. The maintenance overlay changed the image of the five workloads and kept the producer
   at zero. Node B started on the new image at 19:07:56 and node A at 19:07:57; both were ready at
   19:08:17.
6. **Checks on the frozen tip**, both nodes: the new image; the two startup lines of M4-T and M4-B as
   `ark0/NETWORK.md` gives them, with the M4-R line as before; `getchaintips` the same as in step 3;
   `gettripwireinfo` the same but for one more object, `lattice`, with `height` 55000, `leaf_version`
   `e2`, the three outputs `unspent` and `mldsa_disabled_next_block` false; `getdeploymentinfo` the same
   but for `p2mr_lattice_tripwire`, buried at 55000, not yet active. Node A had `blockreservedweight`
   48000 in effect. Both mempools had been empty when production stopped, so no transaction had to be
   sent again. The script also made sure both nodes log the `validation` category, so that they log
   their verdict on the SLH-DSA signature of each block below height 55000.
7. **The producer.** The base started it; its `kubectl diff -k` had been `replicas` from 0 to 1, the four
   `ARK0_SLH_*` settings and the volume for `ark0-slh-signer`. The node pods did not roll again. The
   producer's pod ran the new image, with `ARK0_SLH_BLOCK_FROM` 52860 and the key SHA256 that the nodes
   log at startup, and mined 52822. The script checked block 52805 on both nodes again and set the soak
   job back as it was.
8. **19:08:42.** The script finished. Both nodes held 52822 on top of the frozen tip.

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 52821 | `0000000cc6b1df5f8a9c8f748a1d430410856f67e58ff0ce95354c694c4b94a3` | 19:06:51 | the frozen tip |
| 52822 | `0000007647bb3b9a208f6243c1be83dd365472898d49f6206dc24d8d15c073ab` | 19:08:37 | the first block after the roll |
| 52823 | `000001ecdb3215803d21ca9728ebbcf36a5b04c30c0cce54feb31700a21ca2ff` | 19:10:08 | |
| 52824 | `000000a59ee533cc0267fc1cd7c67bf80de4eaed5b655085f85f8dd24b547364` | 19:11:47 | |

The header times of 52821 and 52822 are 1 minute 46 seconds apart; the producer's pause is 90 seconds. At
19:11:57 both nodes held 52824. At 19:12 the three external nodes, still on the M4-R build, held it too.

### Blocks 52860 and 52861

The operator checked the first two blocks from the start height, each once both nodes had it and agreed
on its hash. In each, the coinbase holds exactly one SLH output, with amount 0
and a script of 7,865 bytes (`OP_RETURN` and the push of 7,861 bytes), right before the witness
commitment output. Both nodes had logged the block's signature as valid (`ark0/NETWORK.md`, "What the
chain shows" under "Rule change at height 55000 (M4-T and M4-B)").

| height | hash | checked |
|---|---|---|
| 52860 | `000002644ba9fc596ea41ea4a0eb07eb7b49e1c08ea3526071ec762a823b70cd` | 20:08:25 |
| 52861 | `00000249c0569587e7d3730203d7d44657190cd62b4f66b97dc8353b1e07ae07` | 20:09:56 |

### The three external nodes

The first public node, the relay and the second public node moved one at a time, with the producer
running, onto the `bitcoind` and `bitcoin-cli` of the release package `ark0-node-m4tb`, checked against
its `SHA256SUMS`. The M4-R binaries are kept beside them as `*.m4r`. On each node a script saved the
mempool, stopped the node, put the two files in place and started it again. Each node then logged the
three startup lines, gave the same `lattice` object and `p2mr_lattice_tripwire` entry as nodes A and B,
had peers again, and still had its tip from before the stop in its active chain.

| node | tip before | restarted | script done | at node A's height |
|---|---|---|---|---|
| the first public node | 52861 | 20:10:40 | 20:10:44 | 52862, at 20:11:43 |
| the relay | 52872 | 20:28:06 | 20:28:25 | 52873, at 20:28:50 |
| the second public node | 52873 | 20:29:18 | 20:29:20 | 52874, at 20:30:15 |

### The mempools

Before its restart the first public node held one transaction; the relay and the second public node held
none. Between 20:30:38 and 20:30:47 each of the three held one, the same one. With the one from before
the restart, that makes two distinct transactions. At 20:36:28 both were offered to node A, which
refused them as already confirmed (`-27`, outputs already in the UTXO set); neither had to be sent again.

### All five nodes

Between 20:36:55 and 20:37:10 each of the five nodes was asked for block 52822. Each had
`0000007647bb3b9a208f6243c1be83dd365472898d49f6206dc24d8d15c073ab` at that height in its active chain,
with 57 confirmations, so its tip was at 52878.

At 20:38 the copy of `10-configmap.yaml` on the host got the same change as the live ConfigMap in step 4.
It was then this tree's file, byte for byte. A render from it with `--from-live` matched the live
ConfigMap exactly; nothing was applied.

### What this roll does not show yet

The rules apply from height 55000. From there a node with them will refuse a block without a valid
SLH-DSA signature and will run P2MR leaves of version `0xe2` at depth one or more. Until then neither
rule refuses a block.

### Rolling back this roll

The images from before the roll stay in the cluster ("Images" above), and the roll kept copies of the
ConfigMap, `kustomization.yaml` and `50-miner.yaml` as they were before it. The external nodes keep their
`*.m4r` binaries.

## Height 55000: the M4-T and M4-B rules apply (2026-11-19)

From height 55000 a node built with `patches-m4t/` and `patches-m4b/` runs P2MR leaves of version `0xe2`
under the lattice tripwire rule and requires the SLH-DSA block signature (`ark0/NETWORK.md` "Rule change
at height 55000 (M4-T and M4-B)"). The blocks around it, header times in UTC:

| height | hash | header time | |
|---|---|---|---|
| 54999 | `000001c9e9ced908cefd03a823f5f5b455fcdf0c9072e022ff9ee4500faa46fa` | 04:41:34 | the last block below the rules |
| 55000 | `000002e1521fdf374b3ffa93448284bb83e6a1f0af4bcfdab9f7ba769fd588d5` | 04:43:06 | the first block under them |
| 55006 | `000000dac588c7e0935fcf89d10bb5d49f65410102cc5eef09f94922a4c32c25` | 04:52:36 | six blocks past it, from which Ark-0 Wallet 0.2.0 offers pq2 outputs |

Block 55000 holds one SLH output in its coinbase. Each of the five nodes the operator runs reached
55000 at 04:43:14 and logged the state of the three lattice tripwire outputs at that height: all three
unspent, ML-DSA-44 checks in leaf version `0xe2` enabled for the next block (`ark0/NETWORK.md` "What the
chain shows" under M4-T and M4-B). On each node, `getdeploymentinfo` at block 54999 listed
`p2mr_lattice_tripwire` as active, and at block 54998 it did not, as `active` is for the next block.
Asked at heights 55000 and 55006, no node reported a chain tip above height 36900 other than the
active one.

## Executed on 2026-12-02 (M5-W and M5-K roll)

All five nodes moved onto the build of the release `ark0-node-m5`, which also carries `patches-m5w/` and
`patches-m5k/`: from height 73000, P2MR leaves of version `0xe4` at depth one or more, whose elliptic curve and
ML-DSA-44 signature checks each stop working once a designated output is spent, and block keys that follow a key anchor (`ark0/NETWORK.md` "Rule change at height 73000 (M5-W and M5-K)").
It also has Bitcoin Core's security fixes in `patches-backports/`. As in the M4-T and M4-B roll, the
producer moved too; the new one keeps its state on a persistent volume, `ark0-producer-state`
(`20-pvcs.yaml`). The observe and soak jobs moved to its image. Node A's templates now reserve 52000
weight units in place of 48000 (`10-configmap.yaml`). At its first start the new build rebuilt each
node's chain state from the genesis block (`ark0/JOIN.md`, "Upgrading a node that already follows
Ark-0").

Before the roll the operator copied the data of both cluster nodes, between 02:36:05 and 02:38:22 UTC.
One script then carried out the steps in the cluster between 02:56:20 and 03:14:23. The three external
nodes followed one at a time between 04:40:42 and 07:38:58, each copied first, and between 07:49:53 and
07:50:09 all five nodes had 66722, the first block the new producer mined, in their active chain.

### Images

| Workload | Tag | Digest |
|---|---|---|
| `nodea-0`, `nodeb-0` | `p2mr-node:v31.1-p2mr-m05-spacing-m1-m2-m3-m4-m4r-m4t-m4b-m5w-m5k-19e743b097d7`, new | `sha256:cb9dedabe4d29ad75fc6ba39a97c8e028ead83a2ca4543b9ff2c0fae26079c6b` |
| producer, observe, soak | `p2mr-miner:v31.1-p2mr-19e743b097d7`, new | `sha256:3e75dfaaa1e913545d6a9a1cd5f748a1e9ec2a91fc22a60312ef2e4e87ec364a` |

The roll script's final record names both images by digest. The node image's digest is that of the
release's image `ghcr.io/duncan0k/ark0-node`. The release's `SHA256SUMS` lists the image manifest, whose
SHA-256 is the image digest (`README.md`, "Prebuilt node").

### The sequence

All times UTC, on 2026-12-02.

1. **02:36:05. Copies of the data.** A script copied the data directories of both nodes, each after a
   clean stop and without its wallet. Node B went first, with the producer running: it was stopped at
   02:36:13 and was back on node A's tip, 66707, at 02:36:29. Then the producer was scaled to zero, and
   the tip froze at 66708, `00000129ef81d130b14081d76848ab9e00e6ac1a65a950b7612ef88e20a7b3e0`, on both
   nodes. Node A stopped cleanly at 02:37:09 and was ready on the frozen tip at 02:37:54, and at 02:38:17
   both nodes had 66709, `000002f2492516b1faee2d53be584f0ba4e3d195c3a7bc9bc9f59021fdee5725`. For each
   copy, the file list after a trial unpack was the one taken when it was packed, byte for byte. The
   script finished at 02:38:22, with the observe and soak schedules as before.
2. **02:46 and 02:55. Checks before the roll.** Both StatefulSets had the RollingUpdate strategy with
   partition 0, the producer's Deployment was not paused, no Job was running, and the observe and soak
   CronJobs were not suspended. The second check followed an observe run.
3. **02:56:20.** The script of the roll started. By 02:56:44 it had checked the old producer, its own
   inputs, the images and the rendered plans.
4. **02:57:43.** The producer had stopped. The frozen tip, on both nodes: 66721,
   `000001882011124d6bb136c47577b1492de739f2d405c01d485e2316c16f5d9b`. The script saved the transactions
   in both mempools.
5. **02:57:47. The configuration.** Node A's `blockreservedweight`, 52000 in place of 48000, and a setting
   that retains the logs went into the configuration that the nodes read at their next start.
6. **03:13:03. The rebuild.** Both nodes had started on the new image, rebuilt their chain state ("The
   rebuild of the chain state" below), recorded the rebuild as complete and come back on the frozen tip.
   During the rebuild each had logged again the activation of the M3 rules at height 30000 and of the M4-T
   rules at height 55000, with the tripwire outputs unspent at those heights. Of the five distinct
   transactions saved in step 4, the script sent three to node A again; node A refused none.
7. **03:13:36. The producer.** The new producer, with its state on the persistent volume
   `ark0-producer-state` (`20-pvcs.yaml`), mined 66722,
   `000000523450a15afe2d021a1ca8ef0f99369053c3eed206387de06cf2edd41b`, and both nodes held it.
8. **03:14:17. Observation.** The first run of the observe job on the new image passed its checks and
   raised no block key alert. Its reading of `getblockkeyinfo` at 03:13:46, the same on both nodes:
   `height` 73000; the initial anchor as `anchor`, `unspent`, created at 56821; `pending` and `last_change`
   null; `migration` with `validated` true and `since` 66721; for the next block, the keys of M2 and M4-B.
   The soak job moved to the new image, and five deployment files on the host that the script had checked
   moved to their new versions.
9. **03:14:23.** The script restored the two schedules and finished.
10. **Checks after the roll.** The scheduled observe run at 03:15 found both nodes on 66722 with the same
    tip and the three pods ready with no restarts, raised no block key alert and sent its heartbeat; the
    heartbeat check was `up`, its last ping at 03:15:03. The `ark0trial` user was then checked from a
    one-off pod that ran the producer image, mounted only the `bitcoin.conf` of the Secret `ark0-trial-rpc`
    and was removed after the run. A first run at 03:16:04 could not connect to node A. With a wait of five seconds added at its start, a
    run at 03:16:36 got answers to `getblockkeyinfo`, `getblocktemplate` and `validateaddress`, and HTTP 403 for
    `getblockcount`, `walletprocesspsbt` and `submitblock`. `getblockkeyinfo` gave `height` 73000 and the
    cold key SHA256 and initial anchor of `ark0/NETWORK.md`.

### The rebuild of the chain state

At its first start on a data directory that an earlier build used, the M5 build rebuilds the chain state
from the blocks on disk, from the genesis block, and then records the rebuild as complete; from then on
`getblockkeyinfo` reports `migration.validated` true and, as `migration.since`, the height at which that
was recorded (`ark0/JOIN.md`, "Upgrading a node that already follows Ark-0"). Node A began its rebuild at
02:57:58 and recorded it as complete at 03:12:03, 845 seconds later. Of those, 156 seconds, from 02:57:58
to 03:00:34, went on loading its wallet; it then connected the 66,721 blocks again, one by one, in about
11.5 minutes. Node B began connecting blocks at 02:57:55, without that wait. By 03:13:03 both had
recorded the rebuild and were back on the frozen tip.

The release notes give 19 seconds on four CPU cores and 49 seconds on half a core for a rebuild at height
60516. Those figures come from a node without a wallet. Node A's `ark0` wallet receives the reward of every block
(txcount 67,375), so connecting each block again also writes to the wallet. That is the likely cause of
the difference; it was not measured on its own. On the external nodes the rebuild, up to its record as
complete, took about 2.5 minutes on the first public node, about 6.5 minutes on the relay, which holds
a wallet, and about 2 minutes on the second public node. Their
rolls allowed a rebuild 1200 seconds and would have stopped one that made no progress for 600 seconds;
node A's 845 seconds were within that bound too.

### Blocks after the roll

| height | hash | header time | |
|---|---|---|---|
| 66721 | `000001882011124d6bb136c47577b1492de739f2d405c01d485e2316c16f5d9b` | 02:57:15 | the frozen tip |
| 66722 | `000000523450a15afe2d021a1ca8ef0f99369053c3eed206387de06cf2edd41b` | 03:13:22 | the first block of the new producer |

The header times of 66721 and 66722 are 16 minutes 7 seconds apart. Blocks 66723 and 66724 followed with
header times 03:15:05 and 03:16:37, 103 and 92 seconds after the block before each. Earlier, when the producer was scaled
to zero for the copies before the roll, 66708 and 66709 had header times 02:36:35 and 02:38:11,
96 seconds apart, where 92 to 93 seconds are usual.

### The three external nodes

The first public node, the relay and the second public node moved one at a time onto the M5 build, with
the producer running. On each, a first step prepared the configuration for the next start and kept the
original beside it, without a restart: on the first public node from 04:33:22 to 04:33:26, on the relay
from 06:04:58 to 06:05:08 and on the second public node from 07:34:04 to 07:34:06. A script then stopped
the node cleanly, copied its data directory, with file lists that matched byte for byte, and started the
node again on the same tip. The roll followed: the node restarted on the new build and rebuilt its chain
state, recording the rebuild as complete ("The rebuild of the chain state" above), and its mempool was
saved before and after.

| node | copy: stopped, back on its tip | tip at the copy | roll | rebuild confirmed | after the roll |
|---|---|---|---|---|---|
| the first public node | 04:39:58, 04:40:09 | 66776 | 04:40:42 to 04:43:49 | 04:43:29 | 66779, 4 connections |
| the relay | 06:10:10, 06:10:27 | 66833 | 06:10:54 to 06:18:02 | 06:17:42 | 66838, 2 connections |
| the second public node | 07:36:13, 07:36:18 | 66887 | 07:36:48 to 07:38:58 | 07:38:51 | 66889, 4 connections |

After its roll each node was on node A's chain. The first public node held 66779,
`00000132dc098c1d5254a5f0818f2717148c5f7fff53d9bb0c715a44ab77036d`, as node A did; node A had the relay's
66838, `0000036b3f2d9a6a418de7813d66241fd04a0eeb4553250b0058376c07fc21c8`, and the second public node's
66889, `000001985cfecaf24e476b6c944aa0dbe6dc1abc7837940739c8bc02ecac4129`. On each, `getblockkeyinfo` was
the same as on node A but for `migration.since`, the height at which the node recorded its rebuild as
complete: 66777, 66834 and 66888, against 66721 on node A; on the relay, which had already reached 66839
when the two were compared, also the tip and `next_block`. During its rebuild each node logged again the
activation of the rules at heights 30000 and 55000, with the tripwire outputs unspent at those heights. At
04:44:45, after the first public node's roll, the relay, still on the M4-T and M4-B build, was at 66779
with 2 connections.

### The mempools

The two cluster nodes' mempools, saved when production stopped, held five distinct transactions between
them; after the rebuild the script sent three of them to node A again, and node A refused none (step 6
above).

Each external node's mempool was saved before and after its roll, six copies in all, each complete. The
copies taken after the roll held 58 transactions on the first public node, 59 on the relay and 58 on the
second public node. The six copies reached node A's host unchanged, 368 files, each checked by its
SHA256. Between 07:44:41 and 07:49 a script offered node A the 66 distinct transactions in them. Node A
took 58 and refused 8 as already confirmed (`-27`, outputs already in the UTXO set); it refused none for
any other reason, and none timed out.

### All five nodes

The script of the cluster's roll ended by naming the block for a check on all five nodes:
`verify 66722 000000523450a15afe2d021a1ca8ef0f99369053c3eed206387de06cf2edd41b`. Each node was asked for
block 66722 in turn, the checks completing at 07:49:53 on node A, 07:49:56 on node B, 07:50:00 on the
first public node, 07:50:06 on the relay and 07:50:09 on the second public node. Each had that hash at that height in its active chain,
with 175 confirmations, so its tip was at 66896.

### What this roll does not show yet

M5-W and M5-K apply from height 73000. From there a node with them runs P2MR leaves of version `0xe4` at
depth one or more, refuses a block without the reference to the key anchor in its coinbase, and checks
both block signatures under the keys that the block's ancestors name. Below that height neither rule
refuses a block. The producer will add the reference to its blocks from a height of at most 71080, so
that the references can be checked on the chain before they are required (`ark0/NETWORK.md`, "M5-K:
block keys follow a key anchor"). At tip 66722, `last_change` and `pending` in `getblockkeyinfo` were
null: no key change had been made, and none was pending. After height 73000 and before the first change,
the operator plans a key change that names the keys in force as their own replacement. The first change,
of the ML-DSA-44 key, is planned to land at height 80000.

### Rolling back this roll

Before the roll the operator copied the data directory of each node after a clean stop: node B at 66707
and node A at 66708, neither copy with a wallet, the first public node at 66776, the relay at 66833 and
the second public node at 66887. It keeps the copies of nodes A and B until the chain is past height
71080, and those of the external nodes until it is past height 73000. The external nodes keep their
configuration from before the roll beside the new one. A node of the M4-T and M4-B build follows the chain
without checking M5-W or M5-K, and stops at the first block signed by a new key.
