#!/usr/bin/env bash
#
# Create the namespace, the work volume and the helper pod, then copy the patch
# series and the two Dockerfiles onto the volume.
#
# Run it on a machine that can reach the cluster, from a checkout of this
# repository. Nothing is left behind outside the cluster.
#
#   KUBECTL="sudo k3s kubectl" ./seed.sh
#
# Re-running is safe and is how an updated patch series is published: the patch
# directories are replaced, the source tree, ccache and logs are untouched.
set -euo pipefail
# shellcheck source=common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

printf 'publish root: /work\n'
REPLACE_NODE_DOCKERFILE=0
case "$#" in
    0) ;;
    1)
        [ "$1" = --replace-node-dockerfile ] || die "usage: $0 [--replace-node-dockerfile]"
        REPLACE_NODE_DOCKERFILE=1
        ;;
    *) die "usage: $0 [--replace-node-dockerfile]" ;;
esac

ensure_workspace

log "clearing the patch directories"
in_shell rm -rf /work/patches/master /work/patches/m05 /work/patches/spacing /work/patches/m1 /work/patches/m2 /work/patches/m2a /work/patches/m2b /work/patches/m3 /work/patches/m4 /work/patches/m4r /work/patches/m4t /work/patches/m4b /work/patches/m5w /work/patches/m5k

log "copying the consensus series (patches/) to /work/patches/master"
push_dir "$REPO_ROOT/patches" /work/patches/master
push_file "$REPO_ROOT/SHA256SUMS" /work/patches/master

if [ -d "$REPO_ROOT/patches-m05" ]; then
    log "copying the M0.5 series (patches-m05/) to /work/patches/m05"
    push_dir "$REPO_ROOT/patches-m05" /work/patches/m05
    push_file "$REPO_ROOT/SHA256SUMS-m05" /work/patches/m05
else
    log "patches-m05/ is absent on this branch, skipping the M0.5 series"
fi

if [ -d "$REPO_ROOT/patches-spacing" ]; then
    log "copying the retarget spacing patch (patches-spacing/) to /work/patches/spacing"
    push_dir "$REPO_ROOT/patches-spacing" /work/patches/spacing
    push_file "$REPO_ROOT/SHA256SUMS-spacing" /work/patches/spacing
else
    log "patches-spacing/ is absent on this branch, skipping it"
fi

if [ -d "$REPO_ROOT/patches-m1" ]; then
    log "copying the M1 series (patches-m1/) to /work/patches/m1"
    push_dir "$REPO_ROOT/patches-m1" /work/patches/m1
    push_file "$REPO_ROOT/SHA256SUMS-m1" /work/patches/m1
else
    log "patches-m1/ is absent on this branch, skipping the M1 series"
fi

# M2: m2 is the series Ark-0 runs (-signetpqblock, and the rule fixed for
# Ark-0), on m1. m2a and m2b are the two candidates it was chosen from: m2a
# (-signetpqblock) on m1, m2b (-signetpqchallenge) on m2a.
for set_name in m2 m2a m2b; do
    if [ -d "$REPO_ROOT/patches-$set_name" ]; then
        log "copying the M2 series (patches-$set_name/) to /work/patches/$set_name"
        push_dir "$REPO_ROOT/patches-$set_name" "/work/patches/$set_name"
        push_file "$REPO_ROOT/SHA256SUMS-$set_name" "/work/patches/$set_name"
    else
        log "patches-$set_name/ is absent on this branch, skipping it"
    fi
done

# M3: leaf version 0xe0 and its tripwire outputs, on m2.
if [ -d "$REPO_ROOT/patches-m3" ]; then
    log "copying the M3 series (patches-m3/) to /work/patches/m3"
    push_dir "$REPO_ROOT/patches-m3" /work/patches/m3
    push_file "$REPO_ROOT/SHA256SUMS-m3" /work/patches/m3
else
    log "patches-m3/ is absent on this branch, skipping the M3 series"
fi

# M4-S: OP_CHECKSLHDSA128S, on m3.
if [ -d "$REPO_ROOT/patches-m4" ]; then
    log "copying the M4-S series (patches-m4/) to /work/patches/m4"
    push_dir "$REPO_ROOT/patches-m4" /work/patches/m4
    push_file "$REPO_ROOT/SHA256SUMS-m4" /work/patches/m4
