# Joining Ark-0

Ark-0 is the experimental custom signet described in [`NETWORK.md`](NETWORK.md). It now has
two public nodes, so instead of only replaying the snapshot offline you can run the patched
node yourself, connect it, and check the P2MR rules against your own copy of the live chain.

Before you start:

- **One party produces every block.** The signet challenge is a 1-of-1 multisig and only the
  operator holds the key, and it alone holds the ML-DSA-44 block key that M2 requires from height
  20000 and the SLH-DSA block key that M4-B requires from height 55000, and also the cold key that,
  from height 73000, signs the transactions by which M5-K replaces those two block keys. Your node
  verifies every block but cannot produce one. Ark-0 is not a decentralized network.
- **It is a test network for trying things out.** It may be reset at any time.
- **The explorer and the faucet are the operator's too.** A block explorer at
  <https://explorer.ark0.si> shows blocks and transactions, with P2MR spends taken
  apart, and a faucet at <https://faucet.ark0.si> gives out coins to try P2MR with
  (section 4). You need neither of them to follow the chain or to check its P2MR rules.
- **Rule changes are announced in this repository before they apply.** The latest ones, milestones
  M5-W and M5-K, apply from height 73000 ("Rule change at height 73000 (M5-W and M5-K)" in
  `NETWORK.md`, which also says when the chain is expected there). From there nodes run P2MR leaves
  of version `0xe4`, whose elliptic curve and ML-DSA-44 signature checks each stop working once a
  designated output is spent, and take the two post-quantum block keys from the chain, where the
  operator can replace them. M5-W is a soft fork, and so is M5-K until the first block signed by a
  new key, planned for height 80000, where a new ML-DSA-44 key comes into force. **That block is a
  hard fork:** a node built with `patches-m2/` but without `patches-m5k/`, such as the M4-R build
  and the M4-T and M4-B build that this guide described before M5, stops following the chain at
  that block's parent, so upgrade before then, and before height 73000 to check both rules from
  their first block (section 1). The ones before, milestones M4-T and M4-B, apply from height 55000
  ("Rule change at height 55000 (M4-T and M4-B)" in `NETWORK.md`),
  which the chain reached on 2026-11-19. From there nodes run P2MR
  leaves of version `0xe2`, whose ML-DSA-44 signature checks stop working once one of three designated
  outputs is spent, and require an SLH-DSA signature on every block. Both are soft forks: a node built
  with `patches-m4r/` but without `patches-m4t/` and `patches-m4b/` keeps following the chain, up to the
  first block signed by a new key, but checks neither rule. The one before, M4-R, applies from height
  51000 ("Rule change at height 51000 (M4-R)"),
  which the chain reached on 2026-11-14. From there, in P2MR leaves of
  version `0xe0`, nodes accept a zero-knowledge proof that the spender knows the seed behind a key in
  place of an elliptic curve signature. **It is a hard fork:** a node built with `patches-m3/` but
  without `patches-m4r/` stops following the chain at the first block that uses it, block 52805, so
  upgrade it (section 1; section 5 has the steps for a node that has already stopped). M4-S applies
  from height 32000 ("Rule change at height 32000 (M4-S)"). From
  there nodes check `OP_CHECKSLHDSA128S`, an SLH-DSA signature check in P2MR leaves. M3 applies from
  height 30000 ("Rule change at height 30000 (M3)"). From there nodes run P2MR leaves of version `0xe0`,
  whose elliptic curve signature checks stop working once one of two designated outputs is spent; the
  operator spent one of them in a drill on 2026-10-30. M2 and M1 have applied since heights 20000 and
  8600. Those four are soft forks: a node built without `patches-m4/` keeps following the chain (an M3
  build only up to the first rescue spend of M4-R) but does not check the SLH-DSA signatures or relay the
  spends that use them, a node without `patches-m3/` does not run those leaves or check their rule, a
  node without `patches-m2/` does not check the block signatures, and a node without `patches-m1/` does
  not enforce M1 and does not relay the spends that use it. A new challenge would be a new network, and
  everyone would start again.

## 1. Get the node

A stock Bitcoin Core cannot follow Ark-0. It does not enforce the P2MR rules, and it rejects the block at
height 8064, because from that height Ark-0 retargets its difficulty against 90 seconds per block (see
"Parameters" in `NETWORK.md`). The node this guide describes is Bitcoin Core v31.1 with thirteen patch
sets: the consensus series in `patches/`, the wallet series in `patches-m05/` (section 4 uses it), the
retarget patch in `patches-spacing/`, the M1 series in `patches-m1/`, the M2 series in `patches-m2/`, the
M3 series in `patches-m3/`, the M4-S series in `patches-m4/`, the M4-R series in `patches-m4r/`, the
M4-T series in `patches-m4t/`, the M4-B series in `patches-m4b/`, the M5-W series in `patches-m5w/`, the
M5-K series in `patches-m5k/` and the security fixes from Bitcoin Core's 31.x branch in
`patches-backports/`, applied in that order. Since 2026-11-16 the operator's nodes have run the first
ten; they move to all thirteen before height 73000. You can take the build with all thirteen prebuilt,
as binaries or as a container image, or build it yourself; the rest of this guide works the same with
either.

