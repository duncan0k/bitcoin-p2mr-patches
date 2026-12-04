# The web wallet's keys (derivation versions 1 and 2)

The operator's web wallet, <https://wallet.ark0.si>, keeps one 32-byte seed in
the browser's local storage and makes every key it uses from that seed. This
file says how, so that anyone can recompute a wallet's keys and addresses from
its backup code with code of their own. The wallet has two derivations.
Version 1 gives a seed one key of each kind for spending and four addresses.
Version 2 gives every address keys of its own, under one of three templates,
and since 2026-12-04 the web wallet hands out addresses of version 2 for
receiving, as "Which addresses the page uses" says. The same seed, and so the
same backup code, opens both. `web-wallet-vectors.json` has test vectors for
version 1, `web-wallet-slh-vectors.json` has those for its SLH-DSA-SHA2-128s
key and the SLH1 address, and `web-wallet-v2-vectors.json` has those for
version 2. Each value was computed twice, by the wallet's own
code and by a separate Python implementation, and the two agree, apart from
the signatures made with fresh randomness: each of those was made by one
implementation and verified by the other. The last section lists the limits
of the two derivations and says which version each applies to.

None of this is a consensus rule. Both derivations are fixed: another label
would give other keys from the same seed, and another login text another seed
from the same account. The SLH-DSA-SHA2-128s key, added for M4-S, has a label
of its own and changes no other key or address of a seed. Version 2 has
labels of its own, none of them a label of version 1 or of the login, and
changes no key or address of version 1.

## Where the seed comes from

- **Create a wallet:** 32 bytes from the browser's cryptographic random
  source (`crypto.getRandomValues`).
- **Restore:** a backup code (below), and nothing else. The wallet does not
  import a private key, a mnemonic or another wallet's file, so every key it
  holds comes from a seed through HMAC-SHA256.
- **Log in with your wallet, until 2026-10-14:** an Ethereum-style account in
  a wallet app signed a fixed text with `personal_sign` (EIP-191). The page
  asked for the signature twice and went on only if both recovered to the
  account and gave the same `r || s` below. The seed is HMAC-SHA256 keyed with
  the ASCII text `ark0-wallet v2 login` over the 64 bytes `r || s`, each 32
  bytes big-endian, with `s` replaced by `n - s` when it is above `n / 2`,
  where `n` is the order of secp256k1. The text is in the vectors file. An
  earlier text, version 1, names the wallet's previous web address; its seed
  is made the same way with the key `ark0-wallet v1 login`. The page no longer
  offers this (see limit 3); a wallet opened this way still opens in a browser
  that keeps it.

## The backup code

`ark0w1-`, the seed in lowercase hex, `-`, and the first four bytes of
SHA-256 of the seed in lowercase hex. On input, spaces, line breaks and
letter case are ignored. The checksum catches typing mistakes and nothing
else.

## The keys of version 1

Below, `HMAC(k, m)` is HMAC-SHA256 keyed with the ASCII text `k` over `m`,
and `||` joins byte strings.

- **Schnorr (BIP-340):** the secret key is
  `HMAC("ark0-wallet v1 schnorr", seed || c)` for the first one-byte counter
  `c`, counting from 0, at which this HMAC, read as a big-endian number, lies
  in `1..n-1`. Counter 0 fails with a probability of about 2^-128. The
  addresses use its x-only public key.
- **ML-DSA-44 (FIPS 204):** `xi = HMAC("ark0-wallet v1 mldsa44", seed)`, and
  the key pair is `ML-DSA.KeyGen_internal(xi)` (Algorithm 6).
- **SLH-DSA-SHA2-128s (FIPS 205):** `SK.seed`, `SK.prf` and `PK.seed`, 16
  bytes each and in that order, are the first 48 bytes of
  `HMAC("ark0-wallet v1 slhdsa128s", seed || c)` for the one-byte counter
  `c` = 0, followed by the same for `c` = 1. The key pair is
  `slh_keygen_internal(SK.seed, SK.prf, PK.seed)` (Algorithm 18), and its
  public key is `PK.seed || PK.root`, 32 bytes. The wallet signs with pure
  SLH-DSA, `slh_sign` (Algorithm 22), with the context string
  `P2MR/SLHDSA128S/EXP0` and fresh randomness each time.