else
    log "patches-m4/ is absent on this branch, skipping the M4-S series"
fi

# M4-R1: the rescue lane, on m4. Its kill switch (patches-m4r-killswitch/) is
# not part of the series and is not published here.
if [ -d "$REPO_ROOT/patches-m4r" ]; then
    log "copying the M4-R1 series (patches-m4r/) to /work/patches/m4r"
    push_dir "$REPO_ROOT/patches-m4r" /work/patches/m4r
    push_file "$REPO_ROOT/SHA256SUMS-m4r" /work/patches/m4r
else
    log "patches-m4r/ is absent on this branch, skipping the M4-R1 series"
fi

# M4-T: leaf version 0xe2 and its lattice tripwire outputs, on m4r (without its
# kill switch).
if [ -d "$REPO_ROOT/patches-m4t" ]; then
    log "copying the M4-T series (patches-m4t/) to /work/patches/m4t"
    push_dir "$REPO_ROOT/patches-m4t" /work/patches/m4t
    push_file "$REPO_ROOT/SHA256SUMS-m4t" /work/patches/m4t
else
    log "patches-m4t/ is absent on this branch, skipping the M4-T series"
fi

# M4-B: the SLH-DSA block signature, on m4t: its patches are numbered from 0106
# and apply only after the M4-T series. It also builds signet-slh-sign, the
# producer image's signer.
if [ -d "$REPO_ROOT/patches-m4b" ]; then
    log "copying the M4-B series (patches-m4b/) to /work/patches/m4b"
    push_dir "$REPO_ROOT/patches-m4b" /work/patches/m4b
    push_file "$REPO_ROOT/SHA256SUMS-m4b" /work/patches/m4b
else
    log "patches-m4b/ is absent on this branch, skipping the M4-B series"
fi

# Leaf version 0xe4 and its standing tripwire outputs, on m4b: its patches are
# numbered from 0114 and apply only after the M4-B series.
if [ -d "$REPO_ROOT/patches-m5w" ]; then
    log "copying the leaf version 0xe4 series (patches-m5w/) to /work/patches/m5w"
    push_dir "$REPO_ROOT/patches-m5w" /work/patches/m5w
    push_file "$REPO_ROOT/SHA256SUMS-m5w" /work/patches/m5w
else
    log "patches-m5w/ is absent on this branch, skipping the leaf version 0xe4 series"
fi

# M5-K: block key anchoring and delayed key rotation, on m5w: its patches are
# numbered from 0126 and apply only after the leaf version 0xe4 series.
if [ -d "$REPO_ROOT/patches-m5k" ]; then
    log "copying the M5-K series (patches-m5k/) to /work/patches/m5k"
    push_dir "$REPO_ROOT/patches-m5k" /work/patches/m5k
    push_file "$REPO_ROOT/SHA256SUMS-m5k" /work/patches/m5k
else
    log "patches-m5k/ is absent on this branch, skipping the M5-K series"
fi

log "copying the image build contexts"
push_file "$HERE/Dockerfile.builder" /work/imgctx/builder
seed_node_dockerfile_on_volume "$REPLACE_NODE_DOCKERFILE" < "$HERE/Dockerfile.node"
in_shell mkdir -p /work/imgctx/node/bin /work/img

log "verifying the checksums on the volume"
for set_name in master m05 spacing m1 m2 m2a m2b m3 m4 m4r m4t m4b m5w m5k; do
    if in_shell test -d "/work/patches/$set_name"; then
        # sha256sum's own exit status, on its own, with nothing downstream of
        # it. The previous version ended in `| tail -3`, so the pipeline
        # reported tail's success whatever sha256sum had found, and the inner
        # `sh` does not inherit this script's `pipefail` either. A patch that
        # arrived corrupted would have been announced as verified.
        #
        # --quiet prints nothing for a file that matches and the file name for
        # one that does not, so a failure names itself before this stops.
        in_shell sh -c "cd /work/patches/$set_name && sha256sum -c --quiet SHA256SUMS*" \
            || die "checksums do not match in /work/patches/$set_name"
        count="$(in_shell sh -c "ls /work/patches/$set_name/*.patch | wc -l" | tr -d '\r[:space:]')"
        log "  $set_name: $count patches, checksums verified"
    fi
done

log "seeded"
in_shell sh -c 'ls -la /work; echo; du -sh /work/patches/* 2>/dev/null'
