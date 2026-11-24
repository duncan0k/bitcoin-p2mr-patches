#!/usr/bin/env bash
#
# Create the namespace, the work volume and the helper pod, then copy the patch
# series and the two Dockerfiles onto the volume.
#
#   KUBECTL="sudo -n k3s kubectl" ./seed.sh
#
# Seed before building. Patch directories are always replaced under the build
# lock, without a flag. Identical Dockerfiles are untouched; replacing one that
# differs requires --replace-node-dockerfile. One helper holds the build lock
# and then the root's exclusive lock through every volume write.
set -euo pipefail
# shellcheck source=common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_host_work || die "invalid WORK"
printf 'publish root: /work\n'
REPLACE_DOCKERFILES=0
case "$#" in
    0) ;;
    1)
        [ "$1" = --replace-node-dockerfile ] || die "usage: $0 [--replace-node-dockerfile]"
        REPLACE_DOCKERFILES=1
        ;;
    *) die "usage: $0 [--replace-node-dockerfile]" ;;
esac

# Build a complete local snapshot before starting the lock-holding helper.
upload=""
trap '[ -z "$upload" ] || rm -rf -- "$upload"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
seed_from_host() {
mkdir -p "$upload/patches/master" "$upload/imgctx/builder" "$upload/imgctx/node"
cp -a "$REPO_ROOT/patches/." "$upload/patches/master/"
cp "$REPO_ROOT/SHA256SUMS" "$upload/patches/master/"
for set_name in m05 spacing m1 m2 m2a m2b m3 m4 m4r m4t m4b m5w m5k backports; do
    if [ -d "$REPO_ROOT/patches-$set_name" ]; then
        log "preparing patch set $set_name"
        mkdir -p "$upload/patches/$set_name"
        cp -a "$REPO_ROOT/patches-$set_name/." "$upload/patches/$set_name/"
        cp "$REPO_ROOT/SHA256SUMS-$set_name" "$upload/patches/$set_name/"
    else
        log "patches-$set_name/ is absent on this branch, skipping it"
    fi
done
cp "$HERE/Dockerfile.builder" "$upload/imgctx/builder/"
cp "$HERE/Dockerfile.node" "$upload/imgctx/node/"
tar -C "$upload" -cf "$upload/seed.tar" patches imgctx
archive_sha256="$(sha256sum < "$upload/seed.tar")"
archive_sha256="${archive_sha256%% *}"

ensure_workspace
log "seeding under the build lock and the exclusive root lock"
seed_workspace_on_volume "$REPLACE_DOCKERFILES" "$archive_sha256" < "$upload/seed.tar"
log "seeded"
}

upload="$(mktemp -d)"
run_host_command seed_from_host