- **Declaration keys:** key `i`, for `i` from 0 to 255, is
  `ML-DSA.KeyGen_internal(HMAC("ark0-wallet v1 declaration", seed || i))`,
  with `i` as one byte. They sign the migration-readiness declaration on the
  wallet's site and never sign a transaction.

## The addresses of version 1

All four are P2MR outputs (witness version 2, bech32m, `tb1z...` on Ark-0)
whose witness program is the root of a tree of exactly two leaves at depth
one: `TapBranch` of the two `TapLeaf` hashes, as in BIP-341, with no key path
and no tweak.

- **Schnorr address:** leaf version `0xc0`, the leaves
  `<x-only key> OP_CHECKSIG` and `OP_RETURN` (`6a`).
- **ML-DSA-44 address:** leaf version `0xc0`, the leaves S1,
  `4d0802 <520 bytes> 4d0802 <520 bytes> 4d1001 <272 bytes> f0` (the
  1312-byte public key in three `OP_PUSHDATA2` pushes, then
  `OP_CHECKMLDSA44`, byte `0xf0`), and `OP_RETURN`. The wallet shows it once
  the chain is six blocks past height 8600 (M1).
- **Mixed address:** template S3 of `doc/p2mr-tripwire.md` in the patched
  tree: leaf version `0xe0`, the leaves `<x-only key> OP_CHECKSIG` and S1. The
  wallet shows it once the chain is six blocks past height 30000 (M3).
- **SLH1 address:** leaf version `0xc0`, the leaves SLH1,
  `20 <32-byte public key> f1` (the public key in one push, then
  `OP_CHECKSLHDSA128S`, byte `0xf1`), and `OP_RETURN`. The wallet shows it
  once the chain is six blocks past height 32000 (M4-S).

`NETWORK.md`, "Rule change at height 8600 (M1)", says why the Schnorr,
ML-DSA-44 and SLH1 trees have an `OP_RETURN` leaf: a single leaf would sit at
depth zero and be spent without being executed.

## The keys of version 2

Version 2 makes no key from the seed directly. The seed and the network give
two roots, with `HMAC` and `||` as in version 1:

- `ec_root = HMAC("ark0-wallet v2 ec root", seed || net)`
- `pq_root = HMAC("ark0-wallet v2 pq root", seed || net)`

`net`, the network id, is SHA-256 of the network's signet challenge script,
and SHA-256 of the ASCII text `regtest` on regtest. On Ark-0 it is
`afd1fcbb77d445f14e06eb1a7dff52807c71d7765c311e6181e698734337b38e`, the
SHA-256 of the challenge in `NETWORK.md`, "Parameters". The same seed gives
other roots, and so other keys and addresses, on regtest and on a signet with
another challenge. Elliptic curve keys come from `ec_root` only, post-quantum
keys from `pq_root` only.

Every key below the roots belongs to one address: one template `t`
(`c0-pq2`, `e2-pq2` or `e4-hybrid3`, below), one chain `c` (0 for receiving,
1 for change) and one index `i`, an integer from 0 to 2^31 - 1. The label of
a key also names its algorithm `a`: `L(a, t, c, i)` is the ASCII text
`ark0-wallet v2 <a> <t> <c>/<i>`, with `a` one of `schnorr`, `mldsa44` and
`slhdsa128s`, and `c` and `i` in decimal without leading zeros, for example
`ark0-wallet v2 mldsa44 c0-pq2 0/5`. The wallet refuses any other algorithm,
chain or index. It also refuses a template name unless it is 3 to 16
characters long and uses only `a` to `z`, `0` to `9` and `-`. Below, `00` and
`01` are single bytes.