On Windows, macOS and Linux there is a way without commands: the witness program of the release
`<witness release>` (released `<witness release date>`) runs a build of the node with all thirteen
patch sets and shows what that node reports (`witness/README.md`). Release 0.4.0 runs a build with
the ten patch sets up to `patches-m4b/`. Release 0.3.0 runs a build with the eight patch sets up to
`patches-m4r/`, which checks neither M4-T nor M4-B. Neither release checks M5-W or M5-K, and both
follow Ark-0 only up to the first block signed by a new key. Earlier releases run a build with the
six patch sets up to `patches-m3/`, which
stops following Ark-0 at the first block with a rescue spend, from height 51000 on. This guide does
not cover the witness program.
<!-- M5K-TBD: Confirm the witness release, date and download link after publication. -->

### Prebuilt binaries or image

The release [`ark0-node-m5`](https://github.com/duncan0k/bitcoin-p2mr-patches/releases/tag/ark0-node-m5)
has the binaries for x86_64 Linux, built from all thirteen patch sets, `SHA256SUMS` and its signature
`SHA256SUMS.asc`. Download the three into an empty directory, with the release key from this
repository, and check the signature:

```bash
R=https://github.com/duncan0k/bitcoin-p2mr-patches
M5="$R/releases/download/ark0-node-m5"
KEY=https://raw.githubusercontent.com/duncan0k/bitcoin-p2mr-patches
curl -fsSL --remote-name-all "$M5/ark0-node-m5-x86_64-linux-gnu.tar.gz" \
  "$M5/SHA256SUMS" "$M5/SHA256SUMS.asc" \
  "$KEY/ark0-node-m5/ark0/release-signing-key.asc"
gpg --import release-signing-key.asc
gpg --verify SHA256SUMS.asc SHA256SUMS
```

`gpg` has to report a good signature from `Ark-0 release signing key (duncan0k)`
and end with this line:

```
Primary key fingerprint: 025D 989B 68FF 923F 8EF6  9D4B 28F6 5A19 58A2 361A
```

The same key is published at <https://github.com/duncan0k.gpg>, with the same fingerprint. The
warning that the key is not certified with a trusted signature is expected. Then check the
archive, unpack it, and check the binaries too; each command runs only if the one before it
succeeded:

```bash
sha256sum --ignore-missing -c SHA256SUMS &&
  tar -xzf ark0-node-m5-x86_64-linux-gnu.tar.gz &&
  sha256sum --ignore-missing -c SHA256SUMS
```

The binaries are linked against the system's C and C++ runtimes, libevent and SQLite. They need
glibc 2.39 or later (2.34 for `bitcoin-cli`) and the C++ runtime of GCC 13.2 or later: Ubuntu 24.04
and Debian 13 have both, Ubuntu 22.04 and Debian 12 do not. On Ubuntu 24.04 or Debian 13, install the
libraries with
`sudo apt-get install libevent-core-2.1-7t64 libevent-extra-2.1-7t64 libevent-pthreads-2.1-7t64 libsqlite3-0`.
<!-- M5K-TBD: Measure the runtime requirements again once the release build is available. -->
Wherever this guide says `./build/bin/`, use `ark0-node-m5/bin/` instead. The archive's
`PROVENANCE.txt` lists the patch sets, toolchain, tests and binary hashes. `bitcoind -version`
reports `v31.1.0` and does not name the patch sets; section 3 shows how to check which rules a
node has. The release before, `ark0-node-m4tb`, has the build with the first ten patch sets: it
keeps following Ark-0 past height 73000 without checking M5-W or M5-K, and stops at the first block
signed by a new key. `ark0-node-m5` also has Bitcoin Core's fixes for four published vulnerabilities,
in `patches-backports/`; `ark0-node-m4tb` does not.

The image is `ghcr.io/duncan0k/ark0-node`, also for x86_64, with the libraries in it. Pull it by
its digest, the hash on the line of `SHA256SUMS` that names `ark0-node-m5-image-manifest.json`, so
that what you run is what the signature covers. In the directory where you checked `SHA256SUMS`:

```bash
M5_MANIFEST=ark0-node-m5-image-manifest.json
M5_DIGEST=$(awk -v name="$M5_MANIFEST" '$2 == name || $2 == "*" name { print $1 }' SHA256SUMS)
M5_IMAGE="ghcr.io/duncan0k/ark0-node@sha256:$M5_DIGEST"
test -n "$M5_DIGEST" && docker pull "$M5_IMAGE"
```

The image runs `bitcoind` and has `bitcoin-cli` too. Give it a directory of your own as `/data`,
with the `bitcoin.conf` of section 2 in it, and run it as yourself, so that the files it writes
there stay yours:

```bash
mkdir ark0-data        # put the bitcoin.conf of section 2 in it first
docker run -d --name ark0 --user "$(id -u):$(id -g)" -v "$PWD/ark0-data:/data" \
  "$M5_IMAGE" -datadir=/data -printtoconsole
docker exec ark0 bitcoin-cli -datadir=/data getblockchaininfo    # a few seconds later, once it has started
```

With the image, the container is the node: skip the `bitcoind` command of section 2, use
`docker exec ark0 bitcoin-cli -datadir=/data` wherever this guide says `./build/bin/bitcoin-cli`
(in section 4, `cli() { docker exec ark0 bitcoin-cli -datadir=/data "$@"; }`), and stop and start
the node with `docker stop -t 60 ark0` and `docker start ark0`. `debug.log` is in
`ark0-data/signet/`.

### Build from source

```bash
git clone https://github.com/duncan0k/bitcoin-p2mr-patches.git
git clone --branch v31.1 --depth 1 https://github.com/bitcoin/bitcoin.git
(cd bitcoin-p2mr-patches/patches && sha256sum -c ../SHA256SUMS)
(cd bitcoin-p2mr-patches/patches-m05 && sha256sum -c ../SHA256SUMS-m05)
(cd bitcoin-p2mr-patches/patches-spacing && sha256sum -c ../SHA256SUMS-spacing)
(cd bitcoin-p2mr-patches/patches-m1 && sha256sum -c ../SHA256SUMS-m1)
(cd bitcoin-p2mr-patches/patches-m2 && sha256sum -c ../SHA256SUMS-m2)
(cd bitcoin-p2mr-patches/patches-m3 && sha256sum -c ../SHA256SUMS-m3)
(cd bitcoin-p2mr-patches/patches-m4 && sha256sum -c ../SHA256SUMS-m4)
(cd bitcoin-p2mr-patches/patches-m4r && sha256sum -c ../SHA256SUMS-m4r)
(cd bitcoin-p2mr-patches/patches-m4t && sha256sum -c ../SHA256SUMS-m4t)
(cd bitcoin-p2mr-patches/patches-m4b && sha256sum -c ../SHA256SUMS-m4b)
(cd bitcoin-p2mr-patches/patches-m5w && sha256sum -c ../SHA256SUMS-m5w)
(cd bitcoin-p2mr-patches/patches-m5k && sha256sum -c ../SHA256SUMS-m5k)
(cd bitcoin-p2mr-patches/patches-backports && sha256sum -c ../SHA256SUMS-backports)
cd bitcoin
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch ../bitcoin-p2mr-patches/patches-m3/*.patch \
       ../bitcoin-p2mr-patches/patches-m4/*.patch ../bitcoin-p2mr-patches/patches-m4r/*.patch \
       ../bitcoin-p2mr-patches/patches-m4t/*.patch ../bitcoin-p2mr-patches/patches-m4b/*.patch \
       ../bitcoin-p2mr-patches/patches-m5w/*.patch ../bitcoin-p2mr-patches/patches-m5k/*.patch \
       ../bitcoin-p2mr-patches/patches-backports/*.patch
cmake -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTS=OFF -DENABLE_WALLET=ON -DBUILD_GUI=OFF -DWITH_ZMQ=OFF -DENABLE_IPC=OFF
cmake --build build -j"$(nproc)"
```

The build needs cmake 3.22 or later, GCC 12.1 or later (Ubuntu 22.04's default GCC 11 is too
old) or Clang 17 or later, pkgconf, libevent, the Boost headers and SQLite. On Debian or Ubuntu:
`sudo apt-get install build-essential cmake pkgconf python3 libevent-dev libboost-dev libsqlite3-dev`.
It also needs Rust 1.97.0 exactly, `rustc` and `cargo`, for the verifier of the M4-R series: with
rustup, `rustup toolchain install 1.97.0 --profile minimal`, which the series' `rust-toolchain.toml`
then selects; without rustup, those two on the `PATH`. The build uses only the crates vendored in
the series and downloads nothing.
`git am` needs a committer identity; if git has none, run it as
`git -c user.name=you -c user.email=you@example.com am ...`.

`patches/` and `patches-spacing/` alone, the build this guide described before M1, still follow Ark-0,
but such a node does not check the M1 signatures, and it has no P2MR wallet for section 4. A node built
without `patches-m2/`, as this guide described before M2, follows Ark-0 too, but does not check the block
signatures from height 20000 on. One built without `patches-m3/`, as this guide described before M3,
follows it as well, but does not run leaves of version `0xe0` or check their rule from height 30000 on.
One built without `patches-m4/`, as this guide described before M4-S, follows it too (up to the first
rescue spend, below), but does not check `OP_CHECKSLHDSA128S` from height 32000 on. But one built without
`patches-m4r/`, as this guide described before M4-R, stops at the first block with a rescue spend, which
can come from height 51000 on (section 5). One built without `patches-m4t/` and `patches-m4b/`, as this
guide described before M4-T and M4-B, follows it too, but from height 55000 on it does not run leaves of
version `0xe2` or check the SLH-DSA block signature. `patches-m4b/` applies only right after
`patches-m4t/`. One built without `patches-m5w/` and `patches-m5k/`, as this guide described until
M5, follows it too and checks neither rule, but if it has `patches-m2/` only up to the first block
signed by a new key: there every such build stops, whatever else this paragraph says of it.
`patches-m5w/` applies only right after `patches-m4b/`, `patches-m5k/` only right after `patches-m5w/`,
and `patches-backports/` only right after `patches-m5k/`.

### Upgrading a node that already follows Ark-0

Stop the node with `./build/bin/bitcoin-cli stop` and wait until it has exited. Put the new build in
place, prebuilt or built as above, and start it again with the same data directory and `bitcoin.conf`.
With the image, remove the stopped container with `docker rm ark0` and start the new image with the same
`docker run` line after setting `M5_IMAGE` from the signed `SHA256SUMS` as above. The chain stays in
`ark0-data`.

When a build with `patches-m5k/` first starts on a data directory that an earlier build used, it
rebuilds the node's chain state from the blocks on disk, from the genesis block, whatever the node's
height. `debug.log` then has this line

```
Signet block keys: this chain state was not built under the M5-K rules from the genesis block; rebuilding it from the blocks on disk, as -reindex-chainstate does
```

While it rebuilds, `getblockchaininfo` shows `blocks` counting up from 0 and `initialblockdownload`
true. Let it finish. Once the node is out of initial block download again and has written its chain
state to disk, it records that the rebuild is complete and logs

```
Signet block keys: the chain state is now built under the M5-K rules from the genesis block
```

From then on `./build/bin/bitcoin-cli getblockkeyinfo` reports `migration` with `validated` true and
`since` equal to the height at which that was recorded, and later starts are as quick as before. If the
node is stopped before that line is logged, the next start rebuilds from the beginning again. The
rebuild checks every block again under the rules of the new build, as `-reindex-chainstate` would, so
none of the single starts with `-reindex-chainstate` that section 5 names is needed on the way to this
build, whichever build the node ran before: those are for upgrades to the earlier builds. If you have
set `-assumevalid`, remove it first, or the script checks below that block are skipped, as at any
start.

A pruned node that has deleted block files cannot rebuild from its disk. At its first start it stops,
with an error that asks for `-reindex`. Start it once with `-reindex`: it fetches the whole chain again
from its peers and checks it as a new node does.

## 2. Configure it

Give the node a data directory of its own. Every signet, Ark-0 included, keeps its chain in the
same `signet/` subdirectory, so if this machine already runs Bitcoin Core, do not reuse its
`~/.bitcoin`: create an empty directory, put the file below in it as `bitcoin.conf`, and add
`-datadir=<that directory>` to every `bitcoind` and `bitcoin-cli` command in this guide. On a
machine without Bitcoin Core, `~/.bitcoin/bitcoin.conf` is fine.

```ini
signet=1
listen=0

[signet]
signetchallenge=5121026fc5d8e79a9fbc8bc3dea07d82641d16717ce0b000c13c512d8e8c1788c6e5da51ae
signetpowtargetspacing=90@8064
addnode=node.ark0.si:38433
addnode=node2.ark0.si:38433
```

The first two settings under `[signet]` are rules of the network. With another challenge your
node is on a different signet altogether; without the spacing option it stops following Ark-0
at height 8064. Set both before the first start.

`node.ark0.si` and `node2.ark0.si` are two nodes run by the operator. Each listens on port 38433,
over IPv4 only, and offers peer-to-peer connections and nothing else. Your node only needs an
outgoing connection to one of them; listing both keeps it following the chain while one is down,
and `listen=0` keeps it from accepting incoming ones.

Start the node and follow its progress:

```bash
./build/bin/bitcoind -daemonwait
./build/bin/bitcoin-cli getblockchaininfo
```

The chain is small, so the first sync takes minutes rather than hours.

## 3. Check that it is Ark-0

- At startup, `debug.log` (under `signet/` in the data directory) has these lines; another
  magic means another challenge:

  ```
  Signet P2MR tripwire rules from height 30000 in leaf version 0xe0; tripwire outputs 4319a38c0842846474ff038b54f22aec844147a97c2abc462bfb92957c1bc3a0:1 (BIP-341 NUMS) and 8991bb83673474b7c324f303365479c093d0b34f5e7d7ddf0648bcfdb1d42495:0 (drill key SHA256 077556bdd8807450ae70c372505543fdce8f6e97b51cc827a576a17233839cc2)
  Signet P2MR lattice tripwire rules from height 55000 in leaf version 0xe2; tripwire outputs aac5a1fef01545c338de92bceda520684a49682f2ec546900a4dbe99eba8827c:0 (NUMS ML-DSA-44, pk SHA256 591dae318a0fdde81a590eab8c8581e07657d2c30b97cf31d87bafe636c92805), aac5a1fef01545c338de92bceda520684a49682f2ec546900a4dbe99eba8827c:1 (destroyed key, pk SHA256 c7a02f1f92cb9b73dc324dab81e85737b43cbc06acf8c3d959e68153eaa1df44), aac5a1fef01545c338de92bceda520684a49682f2ec546900a4dbe99eba8827c:2 (drill key, pk SHA256 5237bdf62ebe594076000f2231b7fcf741e01a7482ffa64f50cc3ce14c28b495)
  Signet P2MR standing tripwire rules from height 73000 in leaf version 0xe4; elliptic curve tripwire 4319a38c0842846474ff038b54f22aec844147a97c2abc462bfb92957c1bc3a0:1 (BIP-341 NUMS); ML-DSA-44 tripwire aac5a1fef01545c338de92bceda520684a49682f2ec546900a4dbe99eba8827c:0 (NUMS ML-DSA-44, pk SHA256 591dae318a0fdde81a590eab8c8581e07657d2c30b97cf31d87bafe636c92805)
  Signet difficulty retargets against 90 s per block from height 8064
  Signet blocks need an ML-DSA-44 block signature from height 20000, by the key whose SHA256 is eee8548f51f25492de3ae430b7ce7ec549edfaa663b8f577f026ce0498fdd6ad
  Signet SLH-DSA block signature required from height 55000, public key SHA256 a64c10772542226abe2b1495b2576f50773d3725c5065f48abb5d4559fdef569
  Signet block keys follow a key anchor from height 73000: anchor cf1d2338013a4698c2fd89a4b4c869738e359e29dbc3b89d9c13c4548f5e0082:0, cold key SHA256 0b182ee0161a35b37abda74a21b0fbf1baad0553e8a96dd200d87ee6a88fb48f, anchor script 52204f58036ac0d456d022db533294b188974be82d65a575ce9e97ef5769a6356830, change delay 1920 to 20160 blocks, announce bit 6, landing bit 5
  Signet derived magic (message start): 40e8e404
  P2MR consensus rules active from height 1
  P2MR ML-DSA-44 rules active from height 8600
  P2MR SLH-DSA-SHA2-128s rules active from height 32000 (leaf versions 0xc0, 0xe0, 0xe2, 0xe4)
  Signet P2MR rescue lane from height 51000 for elliptic curve checks disabled by the tripwire (VOLEitH v0.2, statement 0x01); network id afd1fcbb77d445f14e06eb1a7dff52807c71d7765c311e6181e698734337b38e
  ```

  The SLH-DSA line lists the leaf versions that have the check, not when each starts: `0xe2` runs
  from height 55000 and `0xe4` from height 73000. The two block signature lines name the keys of M2
  and M4-B, the first keys in force; `getblockkeyinfo`, below, reports the keys in force now.

- `./build/bin/bitcoin-cli getblockhash 1264` returns
  `00000036e6e81d9884217ca9918e38b9683617b41195a6d4ccc4c4696b31e9d4`, the last block of the
  snapshot in `snapshot/`. The genesis hash is the same on every signet and proves nothing.
- `./build/bin/bitcoin-cli getdeploymentinfo` lists `p2mr` as a buried deployment, active
  from height 1, `p2mr_mldsa44` as one active from height 8600, `p2mr_tripwire` as one with
  height 30000, `p2mr_slhdsa128s` as one with height 32000, `p2mr_rescue` as one with height
  51000, `p2mr_lattice_tripwire` as one with height 55000 and `p2mr_standing` as one with height
  73000. The script flags include `P2MR` and `P2MR_MLDSA44`, plus `P2MR_TRIPWIRE` from height
  30000, `P2MR_SLHDSA128S` from height 32000, `P2MR_NO_RESCUE` below height 51000,
  `P2MR_LATTICE_TRIPWIRE` from height 55000 and `P2MR_STANDING` from height 73000.
- `./build/bin/bitcoin-cli gettripwireinfo` reports `height` 30000, `leaf_version` `e0`, the two tripwire
  outputs of "Rule change at height 30000 (M3)" in `NETWORK.md`, each `unspent`, and
  `ec_disabled_next_block` false. After the drill described there, the drill output is `missing` and
  `ec_disabled_next_block` is true. Its `rescue` object reports `height` 51000 and the network id of the
  startup line. Its `lattice` object reports `height` 55000, `leaf_version` `e2`, the three lattice
  tripwire outputs of the startup line, each with its `key_sha256`, its `label` and `state` `unspent`,
  and `mldsa_disabled_next_block` false. After the M4-T drill, once a block holds the operator's spend of
  the drill key's output, that output is `missing` and `mldsa_disabled_next_block` is true whenever the
  next block is at height 55000 or above. A node not yet synced past height 15748, where both tripwire
  outputs were created, reports both as `missing`, and one not yet past height 39971 reports the three
  lattice tripwire outputs as `missing` and logs that at startup; both are expected.
  Its `standing` object reports `height` 73000, `leaf_version` `e4` and the state of each output
  in `ec_tripwires` and `mldsa_tripwires`. The fields `ec_disabled_next_block` and
  `mldsa_disabled_next_block` say which checks are disabled for the next block.
- `./build/bin/bitcoin-cli getblockkeyinfo` reports `height` 73000, `initial_anchor`,
  `cold_key_sha256` and `anchor_script`. Its `anchor` object gives the current anchor's outpoint, the
  height it was created at and its `state`. A node not yet synced past the block that created the
  initial anchor reports that state as `missing` and `next_block` as null. Otherwise `next_block`
  gives the SHA256 of each key for a next block that does not set the landing bit; when the next
  block can land a change, `next_block.step` is `land` and `next_block.landing` gives the keys for a
  block that sets it. While a change is pending, `pending.effective_height` is its landing height,
  and once the block right below that height is in the chain, `pending.intent` says whether it
  announced the change. After a landing height has passed, `last_change.result` is `landed` or
  `lapsed`. `migration.validated` is the check of section 1.
- `./build/bin/bitcoin-cli getpeerinfo` lists `node.ark0.si`, `node2.ark0.si` or both, and once `getblockchaininfo`
  shows `blocks` equal to `headers` and `initialblockdownload` false, your node has caught up.

From there, the commands in sections 5 and 6 of [`REPRODUCE.md`](REPRODUCE.md) give the same
results on your node, with `./build/bin/bitcoin-cli` in place of its `acli` alias: they confirm
that P2MR is active and decode the P2MR script-path spend at height 123. Sections 7 and 8
replay the rejected blocks and transactions; follow them on a separate node started from the
snapshot, as that document describes, rather than rewinding the node you use to follow the
chain.

## 4. Get coins and spend them from P2MR

This needs the wallet series in `patches-m05/`, which both ways of getting the node in section 1
include. A node built from `patches/` and `patches-spacing/` alone, as this guide said before M1,
lacks it. Rebuild such a node in the `bitcoin/` clone from section 1: update your clone of this
repository with `git -C ../bitcoin-p2mr-patches pull`, run `git am --abort` if an earlier `git am`
stopped halfway, then `git reset --hard v31.1` (it discards any change of your own in that clone),
check all thirteen sets from there as section 1 does, with `../bitcoin-p2mr-patches/` in place of
`bitcoin-p2mr-patches/`, and run its `git am` line and `cmake --build build -j"$(nproc)"`. Then stop
the node with `./build/bin/bitcoin-cli stop`, wait until it has exited, and start it again with
`./build/bin/bitcoind -daemonwait` (both with your `-datadir`, if you use one); it keeps its blocks,
and rebuilds its chain state from them on this first start, as section 1 describes.

BIP 360 defines no descriptor, so the wallet series adds a provisional one, `tmr()`: the tree
syntax of `tr()` without an internal key (`doc/p2mr.md` in the patched tree has the details). The
wallet never hands out P2MR addresses by itself; you import a `tmr()` descriptor and derive them.
The commands below build a two-leaf tree from keys under the new wallet's own extended private key,
each leaf checking one key with `OP_CHECKSIG`. With a data directory of your own, replace the
`cli()` line with `cli() { ./build/bin/bitcoin-cli -datadir="<dir>" "$@"; }`.

```bash
cli() { ./build/bin/bitcoin-cli "$@"; }
cli -named createwallet wallet_name=p2mr load_on_startup=true
XPRV=$(cli -rpcwallet=p2mr listdescriptors true | grep -o 'tprv[1-9A-HJ-NP-Za-km-z]*' | head -n 1)
DESC="tmr({pk($XPRV/0/*),pk($XPRV/1/*)})"
INFO=$(cli getdescriptorinfo "$DESC")
SUM=$(echo "$INFO" | grep -o '"checksum": "[a-z0-9]*"' | cut -d'"' -f4)
PUB=$(echo "$INFO" | grep -o '"descriptor": "[^"]*"' | cut -d'"' -f4)
cli -rpcwallet=p2mr importdescriptors "[{\"desc\": \"$DESC#$SUM\", \"timestamp\": \"now\", \"range\": [0, 99]}]"
FIRST=$(cli deriveaddresses "$PUB" "[0,0]" | grep -o 'tb1z[a-z0-9]*')
SECOND=$(cli deriveaddresses "$PUB" "[1,1]" | grep -o 'tb1z[a-z0-9]*')
echo "$FIRST"
```

`importdescriptors` should answer `"success": true`, and the last command prints a `tb1z` address.
`cli` and the variables live only in this shell. `XPRV` is the extended private key of the new
wallet's descriptors, and these commands pass it as an argument, where other users of the machine
could see it: keep this wallet for Ark-0 test coins.

1. Paste that address into the faucet at <https://faucet.ark0.si> and pass the human
   check. It sends 1 coin, which confirms with the next block. Each address and each visitor can
   claim once in 24 hours, and the faucet pays at most 100 claims in any hour.
   `cli -rpcwallet=p2mr getbalances` shows the coin as `untrusted_pending` until the block and as
   `trusted` after it.
2. Once the coin is `trusted`, spend it from P2MR, here to the second address. Ark-0 has no fee
   estimates, so give the fee rate yourself, in sat/vB:

   ```bash
   cli -rpcwallet=p2mr -named sendtoaddress address="$SECOND" amount=0.5 fee_rate=2
   ```

   The wallet signs through a script path. The input's witness is a 64-byte Schnorr signature,
   the 34-byte leaf script and a 33-byte control block: a control byte (the leaf version, `0xc0`,
   with its lowest bit set) and the 32-byte hash of the other leaf. The change goes to an ordinary
   address of the wallet, which never makes P2MR change.
3. Look the transaction id up in the explorer. For the P2MR input it shows the leaf script, the
   control block and the Merkle root recomputed from them, which has to equal the 32-byte witness
   program of the output being spent. Your node checked the same, and the signature, before it
   accepted the transaction.

To try an `OP_CHECKMLDSA44` leaf (M1) instead, the node's wallet cannot help: it neither makes
nor signs such leaves. [p2mr-ts](https://github.com/duncan0k/p2mr-ts) builds the S1 and S2
outputs and signs their spends ("Experimental: OP_CHECKMLDSA44 leaves" in its README), and your
node relays and checks the result like any other transaction. Use only the trees it builds: as
`NETWORK.md` explains, M1 restricts the spending of an output to committed ML-DSA-44 keys only if
every spendable leaf of its tree requires a valid signature under a key fixed by that leaf, as S1 and
S2 do.

Leaves of version `0xe0` (M3) are no different: the node's wallet neither makes nor signs them.
p2mr-ts builds the S3 outputs and signs spends through either of their leaves ("Experimental:
tripwired leaves (version 0xe0) and the S3 template" in its README), once the chain is six blocks
past height 30000. Pay nothing to such leaves before height 30000: until then they are not
executed, and anyone who knows a leaf and its path in the tree can spend the output through it.

Nor does the node's wallet make or sign leaves with `OP_CHECKSLHDSA128S` (M4-S), and p2mr-ts does
not build them yet. Pay nothing to such leaves before height 32000: until then the byte is
`OP_SUCCESS241`, and anyone who knows the leaf and its path in the tree can spend the output
through it.

Nor does the node's wallet make or sign leaves of version `0xe2` (M4-T). Ark-0 Wallet offers pq2 outputs
from height 55006, in version 0.2.0 and later (`NETWORK.md`, "Rule change at height 55000 (M4-T and
M4-B)"). Do not pay to leaves of version `0xe2` before height 55000: until then they are not executed, so
anyone who knows a leaf and its path in the tree can spend the output through it.

Nor does the node's wallet make or sign leaves of version `0xe4` (M5-W). Pay nothing to such
leaves before height 73000, or to a single leaf, at depth zero, at any height: the leaf is not
executed, and anyone who knows a leaf and its path in the tree can spend the output through it.
The Ark-0 wallets that offer such outputs (`<web wallet release>`, `<desktop standing release>`)
say so in their release notes.
<!-- M5K-TBD: name the wallet releases that offer leaves of version 0xe4 once they are published; drop the sentence for one that is not. -->

Ark-0 Wallet for the desktop, up to version 0.2.0, counts a payment as settled only when the blocks
that confirm it pass its check against the ML-DSA-44 block key of M2, which is fixed in the wallet.
Once another key is in force, it goes on showing payments confirmed under that key as unsettled,
even after five confirmations. Version `<desktop key change release>` knows the new key: upgrade to
it before the first block signed by a new key, planned for height 80000.
<!-- M5K-TBD: name the desktop release that knows the new block key once it is published. -->

Nor does the node's wallet make rescue spends (M4-R). The proofs are made off the node, with the
prover of [ark0-rescue](https://github.com/duncan0k/ark0-rescue), and a rescue gives away the key it
rescues: `doc/p2mr-rescue.md` in the patched tree, "Wallets and operators", says what a wallet has to
do first.

## 5. If something is wrong

- **Stuck at height 8063**, with the next block rejected for its difficulty: the node lacks
  `patches-spacing/` or the `signetpowtargetspacing=90@8064` option.
- **No blocks at all:** check the challenge, then that the node can reach
  `node.ark0.si` or `node2.ark0.si` on port 38433.
- **`getdescriptorinfo` does not know `tmr`:** the node was built without `patches-m05/`, or still
  runs the binary from before; rebuild it and restart it as section 4 says.
- **`getdeploymentinfo` does not list `p2mr_mldsa44`:** the node was built without `patches-m1/`,
  or still runs the binary from before. It follows the chain but does not check the M1
  signatures; rebuild it and restart it as section 4 says.
- **`debug.log` has no `Signet blocks need an ML-DSA-44 block signature` line:** the node was
  built without `patches-m2/`, or still runs the binary from before. It follows the chain but does
  not check the block signatures; rebuild it (section 1) and restart it. If it accepted blocks at or
  above height 20000 before it was upgraded, start it once with `-reindex-chainstate` so that it
  checks them (`-reindex` on a pruned node).
- **`debug.log` has no `Signet P2MR tripwire rules` line, or `gettripwireinfo` answers
  `Method not found`:** the node was built without `patches-m3/`, or still runs the binary from
  before. It follows the chain but does not run leaves of version `0xe0` or check their rule;
  rebuild it (section 1) and restart it. If it accepted blocks at or above height 30000 before it
  was upgraded, start it once with `-reindex-chainstate` so that it checks them (`-reindex` on a
  pruned node).
- **`debug.log` has no `P2MR SLH-DSA-SHA2-128s rules` line, or `getdeploymentinfo` does not list
  `p2mr_slhdsa128s`:** the node was built without `patches-m4/`, or still runs the binary from
  before. It follows the chain but does not check the SLH-DSA signatures; rebuild it (section 1)
  and restart it. If it accepted blocks at or above height 32000 before it was upgraded, start it
  once with `-reindex-chainstate` so that it checks them (`-reindex` on a pruned node).
- **`debug.log` has no `Signet P2MR rescue lane` line, or `getdeploymentinfo` does not list
  `p2mr_rescue`:** the node was built without `patches-m4r/`, or still runs the binary from before.
  Rebuild it (section 1) and restart it: a node built with `patches-m3/` but without
  `patches-m4r/` stops following the chain at the first block with a rescue spend, block 52805.
  An M4-S node needs no reindex for this; an M3 node also needs one start with
  `-reindex-chainstate`, as in the previous item.
- **Stuck at height 50999 or above, with the next block marked invalid:** the node ran without
  `patches-m4r/` when that block came and refused its rescue spend. Rebuild it (section 1), restart
  it, and let it continue with `./build/bin/bitcoin-cli reconsiderblock <hash of that block>`; the
  hash is in `debug.log`, in the line `InvalidChainFound: invalid block=`.
- **`debug.log` has no `Signet P2MR lattice tripwire rules` or no `Signet SLH-DSA block signature
  required` line, `getdeploymentinfo` does not list `p2mr_lattice_tripwire`, or `gettripwireinfo` has no
  `lattice` object:** the node was built without `patches-m4t/` and `patches-m4b/`, or still runs the
  binary from before (the `ark0-node-m4r` release, say). It follows the chain but does not run leaves of
  version `0xe2` or check the SLH-DSA block signature; rebuild it (section 1) and restart it. If it
  accepted blocks at or above height 55000 before upgrading, start it once with `-reindex-chainstate`
  (`-reindex` on a pruned node) so that it checks them.
- **`debug.log` has no `Signet P2MR standing tripwire rules` line, or `getdeploymentinfo` does not list
  `p2mr_standing`:** the node was built without `patches-m5w/`, or still runs the binary from before
  (the `ark0-node-m4tb` release, say). It does not run leaves of version `0xe4`; rebuild it, or take
  the release, and restart it (section 1).
- **`debug.log` has no `Signet block keys follow a key anchor` line:** if `getblockkeyinfo` answers
  `Method not found`, the node was built without `patches-m5k/`, or still runs the binary from before;
  if it answers that the signet block key rules are not enabled on this network, the build has the
  series but not the patch that sets Ark-0's initial anchor and cold key. Either way it checks blocks
  against the fixed keys of M2 and M4-B, and follows the chain only up to the first block signed by a
  new key. Rebuild it, or take the release, and restart it (section 1); on its first start the new
  build checks the whole chain again by itself.
- **The node stays at the block before the first one signed by a new key (height 79999, if the change
  lands as planned), with `AcceptBlock FAILED (bad-signet-pqblk` in `debug.log`:** it lacks
  `patches-m5k/` and still checks blocks against the ML-DSA-44 key of M2. Until it is upgraded it can
  go on asking its peers for the block it refused, so upgrade it (section 1) or stop it. After the
  upgrade, once its chain state is rebuilt, it continues by itself.
- **After the upgrade, `getchaintips` lists that block as `invalid`:** the old build marked it so, which
  it does when it reads the block from a file (`-loadblock` or `-reindex`) rather than from a peer, and
  the rebuild does not clear the mark. Run `./build/bin/bitcoin-cli reconsiderblock <hash of that
  block>`, then let the node download the block again, or import it again.
- **Starting the upgraded node takes longer than usual:** it is rebuilding its chain state from the
  blocks on disk; let it finish, and check `migration.validated` as in section 1. A pruned node that no
  longer has the blocks stops and logs `restart with -reindex`; do that, and it fetches the blocks
  again.
- **`getblockkeyinfo` reports a block in `blocked_on_intent`:** on the best header branch, the node
  lacks a block that announced new keys, and it asks for the blocks after that block only once it has
  stored it. If this lasts, check the connections to the public nodes with `getpeerinfo`.
- **`git am` stops in `patches-m4b/`:** apply `patches-m4t/` right before it, as section 1 does.
- **`git am` stops in `patches-m5w/`, `patches-m5k/` or `patches-backports/`:** apply `patches-m5w/`
  right after `patches-m4b/`, `patches-m5k/` right after it and `patches-backports/` right after
  `patches-m5k/`, as section 1 does.
- **A prebuilt binary does not start**, saying that `GLIBC_2.39` or `GLIBCXX_3.4.32` is not found or
  that `libevent_core-2.1.so.7` cannot be opened: the system is older than the binaries need, or the
  libraries are missing (section 1). Install them, or use the image or a build from source.
- **`createwallet` says `Database already exists`, or a command says `Requested wallet does not
  exist or is not loaded`:** the wallet is left from an earlier run. In a new shell, define `cli`
  again; run `cli loadwallet p2mr` if the wallet is not loaded, then the lines from `XPRV=` on; they
  give the same addresses.
- **`listdescriptors` shows `xprv` rather than `tprv`, or the wallet never sees the faucet's
  coin:** `cli` may be talking to another Bitcoin Core on this machine. Use the `-datadir` form of
  `cli()` and run section 4 again from `createwallet` on. The wallet made on the other node keeps
  its keys there, and the new wallet has other addresses: a coin the faucet already sent can only be
  spent with the old keys, so claim again for the new address once 24 hours have passed. On the
  other node, `unloadwallet p2mr false` unloads the wallet created there and keeps it from loading
  at startup.
- **`sendtoaddress` says `Insufficient funds`:** check `cli -rpcwallet=p2mr getbalances`. If the
  coin is still `untrusted_pending`, wait for the next block.
- Report problems as issues on this repository.
