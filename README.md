# bitcoin-p2mr-patches

Patch series implementing the BIP-360 Pay-to-Merkle-Root (P2MR) spending rules on **Bitcoin Core v31.1**
(milestone M0: no post-quantum signatures). Purpose: give a custom signet P2MR rules that are enforced in
**block validation**, reproducibly.

- Base: `bitcoin/bitcoin` tag `v31.1` (commit `9be056a`)
- Specification: BIP-360 v0.12.1 at `bitcoin/bips` commit `620871a7a442e276a058b487cd8743775fb499a4`
- License: same as Bitcoin Core (MIT)
- Contact: duncan0k <dev@ark0.si>
- Status: experimental. **Not deployed on, and not intended for, mainnet or the public signet** (the
  deployments never activate there).
- Experimental extensions for the Ark-0 test signet. None of them is proposed for Bitcoin.
  - The M1 series in `patches-m1/` adds an ML-DSA-44 signature check in P2MR leaves,
    `OP_CHECKMLDSA44`; BIP-360 defines no post-quantum signature check. It is active on Ark-0 from
    height 8600 and on regtest by default, and never on the default signet, a testnet or mainnet.
    Another custom signet gets it only if it sets `-signetmldsa44`, an option `patches-m3/` adds.
    See "Experimental M1 series" below.
  - The M2 series in `patches-m2/` requires an ML-DSA-44 signature by a fixed key on every block
    from a height on, next to the signet solution: on Ark-0 from height 20000, and on another custom
    signet only if it sets `-signetpqblock`. See "Experimental M2 series" below.
  - The M3 series in `patches-m3/` adds a P2MR leaf version, `0xe0`, whose elliptic curve signature
    checks stop working once one of a few designated outputs is spent. On Ark-0 this applies from
    height 30000, and the operator holds the key of one of its two such outputs and spent it in a
    drill on 2026-10-30, at the announced time. Another custom signet gets it only if it sets
    `-signettripwire`. See
    "Experimental M3 series" below.
  - The M4-S series in `patches-m4/` adds an SLH-DSA-SHA2-128s signature check in
    P2MR leaves, `OP_CHECKSLHDSA128S`. On Ark-0 it applies from height 32000, with a validation
    weight of 5,000 per check; both are fixed. Another custom signet gets it only if it sets
    `-signetslhdsa128s`. See "Experimental M4-S series" below.
  - The M4-R series in `patches-m4r/` adds a rescue lane to leaf version `0xe0`: from a height on,
    an elliptic curve signature check there can instead be passed with a zero-knowledge proof of the
    seed behind the key, carried in the annex. It relaxes the rules, so it is a hard fork. Ark-0
    opens it from height 51000; regtest has it, and another custom signet only if it sets
    `-signetrescue`. See "Experimental M4-R series" below.
  - The M4-T series in `patches-m4t/` adds a P2MR leaf version, `0xe2`, whose ML-DSA-44 signature checks
    stop working once one of three designated outputs is spent; its elliptic curve checks follow the
    tripwire of `0xe0`, and its SLH-DSA checks always work. The M4-B series in `patches-m4b/` requires an
    SLH-DSA-SHA2-128s signature by a fixed key on every block from a height on, next to M2's. On Ark-0 both
    apply from height 55000; patch 113 sets that height, the three outputs and the key. Another custom
    signet gets them only if it sets `-signetlatticetripwire` and `-signetslhblock`. See "Experimental M4-T
    series" and "Experimental M4-B series" below.
  - The M5-W series in `patches-m5w/` adds a P2MR leaf version, `0xe4`, whose elliptic curve and
    ML-DSA-44 signature checks each stop working once their own designated output is spent; on Ark-0
    neither of the two outputs is there for a drill. The M5-K series in `patches-m5k/` takes the block
    keys of M2 and M4-B from the chain, where a transaction signed with a cold key can replace them
    after a delay, instead of from the code. On Ark-0 both apply from height 73000, and the first block
    signed by a new key is a hard fork. Another custom signet gets them only if it sets
    `-signetstanding` and `-signetblockkeys`, each with the options its document names. See
    "Experimental leaf version 0xe4" and "Experimental M5-K series" below.

## Layout

```
patches/            10 git format-patch files, apply in order with git am
patches-m05/        24 further patches, the M0.5 wallet series (see below)
patches-spacing/    1 patch, the retarget spacing Ark-0 uses from height 8064 (see below)
patches-m1/         13 further patches, the experimental M1 series, on Ark-0 from height 8600 (see below)
patches-m2/         6 further patches, the experimental M2 series and a later test of it, on Ark-0 from height 20000 (see below)
patches-m2a/        the first four M2 patches alone: candidate A, without Ark-0's height and key
patches-m2b/        4 patches on top of patches-m2a/: candidate B, not used on Ark-0 (see below)
patches-m3/         11 further patches, the experimental M3 series, on Ark-0 from height 30000 (see below)
patches-m4/         13 further patches, the experimental M4-S series, on Ark-0 from height 32000 (see below)
patches-m4r/        16 further patches, the experimental M4-R1 rescue lane, a hard fork, open on Ark-0 from height 51000 (see below)
patches-m4r-killswitch/ 1 patch on top of patches-m4r/: the rescue lane's kill switch, not part of the series
patches-m4t/        10 further patches on top of patches-m4r/, the experimental M4-T series (leaf version 0xe2), on Ark-0 from height 55000 (see below)
patches-m4b/        8 further patches on top of patches-m4t/, the experimental M4-B series (an SLH-DSA block signature) and the Ark-0 values of both, on Ark-0 from height 55000 (see below)
patches-m5w/        12 further patches on top of patches-m4b/, the experimental standing leaf version 0xe4 (see below)
patches-m5k/        47 further patches on top of patches-m5w/, the experimental M5-K series, block keys that follow a key anchor (see below)
patches-backports/  5 further patches on top of patches-m5k/, commits from Bitcoin Core's 31.x branch that fix four published vulnerabilities (see below)
SHA256SUMS          checksums of the patches
SHA256SUMS-m05      checksums of the M0.5 patches
SHA256SUMS-spacing  checksum of the retarget spacing patch
SHA256SUMS-m1       checksums of the M1 patches
SHA256SUMS-m2       checksums of the M2 patches; SHA256SUMS-m2a and SHA256SUMS-m2b for the candidates
SHA256SUMS-m3       checksums of the M3 patches
SHA256SUMS-m4       checksums of the M4-S patches
SHA256SUMS-m4r      checksums of the M4-R patches; SHA256SUMS-m4r-killswitch for the kill switch
SHA256SUMS-m4t      checksums of the M4-T patches
SHA256SUMS-m4b      checksums of the M4-B patches
SHA256SUMS-m5w      checksums of the patches of leaf version 0xe4
SHA256SUMS-m5k      checksums of the M5-K patches
SHA256SUMS-backports checksums of the upstream fixes
apply.sh            clone v31.1, verify, apply the consensus series (or the sets SERIES names, in order), build, run the core tests
ark0/               evidence pack and joining guide for the experimental custom signet (see below)
contrib/k3s/        build, test and run the series inside a k3s cluster
contrib/cross/      cross-compile the M5-W and M5-K node for macOS and Linux, as shipped in witness 0.5.0
contrib/windows/    cross-compile the M5-W and M5-K node for 64-bit Windows, as shipped in witness 0.5.0
contrib/m4-measure/ the measurement-only builds and scripts of the M4-S validation weight; never part of a node (see below)
contrib/m4-crosscheck/ a known-answer check of the vendored SLH-DSA verifier across architectures and against BoringSSL (see below)
contrib/m4r-measure/ the measurement-only kit of the M4-R validation weight; never part of a node
contrib/m4r-crosscheck/ a check of Core's rescue verifier against the Go verifier of ark0-rescue
witness/            Ark0Witness, a small program for watching Ark-0 and its M3 and M4-T tripwires with a node of one's own
```

## Usage

```bash
bash apply.sh            # clone, patch, build and test in ./bitcoin
# every set up to the upstream fixes, in this order (M4-B, M5-W, M5-K and the fixes each only right after the set before):
SERIES="patches patches-m05 patches-spacing patches-m1 patches-m2 patches-m3 patches-m4 \
patches-m4r patches-m4t patches-m4b patches-m5w patches-m5k patches-backports" bash apply.sh
# or by hand:
git clone --branch v31.1 --depth 1 https://github.com/bitcoin/bitcoin.git && cd bitcoin
git am ../bitcoin-p2mr-patches/patches/*.patch
cmake -B build -DBUILD_TESTS=ON -DENABLE_WALLET=ON -DBUILD_GUI=OFF -DWITH_ZMQ=OFF -DENABLE_IPC=OFF
cmake --build build -j"$(nproc)"
./build/bin/test_bitcoin
build/test/functional/test_runner.py -j8 feature_p2mr feature_p2mr_signet p2p_segwit feature_taproot
```

## What the series does

| # | Commit | Content |
|---|---|---|
| 1 | script: add P2MR (BIP 360) witness v2 program validation | `SCRIPT_VERIFY_P2MR`; the v2/32-byte branch of `VerifyWitnessProgram` (stack and annex rules, control block `1 + 32m` with `m <= 128`, low bit of `c[0]` checked for every leaf version, TapLeaf/TapBranch folding without a tweak, root match, `m = 0` succeeds immediately, non-`0xc0` leaves succeed, `0xc0` leaves run tapscript); `PrecomputedTransactionData::Init` recognises `OP_2` inputs; buried deployment `DEPLOYMENT_P2MR` with per-chain heights; `GetBlockScriptFlags` wiring |
| 2 | policy: add P2MR (BIP 360) output type, address and relay rules | `TxoutType::WITNESS_V2_P2MR`, `WitnessV2P2MR` destination and bech32m v2 addresses, standardness rules, RPC output, `doc/p2mr.md` |
| 3 | test: add BIP-360 P2MR script_tests vectors and their generator | `test_framework/p2mr.py`, `test/util/generate_p2mr_script_tests.py`, P2MR rows in `script_tests.json` with real Schnorr signatures, the upstream construction vectors vendored |
| 4 | test: add feature_p2mr.py covering BIP-360 activation and consensus | before/after activation, rejection by both the mempool and `submitblock`, non-`0xc0` leaves and annexes, mixed P2TR + P2MR inputs, reorg across the activation height |
| 5–7 | test: integration fixes | error names aligned with the implementation (`P2MR_WRONG_CONTROL_PARITY`, `WITNESS_PROGRAM_WITNESS_EMPTY`), confirmation via block hash, the v31 `block-script-verify-flag-failed` label, `m = 128` control blocks are standard |
| 8 | p2mr: policy checks control block shape; signet activation test; m=0 future-leaf vector | follow-ups from review |
| 9 | policy: SCRIPT_VERIFY_P2MR is a consensus (mandatory) flag | v31.1 labels a script failure by `flags & STANDARD_NOT_MANDATORY_VERIFY_FLAGS`; a consensus flag has to be in `MANDATORY_SCRIPT_VERIFY_FLAGS` or block-level failures are misreported as non-standard |
| 10 | test: p2p_segwit uses 33-byte v2 programs as future versions | 32-byte v2 programs are P2MR now; same treatment taproot gave to v1 |

## Activation

| Chain | `P2MRHeight` |
|---|---|
| mainnet / testnet3 / testnet4 / default signet | `INT_MAX` (never; `getdeploymentinfo` does not list `p2mr`) |
| custom signet (own `-signetchallenge`) | `1` |
| regtest | `0`, overridable with `-testactivationheight=p2mr@N` |

`SCRIPT_VERIFY_P2MR` is in both `MANDATORY_SCRIPT_VERIFY_FLAGS` and `STANDARD_SCRIPT_VERIFY_FLAGS`; the
mempool applies the P2MR rules as policy on every chain (as taproot was handled around 0.21.0), block
validation only after activation.

## Verification record (2026-09-15, Ubuntu 24.04 / g++ 13.3 / 64 cores)

- Full `test_bitcoin` passes; `script_tests.json` carries 33 P2MR rows (m = 0/1/2/128 succeed, m = 129 and
  wrong lengths fail, parity bit, non-`0xc0` with and without the discourage flag, stack shapes and annex,
  root mismatch, `OP_SUCCESSx`, three sighash types, `OP_CODESEPARATOR`, wrong signature).
- Default functional test set **270/270**, extended set **273/273** (including `feature_p2mr.py` and
  `feature_p2mr_signet.py`).
- Independent review (Codex, gpt-6-astra, high effort): ship for an experimental custom signet, no high
  findings; left for later: descriptor inference, wallet output type and change selection, a dedicated
  P2MR fuzz target, resource-accounting stress tests.
- A custom signet built from this series has enforced the rules on a real chain: a P2MR script-path spend
  confirmed, and blocks carrying malformed P2MR spends (valid proof of work and signet solution) were
  rejected by both nodes with `block-script-verify-flag-failed`.

## Out of scope / wording