- **Schnorr (BIP-340):** `s = HMAC(L("schnorr", t, c, i), ec_root || 00)`,
  and the secret key is `d = HMAC("ark0-wallet v2 schnorr key", s || j)` for
  the first one-byte counter `j`, counting from 0, at which `d`, read as a
  big-endian number, lies in `1..n-1`. Counter 0 fails with a probability of
  about 2^-128. `j` goes up to 255; if every value fails, the derivation
  fails at that template, chain and index. The address uses the x-only
  public key of `d`.
- **ML-DSA-44 (FIPS 204):**
  `xi = HMAC(L("mldsa44", t, c, i), pq_root || 00)`, and the key pair is
  `ML-DSA.KeyGen_internal(xi)` (Algorithm 6).
- **SLH-DSA-SHA2-128s (FIPS 205):** of the 64 bytes
  `HMAC(L("slhdsa128s", t, c, i), pq_root || 00)` followed by
  `HMAC(L("slhdsa128s", t, c, i), pq_root || 01)`, the first 48 are
  `SK.seed`, `SK.prf` and `PK.seed`, 16 bytes each and in that order. The key
  pair is `slh_keygen_internal(SK.seed, SK.prf, PK.seed)` (Algorithm 18), and
  its public key is `PK.seed || PK.root`, 32 bytes.

An address has one key of each algorithm its template uses, all under its
chain and index: a `c0-pq2` or `e2-pq2` address has an ML-DSA-44 key and an
SLH-DSA-SHA2-128s key, and an `e4-hybrid3` address has those two and a
Schnorr key.
Every key is made from a secret root, so there is no extended public key:
deriving an address takes the seed, or the roots its keys come from
(`pq_root` for `c0-pq2` and `e2-pq2`, both roots for `e4-hybrid3`).

