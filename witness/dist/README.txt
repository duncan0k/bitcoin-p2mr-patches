Ark0Witness {version} for Windows

Watch Ark-0 and its M3 and M4-T tripwires with a node of your own. Ark-0 is a test network
for trying things out; it may be reset at any time.

This version's node also checks the rules that apply from height 73000, milestones M5-W and
M5-K, described in ark0/NETWORK.md in the repository below. Under M5-K the keys that sign
blocks can change. If the first change lands at height 80000 as planned, the nodes in
versions 0.4.0 and 0.3.0 will stop at the block before it, and their page will keep saying
that the node is syncing. Start this version instead and its node will carry on by itself,
with nothing else for you to do. The node in 0.2.0 and earlier stopped at block 52804, just
before the first block with a rescue spend.

1. Unzip the whole download into a folder on the computer's own drive (right-click,
   Extract All), then double-click Ark0Witness.exe in that folder. From a FAT32 or exFAT
   drive, such as many USB sticks, the node does not start: the window says the node has
   stopped, with a Windows error such as "The parameter is incorrect."
2. Windows may say "Windows protected your PC", because the program is not code-signed:
   click "More info", then "Run anyway". With Smart App Control on, Windows may block the
   program outright; then run the Linux build in WSL instead, following ark0/JOIN.md in
   the repository below.
3. A console window opens and your browser shows the status page. Keep the window open:
   closing it stops the node.

The first time you start this version, it takes longer: the node goes through the whole
chain once more from the start, using the blocks it already has. The page shows this while
the check runs; in our tests it took between 20 seconds and 2 minutes. Keep the console
window open until the check is done; if you close it sooner, the check will start over next
time. With an empty data folder, the first sync does the same check as it goes. Close any
older version of the witness before you start this one: they share the data folder.

The page shows how far your node has synced, whether it is on Ark-0, block 30000 where M3
applies and the two tripwires, and block 55000 where M4-T applies and its three lattice
tripwires. It can also have your node judge a raw transaction you paste in; the
transaction is never broadcast. All times are UTC.

To remove everything: close the console window, wait a few seconds, then delete this folder
and the folder %LOCALAPPDATA%\Ark0Witness, where the node keeps its data.

Files
  Ark0Witness.exe           the witness program: witness/ in
                            https://github.com/duncan0k/bitcoin-p2mr-patches
  bitcoind.exe              the Ark-0 node, milestones M5-W and M5-K: Bitcoin Core v31.1 with
                            the patch sets of that repository (tag ark0-node-m5), for
                            64-bit Windows 10 and 11
  COPYING.txt               Bitcoin Core's license (MIT)
  LICENSE-mldsa-native.txt  license of the ML-DSA-44 verifier in bitcoind.exe
                            (Apache-2.0 OR ISC OR MIT)
  LICENSE-slhdsa-c.txt      license of the SLH-DSA-SHA2-128s verifier in bitcoind.exe
                            (Apache-2.0 OR ISC OR MIT, used under MIT)
  LICENSE-rust.txt          the Rust code in bitcoind.exe: the rescue verifier and the
                            crates it compiles, with their licenses
  COPYRIGHT-rust-library.html
                            the notices of the Rust standard library, as Rust
                            1.97.0 ships them
  LICENSE-Ark0Witness.txt   the witness program's license (MIT)

SHA-256
  {witness_sha256}  Ark0Witness.exe
  {bitcoind_sha256}  bitcoind.exe