- No activation on mainnet or the public signet: this holds for everything in this repository. No
  post-quantum signatures in `patches/`, `patches-m05/` or `patches-spacing/`; the post-quantum signature
  checks are the experimental M1, M2, M4-S and M4-B series in `patches-m1/`, `patches-m2/`, `patches-m4/`
  and `patches-m4b/`, which Ark-0 activates from heights 8600, 20000, 32000 and 55000 (`ark0/NETWORK.md`).
  From height 55000, M4-T in `patches-m4t/` disables one of them in leaves of version `0xe2` once one of
  three designated outputs is spent. Another custom signet can switch M2 on with `-signetpqblock`, M1 with
  `-signetmldsa44` (added by `patches-m3/`), M4-S with `-signetslhdsa128s`, M4-T with
  `-signetlatticetripwire` and M4-B with `-signetslhblock`.
- The **M0 consensus series** in `patches/` is spending rules only: no `tmr()` descriptor, no wallet
  signing, no address generation. Those are the M0.5 series in `patches-m05/`, described below, which
  is a separate series applying on top.
- Describe it as: "an experimental signet implementing the BIP-360 v0.12.1 P2MR spending rules on
  Bitcoin Core v31.1, enforced at block validation, independently reproducible". It is not "the first",
  "the only", "the real bc1z", "mainnet-ready", or "a quantum-resistant network".
- Describe M1 as: "an experimental ML-DSA-44 signature check in P2MR leaves, active on the Ark-0 test
  signet only" (regtest activates it too, for tests, and with `patches-m3/` another custom signet can
  switch it on with `-signetmldsa44`). It is not part of BIP-360, it is not a proposal
  for Bitcoin, and it does not make Ark-0 a quantum-resistant network: it checks ML-DSA-44 signatures
  only in the P2MR leaves that use the opcode, and it restricts the spending of an entire output to
  committed ML-DSA-44 keys only if every spendable leaf requires a valid signature under a key fixed by
  that leaf, as S1 and S2 do.
- Describe M2 as: "an experimental ML-DSA-44 block signature, required on the Ark-0 test signet from
  height 20000". It is not part of BIP 325, it is not a proposal for Bitcoin, and it does not make
  Ark-0 a quantum-resistant network either: blocks still need the classical signet solution and proof
  of work, one party holds both block keys, and M2 changes no rule for spending an output.
- Describe M3 as: "a drill of disabling elliptic curve checks inside one experimental P2MR leaf version, on
  the Ark-0 test signet: from the block after the drill tripwire is spent, elliptic curve signature checks
  in leaves of version `0xe0` stop working". It follows the P2XX-T idea of Pieter Wuille's mail of
  2026-06-25, but what it constrains is one experimental leaf version, and its tripwires are two designated
  outputs. It is not part of BIP-360 or BIP-361, it is not a proposal for Bitcoin, and it does not mean that
  any elliptic curve key has been broken, or tell when one will be. It disables elliptic curve checks only
  in leaves of version `0xe0` and, with M4-T, from height 55000 in leaves of version `0xe2`: leaves of
  version `0xc0`, P2TR and the other output types are not affected.
- Describe M4-S as: "an experimental SLH-DSA-SHA2-128s signature check in P2MR leaves, active on the
  Ark-0 test signet from height 32000" (regtest activates it too, for tests, and another custom signet
  can switch it on with `-signetslhdsa128s`). It is not part of BIP-360, it is not a proposal for
  Bitcoin, and it does not make Ark-0 a quantum-resistant network: it checks SLH-DSA-SHA2-128s
  signatures only in the P2MR leaves that use the opcode, and an SLH1 leaf protects the spending path
  of its own output and nothing more.
- Describe M4-R as: "an experimental rescue lane in P2MR leaves of version `0xe0` on the Ark-0 test
  signet: from height 51000, in place of an elliptic curve signature in those leaves, a zero-knowledge
  proof that the spender knows the seed the key was derived from" (regtest activates it too, for tests,
  and another custom signet can switch it on with `-signetrescue`). It is a hard fork, it is not part
  of BIP-360 or BIP-361, it is not a proposal for Bitcoin, and it is not a way to recover frozen coins
  in general: it helps only keys derived from a seed as its statement says, and its proof system has
  had no external review.
- Describe M4-T as: "a drill of disabling ML-DSA-44 checks in one experimental P2MR leaf version, `0xe2`, on
  the Ark-0 test signet: from height 55000, from the block after one of three designated outputs is spent,
  ML-DSA-44 signature checks in those leaves stop working while SLH-DSA checks keep working". It is not part
  of BIP-360 or a proposal for Bitcoin, and it says nothing about whether ML-DSA-44 is broken.
- Describe M4-B as: "an experimental SLH-DSA-SHA2-128s block signature, required on the Ark-0 test
  signet from height 55000, next to M2's ML-DSA-44 one". It is not part of BIP 325, it is not a
  proposal for Bitcoin, and it does not make Ark-0 a quantum-resistant network: blocks still need the
  classical signet solution and proof of work, and one party holds all three block keys.
- Describe M5-W as: "an experimental P2MR leaf version, `0xe4`, on the Ark-0 test signet: from height
  73000, its elliptic curve signature checks, and separately its ML-DSA-44 signature checks, stop working
  from the block after a designated output is spent, while SLH-DSA checks keep working". It is not part
  of BIP-360 or a proposal for Bitcoin, and an unspent output says nothing about whether a scheme is
  broken.
- Describe M5-K as: "replaceable block keys on the Ark-0 test signet: from height 73000 the ML-DSA-44
  and SLH-DSA block keys are read from the chain, where a transaction signed with a cold key can replace
  them after a delay". It is not part of BIP 325, it is not a proposal for Bitcoin, and it does not
  change who produces blocks: one party holds the cold key and every block key. The first block signed
  by a new key is a hard fork.
- Show only `tb1z` (signet) / `bcrt1z` (regtest) addresses. Do not generate single-leaf (m = 0) outputs
  from tooling: consensus accepts them per the BIP, and they are anyone-can-spend.

## Ark-0 evidence pack (`ark0/`)

`ark0/` holds what an outside reader needs to check the custom-signet claims offline: the network
parameters (`NETWORK.md`); the confirmed P2MR spend and the three rejected blocks as raw hex, with the
node responses they produced (`evidence/`); a block file covering genesis to height 1264 that a fresh
patched node replays with `-loadblock` (`snapshot/`); and the step-by-step `REPRODUCE.md`. Since
2026-09-24 the network has also had a public node, and since 2026-11-01 a second one: `ark0/JOIN.md` says
how to get a node, connect it and follow the live chain. Every block is still produced by the operator
alone. What the chain showed
at the rule change at height 8600 (M1), with the block the nodes refused after it, at 8714, is in `NETWORK.md`
and `evidence/`; checking it takes a node that follows the live chain.

`ark0/WEB-WALLET.md` says how the operator's web wallet, <https://wallet.ark0.si>, makes its keys and
addresses from a seed, in derivation versions 1 and 2, with test vectors in
`ark0/web-wallet-vectors.json`, `ark0/web-wallet-slh-vectors.json` and
`ark0/web-wallet-v2-vectors.json`, and lists the limits of each derivation.

## Follow-up series: M0.5 wallet support (`patches-m05/`)

A second series, shipped in this tree alongside the consensus one and applied on top of it. It is not
part of M0 and does not change a consensus rule: everything it adds is wallet, descriptor and PSBT
code, and the `tmr()` descriptor it introduces is explicitly provisional. Apply `patches/` alone for
the consensus rules; apply both for a wallet that can hold and spend P2MR outputs.

`patches-m05/` (checksums in `SHA256SUMS-m05`) adds:

- a **provisional** `tmr(TREE)` descriptor (same tree grammar as `tr()`, no internal key, single-leaf
  trees rejected because they are anyone-can-spend, depth limited to 128);
- P2MR spend data in the signing provider and script-path signing in the wallet (`send`, PSBT);
- a deployment gate: importing or deriving `tmr()` receiving addresses is refused on chains where the
  P2MR deployment is disabled (mainnet, testnets, the default signet), since such outputs would be
  anyone-can-spend there;
- fee estimation that treats P2MR inputs as witness inputs, control-block validation before signing,
  a dedicated fuzz target, `wallet_p2mr.py` and `wallet_p2mr_signet.py`;