`s` belongs to one address. The Schnorr key fits statement 0x01 of the rescue
proofs (`NETWORK.md`, "Rule change at height 51000 (M4-R)"):
`y = HMAC-SHA256(K, x || suffix)` holds with `x = s`, `K` the text
`ark0-wallet v2 schnorr key`, the counter `j` as the suffix and `y = d`. Such
a statement concerns this one address and no post-quantum key. The Schnorr
leaf of `e4-hybrid3` (below), the only leaf of version 2 with a Schnorr key,
has leaf version `0xe4` and so no rescue lane (`NETWORK.md`, "Rule change at
height 73000 (M5-W and M5-K)").

## The addresses of version 2

Every address of version 2 is a P2MR output (witness version 2, bech32m,
`tb1z...` on Ark-0) whose witness program is the root of its template's tree,
with no key path and no tweak; its scriptPubKey is `52 20 <root>`. `TapLeaf`
and `TapBranch` are as in BIP-341; a `TapBranch` hashes its two children in
lexicographic order. Every leaf of an output has the template's leaf version.
The leaves are:

- the Schnorr leaf, `<x-only key> OP_CHECKSIG`: `20 <32-byte key> ac`;
- S1, as in version 1: the 1312-byte ML-DSA-44 public key in three
  `OP_PUSHDATA2` pushes, then `OP_CHECKMLDSA44`, 1322 bytes in all;
- SLH1, as in version 1: `20 <32-byte public key> f1`.

The three templates:

- **c0-pq2:** leaf version `0xc0`, the leaves S1 and SLH1 at depth one. The
  root is `TapBranch` of the two leaf hashes, and a leaf's control block is
  `c1` followed by the hash of the other leaf. No rule disables either leaf.
- **e2-pq2:** the same tree with leaf version `0xe2` (M4-T), so a control
  block starts with `e3`. From block 62386 on, ML-DSA-44 checks in leaves of
  version `0xe2` fail for as long as no reorganization undoes block 62385, in
  which L3, the drill output of M4-T, was spent (`NETWORK.md`, "Rule change
  at height 55000 (M4-T and M4-B)"). The wallet spends these outputs through
  the SLH1 leaf only.
- **e4-hybrid3:** leaf version `0xe4` (M5-W), the Schnorr leaf A at depth one
  and S1 (B) and SLH1 (C) at depth two. With `h_X` the `TapLeaf` hash of leaf
  X, the root is `TapBranch(h_A, TapBranch(h_B, h_C))`, and the control blocks
  are `e5 TapBranch(h_B, h_C)` for A, `e5 h_C h_A` for B and `e5 h_B h_A` for
  C. `NETWORK.md`, "Rule change at height 73000 (M5-W and M5-K)", says what
  leaves of version `0xe4` do.

A control block's first byte is the leaf version with its lowest bit set; the
hashes after it lead from the leaf to the root. The address is the bech32m
encoding, with the prefix `tb` on Ark-0, of witness version 2 and the root. No
tree of version 2 has an `OP_RETURN` leaf: each has two or three leaves, so
none sits at depth zero.

## Which addresses the page uses

Receiving addresses of version 2 are on chain 0. When the page sends from
addresses of version 2, it puts any change on chain 1. On each chain of a
template it hands out indices in increasing order.

The page hands out an address of a template only once the node reports
Ark-0's chain six blocks past the height from which the rules of that
template's leaves are in force. By default it hands out new receiving
addresses of `e4-hybrid3` when it may and the node also reports the state
of the tripwires of leaves of version `0xe4` (`NETWORK.md`, "Rule change at
height 73000 (M5-W and M5-K)"). When either node-reported condition for
selecting `e4-hybrid3` is unmet, it hands out those of `c0-pq2` when it may,
and none when it may use neither. It hands out `e2-pq2` addresses only on
request, and only while the `e2-pq2` setting is on; that setting is off by
default, including after a restore. It hands out no address of version 2 to
a wallet it knows was opened by logging in (limit 3), nor to the wallet of
the rescue drill's seed (`rescue-drill/README.md`).

The page still shows addresses of version 1, under the heading
"Old addresses (derivation 1)", but no longer uses them for receiving.

To find the coins at a wallet's addresses of version 2 with code of one's
own, derive each template's addresses on both chains from index 0 and look
them up. After a restore the page itself scans for the wallet's addresses of
version 2, and "Scan more addresses" looks further; these scans include
`e2-pq2` addresses only while the `e2-pq2` setting is on.

## The vectors

`web-wallet-vectors.json` has two seeds and one login. For each it gives the
backup code, the Schnorr secret key and x-only public key, the ML-DSA-44
`xi`, public key and its SHA-256, the `xi` of declaration keys 0 and 255 and
the SHA-256 of key 0's public key, and the Schnorr, ML-DSA-44 and mixed
addresses. The login gives the later login text ("Where the seed comes
from"), a test account (its secret key is SHA-256 of a fixed text), the
account's signature of the text as RFC 6979 makes it, the same signature
with a high `s`, which must give the same seed, and the wallet that both
signatures open.

`web-wallet-slh-vectors.json` has the same two seeds. For each it gives the
SLH-DSA-SHA2-128s key (the two HMACs, the 48 bytes and their three fields,
`PK.root`, and the public and secret keys) and the SLH1 address (the leaf
script, the hashes of both leaves, the Merkle root, the scriptPubKey, the SLH1
leaf's control block and the address). It also gives three signatures of one
32-byte message: one made with fixed randomness, which another implementation
must make again byte for byte, and two made with fresh randomness, one by each
of the two implementations, which can only be verified.

`web-wallet-v2-vectors.json` has the signet challenge and the network id (and
the one for regtest, SHA-256 of the ASCII text `regtest`), the labels, the
keys each template has, and four positions: indices 0 and 1 of chain 0, and
indices 0 and 2^31 - 1 of chain 1. It has the same two seeds. For each it
gives the backup code, `ec_root`, `pq_root` and, in `outputs`, the three
templates at the four positions. Each of these twelve gives the label of
each key and, for the Schnorr key (`e4-hybrid3` only), `s`, the counter, the
secret key and the x-only public key; for the ML-DSA-44 key, `xi` and the
SHA-256 of the public key; for the SLH-DSA-SHA2-128s key, the 48 bytes and
the public key. It then gives the leaves of the tree in order, each with its
leaf version, its script (S1 by its SHA-256 only), its `TapLeaf` hash and its
control block, and the Merkle root, the scriptPubKey and the address. It
also gives signatures of one 32-byte message, each made with fixed
randomness, which another implementation must make again byte for byte:
BIP-340 with a given `aux`, for `e4-hybrid3`; pure ML-DSA-44 in its
deterministic variant, with the context string `P2MR/MLDSA44/EXP0`; and pure
SLH-DSA with a given `opt_rand` and the context string
`P2MR/SLHDSA128S/EXP0`. The last two are given by their SHA-256. `common`
has one entry: a pair of fixed roots and, in `outputs`, the three templates
at the four positions under them, for an implementation that starts below
the roots; `rescue_statement_01` has statement 0x01 of the rescue proofs for
the Schnorr key of the first seed's `e4-hybrid3` address at chain 0, index
0; and `invalid` lists labels and statement keys that every implementation
must refuse, each with the reason.

## Limits

1. **Version 1: one key of each kind, and no new addresses.** A seed gives
   one Schnorr key, one ML-DSA-44 key and one SLH-DSA-SHA2-128s key for
   spending. In version 1 every coin the wallet receives goes to one of the
   same four addresses, so its payments are linked on the chain, and a key
   that is broken or leaked opens every coin under it. Version 2 gives every
   address keys of its own, and since 2026-12-04 the page hands out addresses
   of version 2 for receiving ("Which addresses the page uses").
2. **Version 1: two of the keys are shared between addresses.** The
   ML-DSA-44 key is in the ML-DSA-44 address and in the mixed address; the
   Schnorr key is in the Schnorr address and in the mixed address's Schnorr
   leaf. The SLH-DSA-SHA2-128s key is in the SLH1 address only. A spend
   through a leaf that holds a key shows that key. Until a tripwire output is
   spent, a Schnorr signature alone also spends the mixed address. After
   that, M3 makes elliptic curve signature checks fail only in leaves of
   version `0xe0`, so the same Schnorr key still spends the Schnorr address.
   The mixed address has no keys of its own. In version 2 no key is in more
   than one address.
3. **Both versions: a wallet opened by logging in has no post-quantum
   protection.** Its seed is made from the account's ECDSA signature. Every
   signature the account makes shows its public key, and once the account has
   sent a transaction on any chain, that key is public. Whoever can work out
   the private key from the public key can make the same signature again with
   the same signing method (the page accepted only a signature that came out
   the same twice, as deterministic RFC 6979 signing gives), and with it get
   every key of the wallet, the ML-DSA-44, SLH-DSA-SHA2-128s and declaration
   keys and the keys of version 2 too. Anyone who gets the signature itself,
   for example a site that has the account sign the same text, gets the seed
   too, without breaking any key. The page stopped offering the login on
   2026-10-14. It marks a wallet it knows was opened this way, and hands out
   no address of version 2 to it. When a wallet was restored from a backup
   code, or kept from before the page recorded how it was opened, the page
   cannot tell; on that wallet's ML-DSA-44, mixed and SLH1 address cards it
   says that a wallet first opened by logging in has no post-quantum
   protection.
4. **Version 2: a restore finds what its scan reaches.** After a restore the
   page finds the wallet's coins at addresses of version 2 only where its
   scan reaches ("Which addresses the page uses"); "Scan more addresses"
   looks further. A restored wallet starts with the `e2-pq2` setting off, so
   a wallet that used `e2-pq2` addresses finds them only once the setting is
   on again.
5. **Version 2: two browsers can hand out the same address.** The page keeps
   the list of the addresses it handed out in the browser. Two browsers that
   receive with the same wallet at the same time can hand out the same
   address to different payers.
