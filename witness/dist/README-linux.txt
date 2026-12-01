Ark0Witness {version} for Linux ({arch})

Watch Ark-0 and its M3 and M4-T tripwires with a node of your own. Ark-0 is a test network
for trying things out; it may be reset at any time.

This version's node also checks the rules that apply from height 73000, milestones M5-W and
M5-K, described in ark0/NETWORK.md in the repository below. Under M5-K the keys that sign
blocks can change. If the first change lands at height 80000 as planned, the nodes in
versions 0.4.0 and 0.3.0 will stop at the block before it, and their page will keep saying
that the node is syncing. Start this version instead and its node will carry on by itself,
with nothing else for you to do. The node in 0.2.0 and earlier stopped at block 52804, just
before the first block with a rescue spend.

For 64-bit Linux with glibc 2.35 or later, such as Ubuntu 22.04, Debian 12 and Raspberry Pi
OS (bookworm) or later releases. The x86_64 download is for Intel and AMD processors, the
aarch64 download for 64-bit ARM, such as a Raspberry Pi with the 64-bit system.

1. Unpack the download and start the program in a terminal:
     tar -xzf ark0-witness-{version}-linux-{arch}.tar.gz
     cd ark0-witness-{version}-linux-{arch}
     ./ark0-witness
2. On a desktop, your browser shows the status page. Otherwise, open the address the program
   prints in a browser on the same computer. If it stops instead and prints a chmod command
   for your folders, run that command, then start the program again. Keep the terminal
   open: closing it, or pressing Ctrl+C, stops the node.

The first time you start this version, it takes longer: the node goes through the whole
chain once more from the start, using the blocks it already has. The page shows this while
the check runs; in our tests it took between 20 seconds and 2 minutes. Keep the program
running until the check is done; if you stop it sooner, the check will start over next time.
With an empty data folder, the first sync does the same check as it goes. Close any older
version of the witness before you start this one: they share the data folder.

The page shows how far your node has synced, whether it is on Ark-0, block 30000 where M3
applies and the two tripwires, and block 55000 where M4-T applies and its three lattice
tripwires. It can also have your node judge a raw transaction you paste in; the
transaction is never broadcast. All times are UTC.

The page answers on this computer only. To see it from another computer, forward the same
port number over SSH. For example, if the program printed http://127.0.0.1:41234/..., run
     ssh -L 41234:127.0.0.1:41234 you@this-computer
on the other computer and open the printed address there, unchanged. To keep the witness
running after you log out, start it inside tmux or screen.

To remove everything: stop the program, wait up to a minute until it has exited, then delete
this folder and the folder ~/.local/share/Ark0Witness, where the node keeps its data
($XDG_DATA_HOME/Ark0Witness instead, if you set XDG_DATA_HOME).

Files
  ark0-witness              the witness program: witness/ in
                            https://github.com/duncan0k/bitcoin-p2mr-patches
  bitcoind                  the Ark-0 node, milestones M5-W and M5-K: Bitcoin Core v31.1 with
                            the patch sets of that repository (tag ark0-node-m5), for
                            64-bit Linux ({arch})
  COPYING.txt               Bitcoin Core's license (MIT)
  LICENSE-mldsa-native.txt  license of the ML-DSA-44 verifier in bitcoind
                            (Apache-2.0 OR ISC OR MIT)
  LICENSE-slhdsa-c.txt      license of the SLH-DSA-SHA2-128s verifier in bitcoind
                            (Apache-2.0 OR ISC OR MIT, used under MIT)
  LICENSE-rust.txt          the Rust code in bitcoind: the rescue verifier and the
                            crates it compiles, with their licenses
  COPYRIGHT-rust-library.html
                            the notices of the Rust standard library, as Rust
                            1.97.0 ships them
  LICENSE-Ark0Witness.txt   the witness program's license (MIT)

SHA-256
  {witness_sha256}  ark0-witness
  {bitcoind_sha256}  bitcoind