- functional coverage of cross-wallet 2-of-2 multisig leaves signed through PSBT (`wallet_p2mr_multisig.py`),
  CLTV/CSV timelocked leaves (`wallet_p2mr_timelock.py`), the edits that invalidate a signed P2MR
  spend (amount, input order, control block, `witness_utxo`, another input's scriptPubKey), which
  leaf a control block names however the input says what it spends, and that merging leaves a
  `tr()` input's control blocks alone.

Review status: five rounds of independent review; the second round found the earlier high and medium
findings fixed. The third found that the control blocks a wallet recovers while signing were dropped
on export and when combining, which left a separate finalizer unable to complete the input. The
fourth found the repair for it too broad in two ways: a control block names one leaf and not several,
and the wider merging behaviour had to stop at P2MR inputs rather than reach `tr()` ones. The fifth
found the remaining half of the first: an input that says what it spends with the whole previous
transaction rather than the output alone was still exporting without it. Six patches cover those
three rounds (24 patches in total).

It has been exercised on the experimental signet, which is why it is in this tree rather than waiting
outside it. From 2026-09-16 to 2026-09-25 the verifying node of the Ark-0 signet ran a build of this
series while the block producing node ran the consensus series without it, so the two were continuously
checked against each other on a live chain; a divergence would have been the finding. From 2026-09-22
both also carried `patches-spacing/`, described below; from 2026-09-25 both ran one build of all four
sets, `patches-m1/` included, from 2026-09-30 one of all five, `patches-m2/` included, from 2026-10-12
one of all six, `patches-m3/` included, from 2026-10-19 one of all seven, `patches-m4/` included, and
since 2026-10-30 they run one of all eight, `patches-m4r/` included. A job every six hours funds a P2MR address from one node and spends it back from the other
through the PSBT flow, asserting the witness dimensions each time. `contrib/k3s/ARK0-MIGRATION.md`
records the 2026-09-25 roll, the build it came from, and the first round trip it produced.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch
```

`patches-m05/` is regenerated from the `p2mr-m05` branch of the Core tree with the range that
*includes* its first commit, the one right after the last consensus commit `be23b12`:

```bash
git format-patch --start-number 11 be23b12..p2mr-m05 -o patches-m05
(cd patches-m05 && sha256sum -b *.patch) > SHA256SUMS-m05
```

## Ark-0 retarget spacing (`patches-spacing/`)

One patch, applied on top of `patches/`, with or without `patches-m05/`. It is not part of P2MR. It
adds `-signetpowtargetspacing=<seconds>[@<height>]`, which makes a custom signet's difficulty
retargets at or above `<height>` measure each 2016-block period against `<seconds>` per block instead
of 600. Ark-0's producer pauses 90 s between blocks, and signet's own retarget had been raising the
difficulty since height 4032, which `ark0/NETWORK.md` records with the numbers. Every Ark-0 node the
operator runs, the public one included, carries the patch with `-signetpowtargetspacing=90@8064`, so
the retargets from height 8064 on aim at 90 s per block. It is a consensus rule of that network: a node without the patch and the option follows
Ark-0 up to height 8063 and rejects the block at 8064.

The patch also makes every signet node check at startup that each retarget header in its block index
has the difficulty its current rule gives it, and refuse to start otherwise, so a node cannot keep
headers it accepted before the option was added, removed or changed. `doc/signet-target-spacing.md`,
added by the patch, describes the option and what a running network has to do to adopt it.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-spacing/*.patch
# or on top of both series
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch
```

Verified on 2026-09-22 in the k3s cluster (`contrib/k3s`), in the two builds the Ark-0 nodes ran until
2026-09-25, which `contrib/k3s/ARK0-MIGRATION.md` records: with `patches/`, `test_bitcoin` passed 736 of 742 test
cases with 5 skipped, and `feature_p2mr`, `feature_p2mr_signet`, `feature_signet`, `tool_signet_miner`
and `p2p_segwit` passed; with `patches/` and `patches-m05/`, `test_bitcoin` passed 739 of 745 with 5
skipped, and the default functional suite passed, 273 tests with 17 skipped. The patch is exported
from a branch of the Core tree based on the last consensus commit `be23b12`:

```bash
git format-patch --start-number 35 -1 <commit> -o patches-spacing
(cd patches-spacing && sha256sum -b *.patch) > SHA256SUMS-spacing
```

## Experimental M1 series (`patches-m1/`)

Thirteen patches, applied on top of `patches/`, `patches-m05/` and `patches-spacing/`, in that order.
They add `OP_CHECKMLDSA44`, an ML-DSA-44 (FIPS 204) signature check in P2MR leaves that are executed,
as an experiment of the Ark-0 test signet. It is not part of BIP-360, which defines no post-quantum
signature check, and it is not proposed for Bitcoin. `doc/p2mr-mldsa44.md`, added by the series, is
its specification. `ark0/NETWORK.md`, "Rule change at height 8600 (M1)", says what it protects on
Ark-0 and what it does not: in short, a spend through one of two leaf templates, S1 and S2, needs a
valid ML-DSA-44 signature, and M1 restricts the spending of an entire output to committed ML-DSA-44
keys only if every spendable leaf requires a valid signature under a key fixed by that leaf, as S1 and
S2 do.

| # | Commit | Content |
|---|---|---|
| 36 | crypto: vendor mldsa-native v2.0.0 for ML-DSA-44 signature verification | [mldsa-native](https://github.com/pq-code-package/mldsa-native) v2.0.0 (Apache-2.0 OR ISC OR MIT) in `src/crypto/mldsa44/`, its portable C code only, compiled for verification only |
| 37 | test: check ML-DSA-44 verification against the ACVP and Wycheproof vectors | the NIST ACVP sigVer cases and all 180 Wycheproof cases for pure ML-DSA-44, and one signature made by another implementation |
| 38 | bench: time ML-DSA-44 verification next to BIP-340 verification | |
| 39 | script: add OP_CHECKMLDSA44 for ML-DSA-44 checks in P2MR leaves | byte `0xf0` in an executed leaf (version `0xc0`, depth one or more); a 1312-byte key in three pushes from the leaf, a 2420-byte signature (2421 with a hash type) in five witness elements; the BIP-341 tapscript signature message with `key_version` 1, context string `P2MR/MLDSA44/EXP0`; 250 units of validation weight per check; a signature cache domain of its own |
| 40 | consensus: activate OP_CHECKMLDSA44 at a height fixed for the Ark-0 signet | buried deployment `p2mr_mldsa44`: height 8600 under Ark-0's challenge, never on any other signet, testnet or mainnet; regtest from genesis or `-testactivationheight=p2mr_mldsa44@N` |
| 41 | policy: relay OP_CHECKMLDSA44 spends only once active, and in two templates | nothing that executes the opcode is relayed while the next block is below the height; after that only the templates S1 and S2, byte for byte; a reorganization back below the height removes such spends from the mempool |
| 42–45 | test: functional framework, script tests and signature message vectors, `feature_p2mr_mldsa44.py`, a fuzz target | 39 rows in `script_tests.json` with real ML-DSA-44 signatures; activation, relay, reorganization and block-level rejection on regtest |
| 46 | bench: time the whole path of P2MR ML-DSA-44 and Schnorr checks | |
| 47 | doc: describe OP_CHECKMLDSA44 | `doc/p2mr-mldsa44.md` |
| 48 | test: add OP_CHECKMLDSA44 script test rows signed by another implementation | 16 rows signed by p2mr-ts, a separate TypeScript implementation |

It is a soft fork: a node built without `patches-m1/` treats the byte as `OP_SUCCESS240`, accepts every
block a node with it accepts, and keeps following Ark-0, but does not check these signatures and does
not relay spends that use the opcode. Bitcoin Core's wallet does not create or sign these leaves; the
wallet side, which builds S1 and S2 outputs and signs spends of them, is in
[p2mr-ts](https://github.com/duncan0k/p2mr-ts), whose README describes it.

Verified in the k3s cluster (`contrib/k3s`) on the build the Ark-0 nodes ran from 2026-09-25 to
2026-09-30, from a fresh clone, which `contrib/k3s/ARK0-MIGRATION.md` records: `test_bitcoin` passed
744 of 750 test cases with 5 skipped; 13 P2MR and neighbouring functional scripts passed,
`feature_p2mr_mldsa44.py` among them; and the default functional suite passed, 274 tests with 17
skipped. Two more builds from
fresh clones with an empty compiler cache, the second from the files in `patches-m1/` as published
here, produced the same five binaries, byte for byte.

Review status: the design was reviewed in five rounds before it was frozen, the series in five more,
and the agreement between this series and p2mr-ts in three. Every round was an independent review by
Codex (gpt-6-sol at maximum effort), and gpt-6-astra also checked the consensus commits. The
validation weight of 250 per check, and the measurements behind it, are in `doc/p2mr-mldsa44.md`; the
measurements come from one machine.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch
```

The series is exported from the `p2mr-m1` branch of the Core tree, which carries the consensus series,
the M0.5 series and the spacing patch below the thirteen M1 commits; `51be7ca` is the spacing commit
on that branch:

```bash
git format-patch --start-number 36 51be7ca..p2mr-m1 -o patches-m1
(cd patches-m1 && sha256sum -b *.patch) > SHA256SUMS-m1
```

## Experimental M2 series (`patches-m2/`)

Six patches, applied on top of `patches/`, `patches-m05/`, `patches-spacing/` and `patches-m1/`, in
that order: five that make the rule, and a test added later. From a height on, they require every block of a signet to carry an ML-DSA-44 (FIPS 204)
signature by a fixed public key, in the coinbase output that holds the witness commitment, next to the
signet solution: on a custom signet as `-signetpqblock=<pubkey>@<height>` gives them, and on Ark-0
from height 20000 by a key fixed in the code, where the option is refused. With `patches-m5k/` that key
is only the first one in force, from the height of that series ("Experimental M5-K series" below). It is
an experiment of the
Ark-0 test signet, a test network for trying things out that may be reset at any time. It is not part
of BIP 325, which defines the signet solution and no other
signature, and it is not proposed for Bitcoin. `doc/signet-pqblock.md`, added by the series, is its
specification. `ark0/NETWORK.md`, "Rule change at height 20000 (M2)", says what it changes on Ark-0
and what it does not.

| # | Commit | Content |
|---|---|---|
| 49 | signet: require an ML-DSA-44 block signature from a height on (-signetpqblock) | the option; from the height, the witness commitment output must be exactly `OP_RETURN`, the commitment, the PQ push (`PQB1`, version 1, the 2420-byte signature) and at most one signet solution push; the signature covers `TaggedHash("SignetPQBlock", SHA256(challenge) ‖ nVersion ‖ hashPrevBlock ‖ merkle root ‖ nTime)` with context string `SIGNET/PQBLOCK/EXP0`; checked in `CheckBlock` on the same condition as the signet solution, so `ConnectBlock` checks it again and templates are left alone; the height from the BIP34 push; below the height, a verdict per non-genesis block in the `validation` log |
| 50 | test: add signet_pqblock_tests and its vectors | `test_framework/signet_pq.py` and a generator for fixed vectors; every form of the output the rule rejects, every length of the BIP34 height push, the option; a block signed by p2mr-ts, a separate TypeScript implementation that computes the message on its own |
| 51 | test: add feature_signet_pqblock.py | activation, malformed blocks, a node without the rule following the chain, `-reindex-chainstate` and a late upgrade; and blocks made the way the Ark-0 producer makes them, under a 1-of-1 challenge like Ark-0's |
| 52 | doc: describe -signetpqblock | `doc/signet-pqblock.md` |
| 53 | signet: require the ML-DSA-44 block signature on the Ark-0 signet from height 20000 | `ARK0_PQ_BLOCK_HEIGHT` and `ARK0_PQ_BLOCK_PUBKEY`, whose SHA256 is `eee8548f51f25492de3ae430b7ce7ec549edfaa663b8f577f026ce0498fdd6ad` |
| 54 | test: add feature_signet_pqblock_edges.py | three edge cases on an `OP_TRUE` signet: a pruned node that accepted a block without the signature before it got the rule (it fails the block check at startup; `-reindex` recovers it, `-reindex-chainstate` does not), a signed block of exactly the maximum weight and one weight unit over it, and copies of a signed block that change only a witness |

54 was added after the release of 2026-09-30. It changes only the functional tests, so it changes no
binary; the M2 build released that day was made before it.

It is a soft fork: a node built without `patches-m2/` accepts every block a node with it accepts and
keeps following Ark-0, but does not check the block signatures. The operator's block producer,
`contrib/k3s/ark0/producer/ark0.py`, signs with the functional test framework's `signet_pq.py`.

Two candidates were built for M2 and run on two staging signets before one was chosen for Ark-0.
`patches-m2a/` is the first: the four general patches above, without Ark-0's height and key.
`patches-m2b/`, four patches on top of it, is the second: a signet whose challenge is derived from an
ML-DSA-44 key, so that the ML-DSA-44 signature is the signet solution itself
(`-signetpqchallenge`, `doc/signet-pqchallenge.md`). Ark-0 took the first because it keeps the
network: a new challenge would have been a new chain, and a node that does not know the second
rule accepts any block of such a signet. The second is kept as an experiment and is not used on Ark-0.

Verified in the k3s cluster (`contrib/k3s`) on the build the Ark-0 nodes have run since 2026-09-30,
which `contrib/k3s/ARK0-MIGRATION.md` records: `test_bitcoin` passed 750 of 756 test cases and one
more with a warning, and skipped 5; 7 P2MR and signet functional scripts passed,
`feature_signet_pqblock.py` among them; and the default functional suite passed 275 tests and skipped
17. A second build, from a fresh clone with an empty compiler cache and the files in `patches-m2/` as
published here, produced the same five binaries, byte for byte.

Review status: the design went through three rounds of review and the series through four, by Codex
(gpt-6-sol at maximum effort) and Claude (Fable 5.1) independently; Fable passed the series in the
second round, gpt-6-sol in the fourth. The Ark-0 commit, 53, and the block producer were reviewed by
gpt-6-sol, in four rounds, and gpt-6-astra.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch
```

The series is exported from the `p2mr-m2` branch of the Core tree, which carries the four earlier
patch sets below the five M2 commits, and 54 from `p2mr-m2-tests`, one commit on top of it; `01541e4`
is the last M1 commit on that branch:

```bash
git format-patch --start-number 49 01541e4..p2mr-m2 -o patches-m2
git format-patch --start-number 54 p2mr-m2..p2mr-m2-tests -o patches-m2
(cd patches-m2 && sha256sum -b *.patch) > SHA256SUMS-m2
```

## Experimental M3 series (`patches-m3/`)

Eleven patches, applied on top of `patches/`, `patches-m05/`, `patches-spacing/`, `patches-m1/` and
`patches-m2/`, in that order.

They add a P2MR leaf version, `0xe0`. From a set height, a leaf of this version is executed as a leaf
of version `0xc0` is. Whether its elliptic curve signature checks work depends on a few designated
outputs, the tripwire outputs: in every block whose parent leaves one of them missing from the UTXO
set, those checks fail. On Ark-0 the height is 30000 and the two outputs are fixed in the code.
Another custom signet sets both with `-signettripwire=<height>@<txid:vout>[,<txid:vout>...]`, which
needs `-signetmldsa44=<height>` with a lower height; the series adds that option too, so that such a
signet can activate `OP_CHECKMLDSA44` as well. Ark-0 refuses both options.

It is an experiment of the Ark-0 test signet, a test network for trying things out that may be reset
at any time. It is a drill: elliptic curve checks are disabled inside one leaf version, and the
operator holds the key of a tripwire output and spends it at an announced time. It follows the
tripwire idea (P2XX-T) of Pieter Wuille's mail of 2026-06-25, which `ark0/NETWORK.md` cites with the
other earlier work. It is not part of BIP-360 or BIP-361, and it is not proposed for Bitcoin.
`doc/p2mr-tripwire.md`, added by the series, is its specification;
`ark0/NETWORK.md`, "Rule change at height 30000 (M3)", says what it changes on Ark-0 and what it does not.

| # | Commit | Content |
|---|---|---|
| 55 | script: add P2MR leaf version 0xe0, whose elliptic curve checks can be disabled | `P2MR_LEAF_TRIPWIRED`, control byte `0xe1`: with `SCRIPT_VERIFY_P2MR_TRIPWIRE`, a leaf of this version at depth one or more is executed as one of `0xc0`, `OP_CHECKMLDSA44` included, and without it, or in P2TR, it is an unknown leaf version; with `SCRIPT_VERIFY_P2MR_EC_DISABLED` too, `OP_CHECKSIG`, `OP_CHECKSIGVERIFY` and `OP_CHECKSIGADD` in such a leaf fail the script on a 32-byte key and a non-empty signature (`P2MR_EC_DISABLED`), after the validation weight is charged and before the signature or the signature cache is looked at |
| 56 | consensus: deploy P2MR leaf version 0xe0 with tripwire outputs | buried deployment `p2mr_tripwire` and the tripwire outputs as consensus parameters, left unset for Ark-0 here; `-signettripwire` and `-signetmldsa44` for other custom signets (`-signettripwire` on regtest too), refused on Ark-0 and on the chains they are not for; regtest from genesis without tripwire outputs; never on the default signet, the testnets or mainnet; the rules in the startup log |
| 57 | validation: fail elliptic curve checks in leaf version 0xe0 once a tripwire output is missing | `ConnectBlock` adds `SCRIPT_VERIFY_P2MR_EC_DISABLED` once per block, before any of its transactions, when a tripwire output is not present in the UTXO set the block builds on; present means unspent and created below the height, so an output that never existed, or that a deep reorganization moved to the height or above, counts as missing |
| 58 | policy: relay spends of leaf version 0xe0 once active, and check them again when a tripwire goes | no spend through such a leaf at depth one or more while the next block is below the height, `-acceptnonstdtxn` or not; the standardness rules of `0xc0` leaves at every height; the mempool checks against the next block's state, and when a block disables the checks, it checks the spends through such leaves again and removes those that fail, with their descendants, during a reorganization once the disconnected transactions are back |
| 59 | rpc, validation: report the tripwire outputs (gettripwireinfo) and log their spends | `gettripwireinfo`; the state in the log at startup and when the chain reaches the height; a log line for each spend of a tripwire output, once its block is in the active chain |
| 60 | test: add script tests for P2MR leaf version 0xe0 | 83 rows of `script_tests.json` with real Schnorr, ECDSA and ML-DSA-44 signatures, under each combination of `P2MR_TRIPWIRE` and `P2MR_EC_DISABLED`, and their generator |
| 61 | test: add unit tests for the P2MR tripwire parameters, options and state | the heights and outputs of each network, the options and every way they are refused, which outputs are present, and that `ConnectBlock` reads the state from the view it is given |
| 62 | test: add P2MR leaf version 0xe0 script test rows signed by another implementation | 14 rows signed by p2mr-ts: S3 spent through either leaf with the checks working and disabled, signatures made for the other leaf version, and S2 in a leaf of version `0xe0` |
| 63 | test: add feature_p2mr_tripwire.py | on regtest, with three tripwire outputs and six nodes: activation, the trigger, the mempool, reorganizations, the caches, restarts, pruning, assumeutxo, a late upgrade, the logs and the RPC |
| 64 | doc: describe P2MR leaf version 0xe0 and its tripwire outputs | `doc/p2mr-tripwire.md` |
| 65 | consensus: set the two P2MR tripwire outputs of the Ark-0 signet | `ARK0_TRIPWIRE_OUTPOINTS`, the two outputs created at height 15748, and `ARK0_TRIPWIRE_HEIGHT`, 30000; a unit test rebuilds each output's scriptPubKey from its key and compares it with the one on that chain |

It is a soft fork. A node built without `patches-m3/` accepts every block a node with it accepts and
keeps following Ark-0; to it, `0xe0` is an unknown leaf version, so it neither executes these leaves
nor checks the rule. Bitcoin Core's wallet does not create or sign these leaves. The wallet side is
in [p2mr-ts](https://github.com/duncan0k/p2mr-ts): it builds outputs of S3, the one template the
specification recommends, and signs spends through either of its leaves, as its README describes.

Before the release, the series ran on a staging signet of its own, with `-signetmldsa44` and
`-signettripwire`, two nodes with the rules and one without: S3 outputs were spent through both
leaves; blocks with an invalid signature in a leaf of version `0xe0` were refused by the two and
accepted by the third; after a tripwire output was spent at height 788, Schnorr spends through such
leaves were refused in the mempool and in blocks while ML-DSA-44 spends went on; and the network ran
for 24 hours from that block with no node restarting.

Verified in the k3s cluster (`contrib/k3s`) on the build the Ark-0 nodes have run since 2026-10-12, which
`contrib/k3s/ARK0-MIGRATION.md` records: `test_bitcoin` passed 758 of 764 test cases and one more
with a warning, and skipped 5; 10 P2MR and signet functional scripts passed,
`feature_p2mr_tripwire.py` among them; and the default functional suite, with the extended tests,
passed 280 and skipped 17. A second build, from a fresh clone with an empty compiler cache and the
files in `patches-m3/` as published here, produced the same five binaries, byte for byte.

Review status: Codex (gpt-6.1-sol at maximum effort) reviewed the design in three rounds before it was
frozen and the series in three more, and passed it in the third; gpt-6-astra then reviewed the whole
series and passed it too. The first round found that a node with the rules could stop on an assertion
when the first block of a reorganization repeats every transaction of the block it replaces, coinbase
included, and the next block spends a tripwire output. The fix is in 58, and `feature_p2mr_tripwire.py`
covers it. Both reviewers then checked patch 65, with Ark-0's height set, together with this repository's
release files, in two more rounds. In the first, both found the height the same in the code, its two
static assertions and the documentation, with no test tied to the old value, and asked for fixes to this
README's export command and to `contrib/k3s/m3-dev/`. Both passed the second without findings.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch ../bitcoin-p2mr-patches/patches-m3/*.patch
```

The series is exported from the Core tree, where the eleven M3 commits sit on the five earlier
patch sets; `924e9f7` is the last commit of `patches-m2/` there, and `dde712f`, the commit that sets
the height, is the last of the series:

```bash
git format-patch --start-number 55 924e9f7..dde712f -o patches-m3
(cd patches-m3 && sha256sum -b *.patch) > SHA256SUMS-m3
```

## Experimental M4-S series (`patches-m4/`)

Thirteen patches, applied on top of `patches/`, `patches-m05/`, `patches-spacing/`, `patches-m1/`,
`patches-m2/` and `patches-m3/`, in that order. On the Ark-0 signet the rules apply from **height 32000**
(`ARK0_SLHDSA128S_HEIGHT`), and each check with a signature uses a validation weight of **5,000**
(`VALIDATION_WEIGHT_PER_SLHDSA128S_CHECK`); neither will change. The height covers this opcode only:
other rules of the network come with heights of their own. The chain reached height 32000 on 2026-10-24
at 21:10 UTC (`contrib/k3s/ARK0-MIGRATION.md`, "Height 32000: the M4-S rule applies (2026-10-24)").

They add `OP_CHECKSLHDSA128S` (byte `0xf1`, `OP_SUCCESS241`), an SLH-DSA-SHA2-128s (FIPS 205)
signature check in P2MR leaves that are executed, of leaf version `0xc0` and, once it executes, `0xe0`.
The public key, 32 bytes, is pushed by the leaf; the 7,856-byte signature comes in sixteen witness
elements, `520 x 15, 56` (57 with an explicit hash type); the message is the BIP-341 signature message
with key_version 2, and the check is pure SLH-DSA with the context string `P2MR/SLHDSA128S/EXP0`. The one
relayed template is SLH1, `<pk> OP_CHECKSLHDSA128S`. Another custom signet activates it with
`-signetslhdsa128s=<height>`, which Ark-0 refuses. It is an experiment of the Ark-0 test signet; it is
not part of BIP-360, and it is not proposed for Bitcoin. `doc/p2mr-slhdsa128s.md`, added by the series,
is its specification.

The validation weight follows from the single-check condition
`C >= 1.25 x 50 x p99(worst-case SLH-DSA check) / median(Schnorr check)`, measured over the whole path of
a check with a SHA-256 that uses no SHA extensions. Its first runs, on a cloud virtual machine (4 vCPU
Intel Xeon at 2.8 GHz, no SHA extensions, GCC 13.3, wall time only), asked for 2,550 to 3,658; 5,000 is
at least 1.36 times the highest, and stays below 8,022, the budget of a single-signature spend, so a
single SLH1 spend and one check per signature in any script fit. With the current kit (every run
continuous and paused, the paused runs gating, wall and thread CPU time per sample) and patch 0078, on
that virtual machine, by then on a 2.1 GHz Xeon with AVX-512 and SHA extensions, the paused runs ask for
2,185 to 2,554 on the worst path (release path 956 to 1,688). On a second machine, an AMD EPYC-Rome (Zen
2) virtual server (12 vCPUs, measured in a container limited to 8 CPUs), the host takes about 10 ms of
every 100 ms from a vCPU that is busy without a break, and its guest kernel charges that time to the
running thread, so a 1 ms check meets it about once in 100: with the published kit, run continuously, the
condition asks for 11,980 to 12,720 there; the paused runs, which gate, ask for 1,829 to 2,289 (release
path 1,008 to 1,173). A third machine is a cloud virtual machine of the kind the first runs had (4 vCPU
Intel Xeon at 2.8 GHz, no SHA extensions), where a node runs Core's AVX2 8-way SHA-256. Of five
measurements there with all 78 patches, one was accepted: its paused runs ask for 2,741 to 3,219 on the
worst path (release path 1,774 to 1,946), so 5,000 is at least 1.55 times the highest. The other four
were rejected, each for one Schnorr sample with a thread CPU time of 0, and their other paused runs ask
for no more than 3,355. `contrib/m4-measure/README.md` gives the figures. The other test is the
whole-block gate of `contrib/m4-measure/` (blocks filled to the maximum weight with SLH-DSA, mixed and
invalid-signature checks, spread over many inputs or all in one, against the Schnorr block of the same
layout, in the release build and with the worst-case hook).

The measurement found that Core's AVX2 8-way SHA-256 left the upper halves of the vector registers dirty,
which slowed the vendored verifier 2 to 2.9 times on one host when that code had run in the same thread.
A node runs that code only on CPUs with AVX2 and without SHA extensions, in a build with Core's SHA-NI
code, as the default x86_64 build is. Patch 0078 clears the state; the first machine's figures with the
current kit and the third machine's are with it, the first runs and the second machine's figures without
it (the host of the first runs showed no such slowdown, and on the second machine the node uses the SHA
extensions and never runs that code). The third machine runs that code: with 0078 its paused worst-path
runs ask for 2,922 to 2,960 with the `sse4_avx2` setting and 2,741 to 3,219 with the `standard` setting.

| # | Commit | Content |
|---|---|---|
| 66 | crypto: vendor slhdsa-c for SLH-DSA-SHA2-128s signature verification | [slhdsa-c](https://github.com/pq-code-package/slhdsa-c) at `a0fc1ff2`, the commit liboqs 0.15.0 uses (Apache-2.0 OR ISC OR MIT, used under MIT), unmodified, the SHA2 files only, in `src/crypto/slhdsa128s/` with a README of every file's SHA-256, compiled with Core's hardening, Fortify and sanitizer options and a warning set of its own; `SLHDSA128SVerify` over a 32-byte message, which checks every length before it calls the library |
| 67 | test: check SLH-DSA-SHA2-128s verification against the ACVP vectors | NIST ACVP sigVer (14 external pure cases, 2 valid, 4 of a wrong signature length; 14 internal) and sigGen (14) for SLH-DSA-SHA2-128s, through a test-only adapter for their message lengths; no wrong length reaches the library; a signature made by @noble/post-quantum; other interfaces and malformed signatures |
| 68 | script: add OP_CHECKSLHDSA128S for SLH-DSA-SHA2-128s checks in P2MR leaves | byte `0xf1` with `SCRIPT_VERIFY_P2MR_SLHDSA128S` in executed P2MR leaves of version `0xc0` and `0xe0`; sixteen signature chunks; key_version 2; context `P2MR/SLHDSA128S/EXP0`; `VALIDATION_WEIGHT_PER_SLHDSA128S_CHECK`, 5000; four new script errors; cache entries padded with `H`; `DeferringSignatureChecker` forwards the check |
| 69 | consensus: deploy OP_CHECKSLHDSA128S, on Ark-0 from height 32000 | buried deployment `p2mr_slhdsa128s`; `ARK0_SLHDSA128S_HEIGHT` 32000, checked at compile time to be above the tripwire height 30000; `-signetslhdsa128s` for other custom signets, refused on Ark-0 and on other chains; regtest from genesis or `-testactivationheight=p2mr_slhdsa128s@N`; the startup log |
| 70 | policy: relay OP_CHECKSLHDSA128S spends only once active, and in one template | no spend executing `0xf1` while the next block is below the height, `-acceptnonstdtxn` or not; removed from the mempool by a reorganization below the height; SLH1 the only standard leaf with the opcode, its sixteen chunks exempt from the 80-byte limit |
| 71 | test: sign and verify SLH-DSA-SHA2-128s in the functional test framework | an SLH-DSA-SHA2-128s implementation of its own, which passes the ACVP keyGen, sigGen and sigVer vectors of the parameter set, and the SLH1 helpers |
| 72 | test: add OP_CHECKSLHDSA128S script tests and signature message vectors | `p2mr_slhdsa128s_tests`: the parameters (Ark-0 from 32000, the script flags of blocks 31999 and 32000), signature messages for key_version 0, 1 and 2, and every rule with spends signed in the test by the vendored library |
| 73 | test: add feature_p2mr_slhdsa128s.py | activation, including the first active block in leaf versions `0xc0` and `0xe0`, relay, reorganization, block-level rejection of each new error, the validation weight, policy, mixed inputs |
| 74 | test: add fuzz targets for SLHDSA128SVerify and OP_CHECKSLHDSA128S | `slhdsa128s_verify`, `p2mr_slhdsa128s` |
| 75 | bench: time SLH-DSA-SHA2-128s verification and the whole path of its check | `VerifySLHDSA128S`, `VerifyScriptP2MRSLHDSA128S` |
| 76 | test: check OP_CHECKSLHDSA128S against the M4 vectors of p2mr-ts | the spend and construction vectors of the wallet side, pinned: signature messages for key_version 0, 1 and 2, signatures, witnesses through `VerifyScript`, keys, leaves, trees and addresses |
| 77 | doc: describe OP_CHECKSLHDSA128S | `doc/p2mr-slhdsa128s.md` |
| 78 | crypto: clear the upper vector state at the end of the AVX2 8-way SHA-256 | `_mm256_zeroupper()` at the end of `sha256d64_avx2::Transform_8way`, which returned through a tail call without it; the output is unchanged |

It is a soft fork. A node built without `patches-m4/` accepts every block an M4-S node accepts and
keeps following Ark-0 (an M3 build only up to the first rescue spend of M4-R, below); to it, `0xf1` stays `OP_SUCCESS241`. Bitcoin Core's wallet does not create or sign these leaves.

Verified on 2026-10-19 on the first machine, from a fresh checkout of v31.1 with all 78 patches
applied as their `SHA256SUMS` files name them: the release build had no compiler warnings, and
`test_bitcoin` passed 781 of 787 test cases, `crypto_tests` among them, one more with a warning, and
skipped 5; a release `bitcoind` starts and logs its SHA-256 implementation. Before 0078 (on 2026-10-16,
GCC 13.3 and clang 18, with the first 77 patches; 0078 changes only `src/crypto/sha256_avx2.cpp`): the P2MR,
signet and related functional scripts (16 runs) and `feature_p2mr_slhdsa128s.py` passed; the kernel library
(`-DBUILD_KERNEL_LIB=ON -DBUILD_UTIL_CHAINSTATE=ON`), shared and static, built with `test_kernel` and
`bitcoin-chainstate`, and `test_kernel` passed; in Core's own
fuzz build (`-DBUILD_FOR_FUZZING=ON -DSANITIZERS=fuzzer,address,undefined`) both fuzz targets ran a minute
each without a finding, after earlier runs of 10 minutes each. Before that, the unit tests passed in a
`-DSANITIZERS=address,undefined` build (but for `net_tests`, stopped by a UBSan report in upstream code
the patches do not touch), and seven compiler configurations, among them `CC=clang CXX=g++` and
`-D_FORTIFY_SOURCE=2 -Werror` in `CMAKE_C_FLAGS`, give the vendored C files `_FORTIFY_SOURCE` 3 like
Core's C++; the byte order of those files is checked at compile time (a C compiler without the byte order
macros gets them on MSVC's little-endian targets and stops otherwise; the C++ wrapper includes only the
library's header, which needs no byte order, and has no check of its own). A node on the Ark-0 signet logs
`P2MR SLH-DSA-SHA2-128s rules active from height 32000 (leaf versions 0xc0, 0xe0)` and `getdeploymentinfo`
shows `p2mr_slhdsa128s` as buried at height 32000. The whole-block gate passed on that machine over its whole
matrix (26 cells: eight block kinds, two builds, both `-par` settings, two rounds each), and on the second
machine too, over the 26 cells in five rounds: the largest ratio there is 0.710 (0.715 with the estimate
of what regtest leaves out). On the third machine it passed over the 26 cells in two rounds, with the
largest ratio 0.727 (0.729 with that estimate).

Verified in the k3s cluster (`contrib/k3s`) on the build the Ark-0 nodes ran from 2026-10-19 to 2026-10-30, which
`contrib/k3s/ARK0-MIGRATION.md` records: `test_bitcoin` passed 781 of 787 test cases and one more
with a warning, and skipped 5; the P2MR and signet functional scripts and `p2p_segwit.py`, 12 in all,
passed, `feature_p2mr_slhdsa128s.py` among them; and the default functional suite, with the extended
tests, passed 281 and skipped 17. A second build, from a fresh clone with an empty compiler cache and
the files in `patches-m4/` as published here, produced the same five binaries, byte for byte.

Review status: Codex reviewed the series and its measurement kit in fourteen rounds. In rounds 1 to 4,
on 2026-10-15, gpt-6.1-sol at maximum effort reviewed the development branch, with the validation
weight left to measurement. Every round from 5 on had a review of its changes since the round before
(gpt-6.1-sol, maximum effort). Rounds 5 to 9 also had two gates by gpt-6-astra (extra-high effort):
one on the vendored library, its wrapper, the signature cache and the build, the other on the rule, its
activation, policy, the tests and the measurements. Round 10 had the second gate again, on the third
machine's data. The gates found that in a build compiling the C files with MSVC and the C++ with
Clang, the vendored library would have taken its big-endian code on a little-endian machine and refused
valid signatures; that the wrapper then kept a plain MSVC build from compiling; that the kernel library
lacked the vendored objects; and that a node given the default signet's challenge explicitly could turn
this rule on for the default signet (patch 69 now refuses this repository's signet options with that
challenge, tested in 72 and 73). The series fixes each. Patch 78 came from the measurements, not from
a review. The first gate passed the series in rounds 8 and 9, the second in round 10; rounds 10 to 14
changed only the measurement kit, and the review of round 14 passed it with no new finding.

The measurement needs a hook in the library that makes verification walk its slowest path. That hook
and the scripts are in `contrib/m4-measure/`, as a patch applied on top of the series in a separate
tree: nothing applies it, it is not in `patches-m4/`, and with it CMake builds `bench_bitcoin` and a
measurement-only node for the whole-block script, nothing else, and nothing it builds can be
installed. Its README says how to repeat the measurements.

`contrib/m4-crosscheck/` checks the vendored verifier on its own, across architectures: 50 known-answer
vectors (the NIST ACVP sigVer vectors of SLH-DSA-SHA2-128s, the SLH-DSA signatures of the p2mr-ts vectors,
a fixture, and one-bit-flipped copies of the valid signatures) gave the same results on x86-64 with GCC and
Clang, on i386, and under qemu-user on aarch64, armhf and big-endian s390x, each at `-O0` and `-O3`, with and
without UBSan, and no warning or UBSan report. Its `run-boringssl.sh` runs the same vectors through BoringSSL
instead (commit `437b75f3`, 2026-10-15): on x86-64, and on aarch64 under qemu-user, every result was the same
as the vendored verifier's.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch ../bitcoin-p2mr-patches/patches-m3/*.patch \
       ../bitcoin-p2mr-patches/patches-m4/*.patch
```

The series is exported from the Core tree, where the thirteen M4-S commits sit on the six earlier patch
sets as `git am` applies them; `dde712f` is the last commit of `patches-m3/` there:

```bash
git format-patch --start-number 66 dde712f..55b5f56 -o patches-m4
(cd patches-m4 && sha256sum -b *.patch) > SHA256SUMS-m4
```

## Experimental M4-R series (`patches-m4r/`)

Sixteen patches, applied on top of `patches/`, `patches-m05/`, `patches-spacing/`, `patches-m1/`,
`patches-m2/`, `patches-m3/` and `patches-m4/`, in that order. They add M4-R1, a rescue lane for P2MR
leaves of version `0xe0`: from a height `H4R`, in an executed leaf of that version, an elliptic curve
signature check whose signature element is a rescue token is checked by verifying a VOLE-in-the-head
proof, carried in the input's annex, that the spender knows the seed behind the key. **It relaxes the
rules: it is a hard fork** for M3 and M4-S nodes. A build without `patches-m3/` does not run these leaves
and keeps following, checking less.

**Ark-0 opens the lane from height 51000.** `H4R` is fixed in the code as `ARK0_RESCUE_HEIGHT` (patch 94),
announced about two weeks before it; below it an Ark-0 node checks every block as an M4-S node does.
A first build with 63000, four weeks ahead, was published on 2026-10-30 and replaced the same day,
before it was announced.
Regtest has the lane from the final tripwire height, and another custom signet from
`-signetrescue=<height>`, which needs `-signettripwire`. The validation weight of a rescue check,
`VALIDATION_WEIGHT_PER_P2MR_RESCUE_CHECK`, is **130,000**, set from the two gates of `contrib/m4r-measure`
(patch 90).

The proof system is that of [ark0-rescue](https://github.com/duncan0k/ark0-rescue) `SPEC.md` v0.2 (version
byte `0x02`, statement `0x01`; revisions 3 and 4 change only the wording of revision 2), whose Rust
crate the series vendors, unmodified, from commit `3c90cd4` (the reviewed crate, republished from
`f5a2bc0` with the same tree) with its dependencies in `src/rescue/`, and builds into a static library
with Rust 1.97.0:
building the node now needs `cargo` and `rustc` 1.97.0. Its security rests on an argument in the classical
random oracle model; it has had no external review. It is an experiment of the Ark-0 test signet; it is not
part of BIP-360 or BIP-361, and it is not proposed for Bitcoin. `doc/p2mr-rescue.md`, added by the series,
is its specification.

| # | Commit | Content |
|---|---|---|
| 79 | rescue: vendor the ark0-rescue verifier and build it as a static library | the crate `voleith` at ark0-rescue `3c90cd4`, the reviewed crate, in `src/rescue/voleith/`, its dependencies in `src/rescue/vendor/` (the library compiles only `keccak` and `zeroize`, and on aarch64 also `cpufeatures` and `libc`; the 40 packages that no build compiles kept as their manifests only), a README of every file's SHA-256 and the licences; built with `cargo build --release --offline --locked --frozen --no-default-features --lib`, Rust 1.97.0, every local path remapped, `panic = "unwind"`; linked into `bitcoin_consensus` and `bitcoinkernel`, whose shared form exports none of its symbols, while a static kernel installs the archive as `libbitcoinkernel_voleith`, which `Libs.private` lists with the system libraries it needs (as with upstream's static kernel, a program links it with a C++ compiler driver); no `-lgcc_s` or `-lutil`; the crate's prover tools for the functional tests only |
| 80 | script: add the P2MR rescue lane to leaf version 0xe0 | `SCRIPT_VERIFY_P2MR_NO_RESCUE`, a restricting flag in neither static set; rules R1 to R8 before the tripwire rule; the token and annex; `SignatureHashP2MRRescue`; R5 with libsecp256k1; R7 through `voleith_verify_s1` with a 96-byte message; `VALIDATION_WEIGHT_PER_P2MR_RESCUE_CHECK`, 100,000, provisional here and set by 90; four new script errors; cache entries under a fifth salted hasher, padded with `R` |
| 81 | consensus: deploy the P2MR rescue lane, closed on Ark-0 until its height is decided | buried deployment `p2mr_rescue`; `ARK0_RESCUE_HEIGHT` unset here (never), set to 51000 by 94; `-signetrescue`; regtest following the final tripwire height, an explicit height below it refused; the network id, SHA256 of the challenge or of `regtest`; the startup log |
| 82 | policy: relay rescue spends only in template R1, once the lane is open and the checks are disabled | the mempool's flags open the lane only at the tip itself; no rescue spend while elliptic curve checks still work for the next block; template R1 standard, its token exempt from the 80-byte limit; removal below the height; the P2P gate for peers without `noban`, before the orphan pool, with txid and wtxid answered |
| 83 | rpc, validation: report the rescue lane in gettripwireinfo and log rescue spends | the `rescue` object of `gettripwireinfo`; a log line for each rescue spend once its block is in the active chain |
| 84 | test: add p2mr_rescue_tests and the vectors it checks, with their generator | eight transactions with nine rescue inputs, proved once by the crate's prover; the rescue vectors of p2mr-ts, which agree byte for byte; the parameters, every rule, the flags in all combinations, the cache, the flag monotonicity with every prevout, the template |
| 85 | test: add feature_p2mr_rescue.py and feature_p2mr_rescue_signet.py | activation, the mempool, reorganizations, the P2P gate, the hard fork against an M4-S node, restarts and pruning; a custom signet with `-signetrescue` (amended on 2026-10-30: the test no longer waits for a connection that the M4-S node drops at the first rescue block) |
| 86 | test: add fuzz targets for the P2MR rescue lane | `p2mr_rescue_token`, `p2mr_rescue_verify`, `p2mr_rescue`, `p2mr_rescue_script_flags` |
| 87 | bench: time the rescue verifier and the whole path of a rescue check | `VerifyP2MRRescueProofValid`, `VerifyP2MRRescueProofWorstInvalid`, `VerifyScriptP2MRRescue` |
| 88 | doc: describe the P2MR rescue lane | `doc/p2mr-rescue.md` |
| 89 | test: rename the context constant of slhdsa128s_tests, a type in windows.h | `CONTEXT` of `src/test/slhdsa128s_tests.cpp` (from `patches-m4/`) becomes `TEST_CONTEXT`, which a MinGW build of `test_bitcoin` needs: `windows.h` defines a type `CONTEXT` |
| 90 | consensus: set the validation weight of a rescue check to 130,000 | `VALIDATION_WEIGHT_PER_P2MR_RESCUE_CHECK` = 130,000, from the two gates of `contrib/m4r-measure` (at 100,000 the single-check gate asked for 96,579 to 106,234 and the whole-block gate failed by a hair), within the bound of 130,333; the `two_checks` vector and the R4 case with more padding; `doc/p2mr-rescue.md` |
| 91 | build: relink an Apple shared kernel after the verifier changes, and no test tools in a cross build | on Apple platforms, the shared kernel, which links the Rust archive with `-hidden-l`, lists it in `LINK_DEPENDS`; the Rust test tools only in a native build, a cross build's functional tests taking a native `voleith-prove` through `VOLEITH_PROVE` |
| 92 | test: copy the rescue record before appending it to its own annex | `vector::insert` with iterators into the vector itself, which the standard does not allow |
| 93 | doc: the rescue lane's accepted risks, wallet duties and provenance after review | `doc/p2mr-rescue.md`: the accepted risks, what wallets and operators must do, why `network_id` is untagged, R3 as the one-check limit, the weight's measurements at 130,000 on two machines; `src/rescue/README.md`: the republished ark0-rescue commit `3c90cd4` (the tree of `f5a2bc0`) and `SPEC.md` v0.2 revision 3; the test framework's message names `VOLEITH_PROVE` |
| 94 | consensus: open the P2MR rescue lane on Ark-0 at height 51000 | `ARK0_RESCUE_HEIGHT` = 51000, fixed in the code, about two weeks after the release (regenerated on 2026-10-30 from a version with 63000, four weeks after it); the test of the fixed height (the flags of heights 50999 and 51000 differ by exactly `SCRIPT_VERIFY_P2MR_NO_RESCUE`); `doc/p2mr-rescue.md`: Ark-0 from block 51000, what an operator of a node without the lane must know, and the single-check gate's paused and continuous figures |

It is a hard fork. A node built without `patches-m4r/` (an M3 or M4-S node) refuses the first block with
a rescue spend and stops; upgraded later, it continues after `bitcoin-cli reconsiderblock <hash>` of that
block. `feature_p2mr_rescue.py` shows both with an M4-S build as the late node
(`M4S_BITCOIND=<its bitcoind>`). Bitcoin Core's wallet does not make rescue spends: the proofs are made
off the node, with the prover of ark0-rescue.

`patches-m4r-killswitch/` holds the kill switch, patch 95, which is **not** part of the series: a soft
fork that closes the lane again from a height (`p2mr_rescue_end`), with the mempool following it,
prepared and tested in case the proof system or its verifier fails. It applies on top of
`patches-m4r/`, with `SHA256SUMS-m4r-killswitch`.

`contrib/m4r-measure/` holds the measurement-only kit of the validation weight, never part of a node: the
single-check gate and the whole-block gate. At 100,000 the whole-block gate failed by a hair; patch 90
sets 130,000, at which both pass. On the measuring machine, a cloud VM (Intel Xeon, 4 vCPUs), the
single-check gate asked for at most 83,641 and the largest whole-block ratio was 0.660; on the operator's
machine (AMD EPYC, 8 CPUs) at most 68,055 and 0.661. These are indicative: the kit's README says how they
were measured and how to repeat them.

Verification record (2026-10-25, the release pipeline of `contrib/k3s`: Ubuntu 24.04 / g++ 13.3 / Rust
1.97.0 / 8 CPUs, the files in `patches-m4r/` as published): from a fresh clone of v31.1 with the 94
patches of the eight sets, `test_bitcoin` passed 795 of 801 test cases and one more with a warning, and
skipped 5 as before; the P2MR and signet functional scripts and `p2p_segwit.py`, 14 in all, passed,
`feature_p2mr_rescue.py` among them with the M4-S release's `bitcoind` as the late node, and so did the
default functional suite with the extended tests, 283 passed and 17 skipped. A second build, from a fresh
clone with an empty compiler cache, produced the same five binaries, byte for byte. On a second machine
(Ubuntu 24.04 / 4 vCPUs), from clean clones, the unit tests gave the same result, and both rescue
functional tests and `rpc_blockchain.py` passed; an Ark-0 node with no peers logged the lane from height
63000 and listed `p2mr_rescue` at that height; and with `patches-m4r-killswitch/` its own functional test
passed. Earlier, the static library of the verifier was byte-identical in cold builds at two paths, and
so was `bitcoind` once its debug sections (secp256k1's absolute paths) and build id were removed; the
Rust library adds no `NEEDED` entry and no prover symbol.

Verification record of the regenerated series (2026-10-30, the same pipeline and toolchain, the files in
`patches-m4r/` as published here): from a fresh clone of v31.1 with the 94 patches, `test_bitcoin` passed
795 of 801 test cases and one more with a warning, and skipped 5; the P2MR and signet functional scripts
and `p2p_segwit.py`, 14 in all, passed, `feature_p2mr_rescue.py` among them with the M4-S release's
`bitcoind` as the late node, and so did the default functional suite, 280 passed and 17 skipped. The
three extended tests, which passed with the first build, were not run again. A second build, from a
fresh clone with an empty compiler cache, produced the same five binaries, byte for byte, and passed the
unit tests, `feature_p2mr_rescue.py` (with the M4-S `bitcoind`), `feature_p2mr_rescue_signet.py`,
`feature_p2mr_slhdsa128s.py` and `feature_p2mr_tripwire.py`. An earlier run of the regenerated series,
before patch 85 was amended, failed `feature_p2mr_rescue.py` once, at the connection described at the end
of this section, and passed every other test. The checks on a second machine above were made with the
first build and were not repeated.

Review status: Codex (gpt-6.1-sol at maximum effort) reviewed the design in seven rounds, ten reviews in
all, before it was frozen, and the series in nine more rounds; the later patches were reviewed as well.
gpt-6-astra (extra-high effort) then gated the series in two parts, the verifier with its build and the
static kernel, and the rule with its activation, policy and tests, and passed both, the first in its
second round. The reviews found that the log of rescue spends compared every 32-byte push of a
script with the token by an elliptic curve operation that no validation weight paid for: a block built
for it took about 17.5 minutes to connect. The log now looks only at template R1 and makes no curve
operation. They also found
gaps in shielding the Rust build from the environment, rebuilds that a removed or back-dated vendored file
did not trigger, a static kernel installed without the Rust archive, and Apple's shared kernel exporting
Rust symbols; the series fixes each. There has been no external review. Two cryptographic reviews of
the final proof system by AI models, gpt-6-astra and Claude (Fable 5.1), found no forgery, no malleable
proof and no way around the rules. gpt-6-astra did not pass it (NOT-YET) on one point, that a rescue
should count only once the elliptic curve checks are disabled; the series leaves that to the mempool, to
wallets and to the block producer (`doc/p2mr-rescue.md`, "Where the lane applies", "Policy" and "Wallets
and operators"). Fable 5.1 passed it. Patch 94 was reviewed by gpt-6.1-sol (maximum effort) and gated by
gpt-6-astra (extra-high effort), neither with a finding, in both its versions: the first with the
height 63000 (a wording change to `doc/p2mr-rescue.md`, in two places, followed it), the second with
51000. gpt-6.1-sol (high effort) also reviewed the change to patch 85, without a finding.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch ../bitcoin-p2mr-patches/patches-m3/*.patch \
       ../bitcoin-p2mr-patches/patches-m4/*.patch ../bitcoin-p2mr-patches/patches-m4r/*.patch
```

The series is exported from the Core tree, where the sixteen M4-R commits sit on the seven earlier patch
sets as `git am` applies them, and the kill switch on top of them; `10a625c` is the last commit of
`patches-m4/` there:

```bash
git format-patch --start-number 79 10a625c..cdb1259 -o patches-m4r
(cd patches-m4r && sha256sum -b *.patch) > SHA256SUMS-m4r
git format-patch --start-number 95 cdb1259..79b74fa -o patches-m4r-killswitch
(cd patches-m4r-killswitch && sha256sum -b *.patch) > SHA256SUMS-m4r-killswitch
```

On 2026-10-30 two patches were regenerated, on a tree where `git am` had applied the published
patches 1 to 94. The commit of patch 94 was amended for the height 51000. The commit of patch 85 was
amended in one place: `test_late_upgrade` in `feature_p2mr_rescue.py` opens the connection to the M4-S
node without waiting for it. That node drops the connection when it refuses the first rescue block, and
the test failed whenever it did so before `connect_nodes` had seen the connection. Patches 86 to 94 were
replayed on the amended commit, and patches 85 and 94 exported again with
`git format-patch --start-number 85` over the last ten commits. The files of patches 79 to 84 and 86 to
93 are the published ones; for 86 to 93 the new export differs only in the commit hash on its first
line and the git version on its last. The kill switch was applied on top with `git am -3` and exported
again with `git format-patch -1`, its change the same.

## Experimental M4-T series (`patches-m4t/`)

Ten patches, applied on top of `patches/`, `patches-m05/`, `patches-spacing/`, `patches-m1/`,
`patches-m2/`, `patches-m3/`, `patches-m4/` and `patches-m4r/`, in that order, without the kill switch.
They add M4-T, P2MR leaf version `0xe2`: from a height `H4T` (`p2mr_lattice_tripwire`, a buried
deployment), a leaf of that version at depth one or more executes as one of `0xc0` does; its elliptic
curve checks follow the tripwire of `0xe0` exactly, and in a block whose parent leaves one of three
*lattice tripwire outputs* missing from the UTXO set, `OP_CHECKMLDSA44` with a non-empty signature in it
fails. `OP_CHECKSLHDSA128S` is never disabled. It only makes more blocks invalid: a soft fork for M4-R
nodes. **On Ark-0 it applies from `H4T` = 55000**, with the three outputs below, all created by
transaction `aac5a1fef01545c338de92bceda520684a49682f2ec546900a4dbe99eba8827c` at height 39971; this
series leaves `ARK0_LATTICE_TRIPWIRE_HEIGHT` never and the list empty, as `0xe0` was before patch 65,
and patch 113 (`patches-m4b/`) sets them, with M4-B's height and key, so that both rules start at
the same block. Regtest executes `0xe2` where `0xe0` and `OP_CHECKSLHDSA128S` both execute,
and another custom signet from `-signetlatticetripwire=<height>@<txid:vout>[,...]`, which needs
`-signetmldsa44`, `-signettripwire` and `-signetslhdsa128s` at or below its height. The script flags
take bits 27 (`SCRIPT_VERIFY_P2MR_LATTICE_TRIPWIRE`) and 28 (`SCRIPT_VERIFY_P2MR_MLDSA_DISABLED`).

The first output's key is a NUMS ML-DSA-44 key, SHAKE256 of `"MLDSA44-NUMS/v1" || 0x00 ||
"lattice-tripwire/0"` read as FIPS 204 key generation without a secret, SHA256
`591dae318a0fdde81a590eab8c8581e07657d2c30b97cf31d87bafe636c92805`, which the unit tests compute again
with mldsa-native and the functional tests with Python. In M4-R's rescue lane, an elliptic curve check in
`0xe2` is rescuable from the higher of `H4R` and `H4T` (rule 4R-4), valid in a block but not relayed
(template R1 is of `0xe0` only); the disabled ML-DSA-44 check is not rescuable (that is M4-R2's).

| Output | Outpoint | Label | ML-DSA-44 public key SHA-256 |
|---|---|---|---|
| L1 | `aac5a1fe…eba8827c:0` | `NUMS ML-DSA-44` | `591dae318a0fdde81a590eab8c8581e07657d2c30b97cf31d87bafe636c92805` |
| L2 | `aac5a1fe…eba8827c:1` | `destroyed key` | `c7a02f1f92cb9b73dc324dab81e85737b43cbc06acf8c3d959e68153eaa1df44` |
| L3 | `aac5a1fe…eba8827c:2` | `drill key` | `5237bdf62ebe594076000f2231b7fcf741e01a7482ffa64f50cc3ce14c28b495` |

Their keys, leaf scripts, scriptPubKeys and addresses are in `ark0/lattice-tripwires/`. An Ark-0 node
logs the height, the three outpoints, their labels and key hashes at startup, in one line that
operators compare.
It is an experiment of the Ark-0 test signet; it is not part of BIP-360, and it is not proposed for
Bitcoin. `doc/p2mr-lattice-tripwire.md`, added by the series, is its specification.

| # | Commit | Content |
|---|---|---|
| 96 | script: add P2MR leaf version 0xe2, whose ML-DSA-44 checks can be disabled | the leaf version, the two flags, `m_lattice_tripwired_leaf{false}`, `m_tripwired_leaf` for `0xe2` too, `flags` into `EvalCheckMLDSA44` and the check between the public key and the signature chunks, `SCRIPT_ERR_P2MR_MLDSA_DISABLED`; the fuzz masks; `p2mr_ts_m4_tests.cpp`, whose four pq2 spends of p2mr-ts at `0xe2` now execute and pass |
| 97 | consensus: deploy P2MR leaf version 0xe2 with lattice tripwire outputs, inactive on Ark-0 | `p2mr_lattice_tripwire`, the last buried deployment; the outputs; Ark-0 constants unset, with their static asserts; `-signetlatticetripwire` and its checks; `-testactivationheight=p2mr_lattice_tripwire@N`; the startup lines |
| 98 | validation: fail ML-DSA-44 checks in leaf version 0xe2 once a lattice tripwire output is missing | "present" with the cutoff as a parameter; the state, decided in `ConnectBlock` where and from the view M3's is |
| 99 | policy: relay spends of leaf version 0xe2 once active, and check them again when a tripwire goes | the mempool's flags for the next block; one recheck for both tripwires, at both moments; `SpendsP2MRTripwiredLeaf` split; removal below `H4T`; `IsWitnessStandard`, with S2 not standard in `0xe2` |
| 100 | rpc, validation: report the lattice tripwire outputs in gettripwireinfo and log their spends | the `lattice` object in the same `cs_main` snapshot; the spend log; the state at startup and at `H4T` |
| 101 | test: add script tests for P2MR leaf version 0xe2 | 150 rows of `script_tests.json` and their generator: the elliptic curve rows of `0xe0` again for `0xe2` (`OP_CHECKSIGVERIFY`, `OP_CHECKSIGADD`, signature sizes and hash types, public key types, error priority), and no signature of any of the three kinds reusable across leaf versions |
| 102 | test: add unit tests for the P2MR lattice tripwire parameters, options and state | `p2mr_lattice_tripwire_tests`: Ark-0 inactive, the NUMS key, the options, the state, the view `ConnectBlock` reads, the policy |
| 103 | test: add feature_p2mr_lattice_tripwire.py, feature_p2mr_lattice_tripwire_signet.py and feature_p2mr_lattice_tripwire_storage.py | activation, triggers (the first slot spendable too, an outpoint never created), the mempool with exact sets, reorganizations, both tripwires, the rescue lane in `0xe2`, restarts, a late upgrade, the options; a custom signet and an Ark-0 node; assumeutxo and pruning |
| 104 | test: cover leaf version 0xe2 in the P2MR fuzz targets | `p2mr_mldsa44`, `p2mr_rescue`, `p2mr_slhdsa128s` |
| 105 | doc: describe P2MR leaf version 0xe2 and its lattice tripwire outputs | `doc/p2mr-lattice-tripwire.md` |

Verification record (2026-10-31, Ubuntu 24.04 / g++ 13.3 / Rust 1.97.0 / 4 CPUs, the files in
`patches-m4t/` and `patches-m4b/` as published here): from a fresh clone of v31.1, `apply.sh` with
`SERIES` set to the ten sets checked every checksum file and applied the 111 patches, built them and passed
its own tests; `test_bitcoin` passed 814 of 820 test cases and one more with a warning, and skipped 5 (the
M4-R node: 795 of 801, the same warning and skips); `script_tests` holds 150 rows of leaf version `0xe2`.
The P2MR and signet functional scripts, `p2p_segwit.py`, `feature_signet.py`, `feature_taproot.py` and
`rpc_blockchain.py`, 21 runs (18 for the M4-R node), all passed, `feature_p2mr_rescue.py` without an M4-S
`bitcoind`. A build with `BUILD_FOR_FUZZING` ran `p2mr_slhdsa128s`, `p2mr_mldsa44` and `p2mr_rescue` over
30,000 random inputs each, with no failure; no fuzzing engine was run. The default functional suite and
the extended tests were not run. With an earlier set of tests, on the same code, the operator's build on
de1 passed `test_bitcoin` (814 of 820), 23 P2MR functional runs and the default functional suite (284
passed, none failed).

Review status: M4-T and M4-B share one design. Codex (gpt-6.1-sol at maximum effort) reviewed it in five
rounds, then its revision v0.6 in two more, before it was frozen. The series was reviewed in two rounds.
Round 1 found one Medium and three Low. The Medium, that a depth-0 `0xe2` spend with an 81-byte element is
standard on the released node and refused by this one at every height, is kept, as rule 4T-4 requires: a
limit that started at the height would leave a mempool boundary there, and `doc/p2mr-lattice-tripwire.md`
says so in its Policy section. The three Low were fixed: regtest's default `H4T` now follows the height of
`OP_CHECKMLDSA44` too, and a node refuses to start with `H4T` below any of the heights it needs;
`-signetlatticetripwire` refuses an outpoint with a null txid, which had made every coinbase log a false
spend; and the Ark-0 constants are one array whose consistency a `static_assert` checks, where the old check
passed with no creation height. Tests were added for the two flags' bits, for no ML-DSA-44 verification once
disabled, both tripwires in one block and in adjacent blocks, an output missing before activation, outputs
moved and confirmed again, and the options' edge values. Round 2 passed the series. gpt-6.1-sol (maximum
effort) reviewed patch 113, the Ark-0 values, and found one Low, a statement on how `H4T` was chosen, since
corrected. gpt-6-astra (extra-high effort) then gated the release build of both series with patch 113: no
Critical, High or Medium finding, and one Low, left as it is: the M4-S startup line lists `0xe2` among the
leaf versions with `OP_CHECKSLHDSA128S` from height 32000, and the help of `gettripwireinfo` applies
`ec_disabled_next_block` to `0xe2`, though leaves of that version run only from height 55000.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch ../bitcoin-p2mr-patches/patches-m3/*.patch \
       ../bitcoin-p2mr-patches/patches-m4/*.patch ../bitcoin-p2mr-patches/patches-m4r/*.patch \
       ../bitcoin-p2mr-patches/patches-m4t/*.patch
```

The series was exported from the Core tree where it was written, on the eight earlier patch sets as
`git am` applies them (`bd63ee9` the last commit of `patches-m4r/` there), and 0096 to 0100 are still
those files. 0101 to 0105, which later tests changed, are exported from the tree where M4-B sits on
them; `c667973` is patch 0100 there:

```bash
git format-patch --start-number 96 bd63ee9..868ed64 -o patches-m4t      # 0096 to 0100 as published
git format-patch --start-number 101 c667973..b9e5fd5 -o patches-m4t     # 0101 to 0105
(cd patches-m4t && sha256sum -b *.patch) > SHA256SUMS-m4t
```

## Experimental M4-B series (`patches-m4b/`)

Eight patches, applied on top of `patches/`, `patches-m05/`, `patches-spacing/`, `patches-m1/`,
`patches-m2/`, `patches-m3/`, `patches-m4/`, `patches-m4r/` and `patches-m4t/`, in that order, without the
kill switch. The first seven were written on M4-R, next to M4-T, and rebased onto M4-T as 0106 to 0112;
the eighth, 0113, sets the Ark-0 values of both M4-T and M4-B. They add
M4-B, a second block signature on a signet: from a height on, every block also carries an
SLH-DSA-SHA2-128s signature in a coinbase output right before its witness commitment output, `6a 4d b5 1e 50 51 48 31 01 || sig` (7,865 bytes), next to M2's ML-DSA-44 signature;
the producer signs the SLH output first, then ML-DSA-44, then the classical signet solution. A block
without it, or with a wrong one, is refused as `bad-signet-slhblk`. It only makes more blocks invalid: a
soft fork for M4-R and M4-T nodes. **On Ark-0 it is required from `H4T` = 55000**, the height of M4-T
there too (one constant, `ARK0_H4T`, holds it for both), by the key
`012b50fafe6e265ce48cb16b0c28cfe25957c6b9410e353bcb88733b9a841b5e` (`PK.seed || PK.root`), SHA256
`a64c10772542226abe2b1495b2576f50773d3725c5065f48abb5d4559fdef569`, which an Ark-0 node logs at startup;
0106 to 0112 leave `ARK0_SLH_BLOCK_HEIGHT` never and `ARK0_SLH_BLOCK_PUBKEY` unset, and 0113 sets
them. With `patches-m5k/` that key is only the first one in force, from the height of that series. The
producer starts putting the SLH output in its blocks at 53080 at the latest. Another custom signet gets it
from `-signetslhblock=<pubkey>@<height>`, which needs `-signetpqblock` at or below its height. The series
also builds `signet-slh-sign`, the producer's signer: a static, non-PIE C program over the vendored
SLH-DSA library, which no node binary links.

It is an experiment of the Ark-0 test signet; it is not part of BIP-360, and it is not proposed for
Bitcoin. `doc/signet-slhblock.md`, added by the series, is its specification. The producer side is in `contrib/k3s/ark0/`
(`ark0.py`, the key procedure in its README, the `ark0-slh-signer` Secret's manifest) and
`contrib/k3s/check-signer.sh`.

| # | Commit | Content |
|---|---|---|
| 106 | signet: require an SLH-DSA-SHA2-128s block signature from a height on (-signetslhblock) | the rule in `CheckBlock`, after M2's, the message, the option and its checks, Ark-0 constants unset, the startup line |
| 107 | test: add signet_slhblock_tests and the p2mr-ts vectors of the message | the unit tests and three p2mr-ts vectors |
| 108 | build: add signet-slh-sign, the SLH-DSA block signer of a signet block producer | `src/signet-slh-sign.c`, its three CMake targets, the sanitizer and split-stack refusals |
| 109 | test: sign signet blocks with SLH-DSA in the functional framework, and test signet-slh-sign | `test_framework/signet_slh.py`, `tool_signet_slh_sign.py` |
| 110 | test: add feature_signet_slhblock.py | activation, the negative list, an old node, reindex, compact blocks, a late upgrade, a full block, the Ark-0 producer's way; the BIP34 heights of the design through `submitblock` |
| 111 | test: add the signet_blocksig fuzz target for both signet block signature parsers | M2's and M4-B's parsers on a custom signet |
| 112 | doc: describe -signetslhblock | `doc/signet-slhblock.md` |
| 113 | consensus: set H4T, the lattice tripwire outputs and the SLH-DSA block key of the Ark-0 signet | `ARK0_H4T` = 55000 for both rules, the three outputs of `aac5a1fe…eba8827c` created at 39971, the SLH-DSA block key, their static asserts; the Ark-0 start-up lines; the Ark-0 unit and functional tests; `feature_signet_slhblock_lattice.py`, both rules from one height; both docs |

Verification record (2026-10-31, Ubuntu 24.04 / g++ 13.3 / Rust 1.97.0 / 4 CPUs, the files in
`patches-m4t/` and `patches-m4b/` as published here): from a fresh clone of v31.1, `apply.sh` with
`SERIES` set to the ten sets checked every checksum file and applied the 111 patches (the tree identical to
the development tree), built them and passed its own tests; `test_bitcoin` passed 814 of 820 test cases
and one more with a warning, and skipped 5 (M4-T alone: 807 of 813; M4-B alone: 802 of 808); the union of
both series' functional lists, 24 runs, all passed, `feature_signet_slhblock.py` (with its BIP34 heights)
with the M4-R release as its old node and `feature_p2mr_rescue.py` without an M4-S `bitcoind`;
`test_m4b_producer.py` passed its 64 checks (11 under `python3 -O`) and `stage-miner.sh --self-test` its 59
cases, also under `bash -x`. A build with `BUILD_FOR_FUZZING` ran `signet_blocksig` over 30,000 random
inputs and over its saved corpus of 2,553, with no failure; no fuzzing engine was run. The default
functional suite and the extended tests were not run.

Review status: M4-B shares its design with M4-T (above). The node rules passed in the first round. The
producer side, the signer, its build, the release check and the key procedure, took eleven rounds, the
last with no finding. Round 1 found two High: the signer left core dumps on, and the key procedure put
the 48-byte key on disk in plaintext. Later rounds refused, at three layers (the signer's source, the
configure check and the release check of the image), the builds that move stack frames out of reach of
the signer's stack scrub (AddressSanitizer's fake stack, SafeStack's unsafe stack, GCC's split stacks);
made the signer static; and made the key procedure fail closed. The join with M4-T was reviewed as well:
two Low findings in the scripts that apply the series, both fixed.

```bash
git am ../bitcoin-p2mr-patches/patches/*.patch ../bitcoin-p2mr-patches/patches-m05/*.patch \
       ../bitcoin-p2mr-patches/patches-spacing/*.patch ../bitcoin-p2mr-patches/patches-m1/*.patch \
       ../bitcoin-p2mr-patches/patches-m2/*.patch ../bitcoin-p2mr-patches/patches-m3/*.patch \
       ../bitcoin-p2mr-patches/patches-m4/*.patch ../bitcoin-p2mr-patches/patches-m4r/*.patch \
       ../bitcoin-p2mr-patches/patches-m4t/*.patch ../bitcoin-p2mr-patches/patches-m4b/*.patch
```

The series is exported from the Core tree, where the seven M4-B commits sit on the ten M4-T commits
as `git am` applies them; `b9e5fd5` is the last commit of `patches-m4t/` there:

```bash
git format-patch --start-number 106 b9e5fd5..7a5628e -o patches-m4b
git format-patch --start-number 113 -1 aadb5f5 -o patches-m4b         # 0113, on 0001 to 0112 as git am applies them
(cd patches-m4b && sha256sum -b *.patch) > SHA256SUMS-m4b
```

Verification record of 0113 (2026-11-02, Ubuntu 24.04 / g++ 13.3 / Rust / 4 CPUs, the files as published
here): from a fresh clone of v31.1, `apply.sh` with `SERIES` set to the ten sets checked every checksum
file and applied the 112 patches, built them and passed its own tests; `test_bitcoin` passed 814 of 820 test cases and one more with a warning, and skipped 5; the
P2MR and signet functional scripts, `p2p_segwit.py`, `feature_taproot.py` and `rpc_blockchain.py`, 24
runs, and `feature_signet_slhblock_lattice.py`, all passed; `test_m4b_producer.py` passed its 69 checks
(16 under `python3 -O`) and `check-signer.sh` the build's signer. Before 0113 the same runs passed on
0001 to 0112 (814 of 820, one warning, 5 skipped; 24 runs; 64 and 11 producer checks). The default
functional suite, the extended tests and fuzzing were not run. 0113 was exported again afterwards with three
statements corrected, on how `H4T` was chosen (its message, `doc/p2mr-lattice-tripwire.md` and a comment in
`src/kernel/chainparams.h`); its code and tests are the ones these runs passed.

M4-T and M4-B were released on 2026-11-03, with patch 113, as the release `ark0-node-m4tb` of this
repository ("Prebuilt node", below). Verification record of that build (2026-11-02, the release pipeline of
`contrib/k3s`: Ubuntu 24.04 / g++ 13.3 / Rust 1.97.0 / 8 CPUs, the files as published here): from a fresh
clone of v31.1 with the 112 patches of the ten sets, `test_bitcoin` passed 814 of 820 test cases and one
more with a warning, and skipped 5; 24 P2MR, signet and related functional scripts passed, 25 runs with
`rpc_blockchain.py` over both transports (`feature_p2mr_rescue.py` with the M4-S release's `bitcoind` as the
late node); the default functional suite passed, 286 passed and 17 skipped. A second build from a fresh
clone with an empty compiler cache (503 compilations, no cache hit) produced the same five binaries and
`signet-slh-sign`, byte for byte, and passed the unit tests and five functional scripts of the two series.
Run without peers, an Ark-0 node of this build logged both start-up lines of `ark0/NETWORK.md`, "Rule change
at height 55000 (M4-T and M4-B)", listed `p2mr_lattice_tripwire` as buried at 55000, and returned the
`lattice` object of `gettripwireinfo`. As for M4-R, the four binaries with the Rust library need glibc 2.39
and `bitcoin-cli` needs 2.34. The producer's signer, `signet-slh-sign`, is static and not in the release.
Their SHA-256:

| Binary | SHA-256 |
|---|---|
| `bitcoind` | `a352d945fce8498b81b2d9406eb3258bbcada73613630db6cff101507430a246` |
| `bitcoin-cli` | `977c1ab17d4330bcde6c595784197f3ab7eaf402833c0fd50651847f24703551` |
| `bitcoin-tx` | `16d2227f61191b8e2136e1ab08c09018cc6d6bfdd6226c38514cc1083cdc4f74` |
| `bitcoin-util` | `1e5b95b1ed5e64c5c786d16846ebff8776ea9c8d0de92b7b5fc31c3405a2c329` |
| `bitcoin-wallet` | `a9385cf0278a3e736c274906427b107c3fb8e21060e4e25d1c6d90dfc59d14cb` |
| `signet-slh-sign` | `a44525d983e7a8771c42246b5045a3b602c3ebe08971b6259bc59a7325bd32de` |

## Prebuilt node

The release `ark0-node-m5` of this repository carries the build with all thirteen patch sets, to which the
operator's five nodes moved on 2026-12-02: the five binaries for x86_64 Linux in an archive,
`ark0-node-m5-x86_64-linux-gnu.tar.gz`, and the same build as a container image,
`ghcr.io/duncan0k/ark0-node`, to be pulled by its digest. Its `SHA256SUMS` lists the archive, the
binaries in it and the image manifest, whose SHA-256 is the image digest, and `SHA256SUMS.asc` signs
that file with the release key in `ark0/release-signing-key.asc`. `ark0/JOIN.md`, section 1, says how to
check both, what the binaries need from the system and how to move a node to this build.

The release before, `ark0-node-m4tb`, carries the build with the first ten patch sets, which those
nodes ran until 2026-12-02. It keeps following Ark-0 past height 73000, but checks neither M5-W nor M5-K, and
it stops at the first block signed by a new key (`ark0/NETWORK.md`, "Rule change at height 73000 (M5-W
and M5-K)"). So does `ark0-node-m4r`, which carries the first eight and checks neither M4-T nor M4-B
either. `ark0-node-m4r` was
first published on 2026-10-30 with a build that set the lane's height at 63000, and replaced the same day,
under the same tag, with a build that sets it at 51000; a node that runs the first build has to be replaced
as well (`ark0/NETWORK.md`, "Rule change at height 51000 (M4-R)").

The M4-R and M4-T/M4-B binaries are reproducible, on two conditions. In the build image that `contrib/k3s` uses, the
release build and a second build from a fresh clone, with an empty compiler cache and the files in
`patches-m4r/` as published, produced the same five binaries byte for byte; for `ark0-node-m4tb`, with
the ten sets as published, the same five binaries and the same `signet-slh-sign`, which is not in the
release (see the verification record at the end of "Experimental M4-B series"). That image comes from
`contrib/k3s/Dockerfile.builder`, which pins its Ubuntu 24.04 base by digest but not its package
versions: the archive's `BUILDER-PACKAGES.txt` lists the version of every package it had, and
`PROVENANCE.txt` the toolchain, so an image built later matches only if it installs those versions
(snapshot.ubuntu.com serves past ones); its Rust 1.97.0 comes from static.rust-lang.org, each component checked
against the hash in the channel manifest that the Rust release key signs. And the build path,
`/work/src`, is part of the binaries, so a rebuild elsewhere has to use it too.

The releases of the witness program (below) carry builds of the node for its systems, inside its
archives and without the wallet, GUI, ZMQ, IPC and USDT: `bitcoind.exe` for 64-bit Windows; from
`ark0-witness-0.2.0` on also `bitcoind` for macOS 14 and later, one universal file for Apple silicon and
Intel, and `bitcoind` for 64-bit Linux with glibc 2.35 or later, on x86_64 and on aarch64. Up to
`ark0-witness-0.2.0` each build is the M3 node, Bitcoin Core v31.1 with the six patch sets at the tag
`ark0-node-m3`; in `ark0-witness-0.3.0`, the M4-R node, with the eight patch sets at the tag
`ark0-node-m4r`; in `ark0-witness-0.4.0`, the node with the first ten patch sets at the tag
`ark0-node-m4tb`; in `ark0-witness-0.5.0`, the node with all thirteen at the tag `ark0-node-m5`. Each is
cross-compiled with Core's own depends system by a script that stops unless Core and this repository are
at the commits it names. For the rescue verifier of `patches-m4r/`,
`contrib/windows/build.sh` and `contrib/cross/build.sh` install Rust 1.97.0 from static.rust-lang.org,
each component checked against its hash in the channel manifest that the Rust release key signs.

`contrib/windows/build.sh` makes the Windows build, as root in a fresh Ubuntu 24.04 container or machine,
with the mingw-w64 toolchain with POSIX threads; it links without time stamps and strips with
`SOURCE_DATE_EPOCH=1`. Once it has checked the patched tree, it renames one constant, `CONTEXT` in
`src/test/signet_slhblock_tests.cpp`, since `windows.h` declares a type of that name; that file is part of
`test_bitcoin.exe` only. Three clean builds with the script as published here, the third with
`PHASE=build`, gave the same bytes. As with the Linux build, a later build matches only with the same
package versions and only under `/work/src`: `contrib/windows/packages.txt` lists every package of that
third build (among them mingw-w64 11.0.1 with GCC 13.2.0, binutils 2.41.90 and CMake 3.28.3), and the
script writes the list for its own build to `/work/out/packages.txt`. With `PHASE=full`, the default, it also installs Wine, which
its own list then includes, runs the unit tests and syncs the stripped `bitcoind.exe` with Ark-0 under Wine.

`contrib/cross/build.sh` makes the other builds, one `TARGET` at a time, as root in a fresh container:
`macos-arm64` and `macos-x86_64` in Debian 13 with clang and lld 19 and the macOS SDK that Core v31.1 pins,
which the script downloads from bitcoincore.org and checks by its SHA-256 and which is not redistributed;
`linux-x86_64` and `linux-aarch64` in Ubuntu 22.04 with GCC 12, linking the C++ runtime statically, and
failing if a binary needs a glibc newer than 2.35 or any library beyond libc, libm and the loader. The macOS
builds are not stripped: the linker signs the arm64 build ad hoc, and Apple silicon runs only signed code.
`contrib/cross/lipo.sh` checks both macOS builds, joins them into one universal file and checks that it
holds them unchanged; that the signatures are valid is checked on a Mac with `codesign --verify --strict
--all-architectures`, which for the builds of 0.5.0 is still to come. Two clean builds of each of the four
targets with the script as published here gave the same bytes, and joining the macOS builds twice gave the
same universal file. As for Windows, a later build matches only with the same package versions and under
`/work/src`: `contrib/cross/packages-*.txt` list the packages of the published builds.

## Experimental leaf version 0xe4 (`patches-m5w/`)

Twelve patches, 0114 to 0125, applied right after `patches-m4b/` (`apply.sh` refuses any other order). They
add P2MR leaf version `0xe4` (`p2mr_standing`, a soft fork): from a height `H5` its leaves at depth one or
more execute as `0xc0` does, and their elliptic curve checks, and separately their `OP_CHECKMLDSA44` checks,
fail in every block whose parent leaves its own tripwire output missing. On Ark-0 these are the BIP-341 NUMS
output of M3 and the NUMS output of M4-T, already on the chain, one in each group; the drill outputs are in
neither. On Ark-0 `H5` is 73000 (`ark0/NETWORK.md`, "Rule change at height 73000 (M5-W and M5-K)").
`doc/p2mr-standing.md` in the patched tree describes the rules; another custom signet gets them with
`-signetstanding`. Exported with `git format-patch --start-number 114` and checked with
`(cd patches-m5w && sha256sum -b *.patch) > SHA256SUMS-m5w`.

## Experimental M5-K series (`patches-m5k/`)

Forty-seven patches, 0126 to 0172, applied right after `patches-m5w/` (`apply.sh` refuses to apply them
after any other set).
From a height they take the two post-quantum block keys, those of M2 and M4-B, from the chain instead of
from the code: an output, the key anchor, stands for the keys in force, and a transaction that spends it
with a signature by a cold key names the keys that replace them; the new keys land after a delay, when
two blocks announce and confirm the change. The rule is a soft fork until the first block signed by a
new key, which is a hard fork: a node without this series that checks that signature (one built with
`patches-m2/` for a new ML-DSA-44 key, or with `patches-m4b/` for a new SLH-DSA key) stops at that
block's parent. On Ark-0 the height is 73000, and patch 0170 sets the initial anchor and the cold key,
which turns the rule on at that height; without that patch the rule is off on Ark-0. The last two
patches change no behavior: 0171 corrects a few sentences of `doc/signet-blockkeys.md` and brings
`doc/signet-pqblock.md`, `doc/signet-slhblock.md` and two comments in line with these rules, and
0172 aligns `doc/p2mr-rescue.md` with revision 4 of the rescue lane's specification.
`ark0/NETWORK.md`, "Rule change at height 73000 (M5-W and M5-K)", describes the rule on Ark-0, and
`doc/signet-blockkeys.md` in the patched tree specifies it; another custom signet gets it with
`-signetblockkeys`, which needs `-signetpqblock`, `-signetslhblock` and `-signetslhdsa128s` as well.

The series also limits how often a node answers repeated requests for a whole block that it has already
sent on the same connection, for blocks at or above the height of this rule (or of M5-W, on a chain that
has only M5-W); a connection with the `download` permission is exempt. And where the rule is on, a node
that first starts on a chain state built by an earlier build rebuilds it from the blocks on disk
(`ark0/JOIN.md`, "Upgrading a node that already follows Ark-0").

Exported with `git format-patch --start-number 126` and checked with
`(cd patches-m5k && sha256sum -b *.patch) > SHA256SUMS-m5k`. In the subject of each patch, `[PATCH n/m]`
ends at the last number of the export it came from: 168 for 0126 to 0168, while 0169 to 0172 were each
exported on their own and end at their own number.

## Upstream security fixes (`patches-backports/`)

Five patches, 0173 to 0177, applied right after `patches-m5k/` (`apply.sh` refuses to apply them after
any other set). They are five commits of Bitcoin Core's 31.x branch, picked unchanged: each keeps its
author and message and ends with a line that names the commit it was picked from. They fix four
published vulnerabilities, which upstream fixed in 31.2 and 31.3, and change no consensus rule. The base
is still v31.1.

| Patch | Subject | CVE | Commit on the 31.x branch | Upstream release |
|---|---|---|---|---|
| 0173 | sock: align exception monitoring between poll() and select() backends | CVE-2026-117350 | `9918ecdc0677057abcdc8dc3481f3ac7a21cc70f` | 31.2 |
| 0174 | net: enforce timeout interval for paused send peers | CVE-2026-117349 | `18f8c1695ef555240bbf9697b26aea8f8351157f` | 31.2 |
| 0175 | flatfile: store position as a 64 bits integer | CVE-2026-117346 | `d47e0d7e24b996ad685164e9ee9079fd6aef4bf7` | 31.2 |
| 0176 | flatfile: use 64-bit file positioning syscalls in Windows | CVE-2026-117346 | `307fbeeaf44487742eb12697e3812965ed4bd8b6` | 31.2 |
| 0177 | net_processing: process unique tx INVs only | CVE-2026-117348 | `eeb3e249ebd0e72c8365995525ef1328572b5dd7` | 31.3 |

0173 changes only the `select()` path of `Sock::WaitMany`. Builds for Linux use `poll()` and do not
compile that path; builds for Windows and macOS, like those of the witness program, do. Exported with
`git format-patch --start-number 173` and checked with
`(cd patches-backports && sha256sum -b *.patch) > SHA256SUMS-backports`.

## Witness program (`witness/`)

Ark0Witness is a small program for Windows 10 and 11, macOS 14 and later and 64-bit Linux that runs the
build of the node above for its system and shows, on a page served on 127.0.0.1 only, what that node
reports: how far it has synced, whether it is on Ark-0, block 30000 and the two tripwires of M3, and whether
elliptic curve signatures in leaves of version `0xe0` are still accepted; from release 0.4.0 on also block
55000 and the three lattice tripwires of M4-T, and, once the next block is under M4-T, whether ML-DSA-44
signatures in leaves of version `0xe2` are still accepted. It can also have the node judge a raw transaction
with `testmempoolaccept`; the transaction is never broadcast. The release `ark0-witness-0.5.0` runs the
build with all thirteen patch sets, which checks M5-W and M5-K from height 73000, and its page says when
that node goes through the whole chain once from the start, as it does the first time it runs on a data
folder that an older version used and while it first syncs an empty one. The release `ark0-witness-0.4.0`
runs the build with the first ten patch sets, which checks M4-T and M4-B from height 55000. The M4-R build
of `ark0-witness-0.3.0` follows Ark-0 past heights 51000 and 55000 but checks neither M4-T nor M4-B from
55000. Both stop at the first block signed by a new key under M5-K. The M3 build of `ark0-witness-0.2.0` and
earlier stops at the first block with a rescue spend. Releases 0.2.0 to 0.5.0 each have a zip for Windows, a
zip for macOS and a tarball each for Linux on x86_64 and on aarch64, their `SHA256SUMS` and the signature of
that file by the release key. None of the programs is code-signed, and the macOS ones are not notarized.
`witness/README.md` says what it does and does not do, how it is built (Go and its standard library only,
reproducibly) and how it is tested.