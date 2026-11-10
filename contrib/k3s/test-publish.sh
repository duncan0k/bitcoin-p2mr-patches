#!/usr/bin/env bash
#
# Publication checks using only bash, coreutils and git. No cluster, build,
# container runtime or Python is used. Run with: bash contrib/k3s/test-publish.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build-support.sh
. "$HERE/build-support.sh"

scratch="$(mktemp -d)"
scratch="$(realpath -m -- "$scratch")"
trap 'rm -rf -- "$scratch"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
# cmp belongs to diffutils; hashes keep this test within coreutils.
same_file() {
    local left right
    left="$(sha256sum < "$1")" || return 1
    right="$(sha256sum < "$2")" || return 1
    [ "$left" = "$right" ]
}

# A refusal must be a failure, not a successful command with a warning.
refuses() {
    local rc=0
    "$@" > "$scratch/refusal.log" 2>&1 || rc=$?
    [ "$rc" != 0 ] || fail "accepted: $*"
}

unset CCACHE_DIR
for root in /work /work/m5pre /work/trials/m5pre /work/M5_pre-1.0; do
    validate_publish_root "$root" || fail "valid root: $root"
done
for root in "" / /tmp/m5pre work/m5pre /work-other/m5pre /work/../m5pre \
            /work/m5pre/.. /work/m5pre/./out /work//m5pre /work/m5pre/ \
            "/work/with space" '/work/a&b' '/work/a|b' '/work/a"b' '/work/a\b'; do
    refuses validate_publish_root "$root"
done
for name in src ccache test-cache test-tmp patches out logs archive archives runs img imgctx; do
    refuses validate_publish_root "/work/$name"
    refuses validate_publish_root "/work/$name/m5pre"
done
CCACHE_DIR=/work/private/cache refuses validate_publish_root /work/private/cache/publish
ok "publish root validation, reserved directories and custom cache"

# Check both derived layouts and the old explicit context override. Subshells
# prevent one call's resolved CONTEXT_ROOT from becoming the next call's input.
(
    unset PUBLISH_ROOT CONTEXT_ROOT
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/imgctx ] && [ "$IMG_SUBPATH" = img ] && [ "$POD_PREFIX" = kaniko ] \
        || fail "default context layout"
)
(
    PUBLISH_ROOT=/work/trials/m5pre
    unset CONTEXT_ROOT
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/trials/m5pre/imgctx ] && [ "$IMG_SUBPATH" = trials/m5pre/img ] \
        || fail "private context layout"
    [[ "$POD_PREFIX" = kaniko-???????????? ]] || fail "private pod name"
)
(
    PUBLISH_ROOT=/work/m5pre CONTEXT_ROOT=m3-imgctx
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/m3-imgctx ] && [ "$IMG_SUBPATH" = m3-imgctx/img ] \
        && [ "$POD_PREFIX" = kaniko-m3-imgctx ] || fail "explicit context layout"
)
(
    PUBLISH_ROOT=/work/m5pre CONTEXT_ROOT=imgctx
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/imgctx ] && [ "$IMG_SUBPATH" = img ] \
        && [ "$POD_PREFIX" = kaniko ] || fail "explicit default context"
)
(
    PUBLISH_ROOT=/work/m5pre CONTEXT_ROOT=../imgctx
    refuses resolve_publish_context
)
ok "default, nested and explicit context layouts"

seed_target() {
    local root="$1"
    mkdir -p "$root/out/bin" "$root/imgctx/node/bin"
    printf 'old daemon\n' > "$root/out/bin/bitcoind"
    printf 'old context daemon\n' > "$root/imgctx/node/bin/bitcoind"
    printf 'obsolete\n' > "$root/out/bin/obsolete"
    printf 'obsolete\n' > "$root/imgctx/node/bin/obsolete"
    printf 'result              : pass\nold provenance\n' > "$root/out/bin/PROVENANCE.txt"
    cp "$root/out/bin/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt"
}

# Fixture directories are flat; glob order gives stable hashes without find or
# sort. These are the three default destinations named in the task.
default_hashes() {
    sha256sum "$default/out/bin/"* "$default/imgctx/node/bin/"* "$default/imgctx/node/PROVENANCE.txt"
}

default="$scratch/default"
root="$scratch/m5pre"
stage="$scratch/run/bin"
prov="$scratch/provenance.txt"
seed_target "$default"
seed_target "$root"
mkdir -p "$stage"
printf 'FROM fixture\nCOPY bin/ /usr/local/bin/\n' > "$default/imgctx/node/Dockerfile.node"
for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
    printf 'new %s\n' "$b" > "$stage/$b"
    chmod 755 "$stage/$b"
done
# Reusing a run id must not copy an earlier marker before the new binaries.
printf 'old staged provenance\n' > "$stage/PROVENANCE.txt"
printf 'result              : pass\nseries verified     : yes\npublish root        : /work/m5pre\n' > "$prov"
before="$(default_hashes)"

# Observe the real copies and final renames. Every binary and Dockerfile copy
# must see both old markers removed; each marker rename must see complete data.
(
    cp() {
        [ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
            || fail "provenance survived until a copy"
        command cp "$@"
    }
    mv() {
        local b
        for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
            same_file "$stage/$b" "$root/out/bin/$b" || fail "out/bin differs before provenance"
        done
        for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet; do
            same_file "$stage/$b" "$root/imgctx/node/bin/$b" || fail "node/bin differs before provenance"
        done
        [ ! -e "$root/out/bin/obsolete" ] && [ ! -e "$root/imgctx/node/bin/obsolete" ] \
            || fail "old binaries survived"
        [ ! -e "$root/imgctx/node/bin/signet-slh-sign" ] || fail "signer in node image"
        same_file "$default/imgctx/node/Dockerfile.node" "$root/imgctx/node/Dockerfile.node" \
            || fail "private Dockerfile differs"
        command mv "$@"
    }
    publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node"
)
for file in "$stage/PROVENANCE.txt" "$root/out/bin/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt"; do
    same_file "$prov" "$file" || fail "published provenance differs"
done
[ "$before" = "$(default_hashes)" ] || fail "default destinations changed"
ok "complete publication, marker order, binary selection and default hashes"

# Stop after the first binary copy, while both destinations still lack their
# markers. A separate bash gives SIGTERM its own PID, including on older bash.
seed_target "$root"
rc=0
"$BASH" -c '
    set -euo pipefail
    . "$1"
    root="$2"
    trap "exit 143" TERM
    cp() {
        [ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || exit 1
        command cp "$@" || return 1
        kill -TERM "$$"
    }
    publish_binaries "$root" "$3" "$4" "$5"
' bash "$HERE/build-support.sh" "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" \
    > "$scratch/interruption.log" 2>&1 || rc=$?
[ "$rc" = 143 ] || fail "publication was not interrupted (exit $rc)"
[ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
    || fail "interruption left accepted provenance"
[ "$before" = "$(default_hashes)" ] || fail "interrupted publication changed the default"
ok "interrupted publication leaves both markers absent"

# An ordinary failed copy is also fatal, including a call used as a condition.
seed_target "$root"
(
    cp() { return 7; }
    refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node"
)
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "failed copy left context provenance"
ok "failed copy cannot publish provenance"

# Even a partially written marker that says pass must stay under its temporary
# name. Only a complete marker is renamed to the path build-image.sh accepts.
seed_target "$root"
(
    install() {
        local dest
        for dest; do :; done
        if [ "$dest" = "$root/imgctx/node/.PROVENANCE.txt.tmp" ]; then
            printf 'result              : pass\n' > "$dest"
            return 7
        fi
        command install "$@"
    }
    refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node"
)
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "partial marker was accepted"
ok "a partial provenance install cannot expose a passing context"

ln -s "$default" "$scratch/alias"
refuses publish_binaries "$scratch/alias" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node"
mkdir -p "$scratch/linked/imgctx/node"
ln -s "$default/imgctx/node/bin" "$scratch/linked/imgctx/node/bin"
refuses publish_binaries "$scratch/linked" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node"
[ "$before" = "$(default_hashes)" ] || fail "symlink changed a default destination"
ok "symlink aliases cannot redirect publication"

publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node"
same_file "$prov" "$default/imgctx/node/PROVENANCE.txt" || fail "default publication"
ok "default context reuses its seeded Dockerfile"

# stage-miner.sh sends these same functions to the helper pod. Its HEAD check
# precedes context deletion, so even a refusal preserves an existing context.
# Replace only the transport; execute the same remote command as stage-miner.sh.
in_shell() { "$@"; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
src="$scratch/src"
bin="$scratch/built"
ctx="$scratch/miner"
mkdir -p "$src" "$bin" "$ctx"
git -C "$src" init -q
git -C "$src" -c user.name='Build test' -c user.email='build-test@example.invalid' \
    commit --allow-empty -qm first
first="$(git -C "$src" rev-parse HEAD)"
printf 'publish root        : /work/m5pre\nhead                : %s\n' "$first" > "$bin/PROVENANCE.txt"
require_built_tree_head "$src" "$bin/PROVENANCE.txt" || fail "matching loose ref"
git -C "$src" pack-refs --all
require_built_tree_head "$src" "$bin/PROVENANCE.txt" || fail "matching packed ref"
git -C "$src" checkout -q --detach
require_built_tree_head "$src" "$bin/PROVENANCE.txt" || fail "matching detached HEAD"
git -C "$src" -c user.name='Build test' -c user.email='build-test@example.invalid' \
    commit --allow-empty -qm second
printf 'staged context\n' > "$ctx/sentinel"
refuses collect_miner_files "$src" "$bin" "$ctx" "$scratch"
[ "$(cat "$ctx/sentinel")" = "staged context" ] || fail "HEAD mismatch touched the context"
[[ "$(cat "$scratch/refusal.log")" = *"differs from the binaries"* ]] || fail "wrong mismatch reason"
printf 'result              : pass\n' > "$bin/PROVENANCE.txt"
refuses collect_miner_files "$src" "$bin" "$ctx" "$scratch"
rm "$bin/PROVENANCE.txt"
refuses collect_miner_files "$src" "$bin" "$ctx" "$scratch"
ok "miner refuses a different HEAD or missing identity before staging"

# Exercise the actual bootstrap from build.yaml. Only its mount and interpreter
# paths are substituted for this machine; the checks run exactly as in the pod.
bootstrap=""
in_bootstrap=0
while IFS= read -r line; do
    if [ "$line" = "            - |" ]; then in_bootstrap=1; continue; fi
    if [ "$in_bootstrap" = 1 ]; then
        [ "$line" != "          env:" ] || break
        [[ "$line" = "              "* ]] || fail "unexpected bootstrap indentation"
        bootstrap+="${line#              }"$'\n'
    fi
done < "$HERE/build.yaml"
[ -n "$bootstrap" ] || fail "no bootstrap in build.yaml"
mounted="$scratch/mounted"
mkdir -p "$mounted" "$scratch/private"
bootstrap="${bootstrap//\/opt\/scripts/"$mounted"}"
bootstrap="${bootstrap/'exec /bin/bash'/'exec "$BASH"'}"
export STARTED="$scratch/started" MOUNTED="$mounted" TMPDIR="$scratch/private"
cat > "$mounted/build.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/build-support.sh"
printf '%s\n' "$marker" > "$STARTED"
SCRIPT
printf 'marker=verified\n' > "$mounted/build-support.sh"
cp "$mounted/build.sh" "$scratch/build.sh"
cp "$mounted/build-support.sh" "$scratch/build-support.sh"
export BUILD_SH_SHA256 BUILD_SUPPORT_SHA256
BUILD_SH_SHA256="$(sha256sum < "$mounted/build.sh")"
BUILD_SH_SHA256="${BUILD_SH_SHA256%% *}"
BUILD_SUPPORT_SHA256="$(sha256sum < "$mounted/build-support.sh")"
BUILD_SUPPORT_SHA256="${BUILD_SUPPORT_SHA256%% *}"
"$BASH" -c "$bootstrap" > "$scratch/bootstrap.log" 2>&1
[ "$(cat "$STARTED")" = verified ] || fail "matching scripts did not start"
rm "$STARTED"
printf '\n# another uploaded build\n' >> "$mounted/build.sh"
refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "mismatched build started"
cp "$scratch/build.sh" "$mounted/build.sh"
printf 'marker=replaced\n' > "$mounted/build-support.sh"
refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "mismatched helper started"
rm "$mounted/build-support.sh"
refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "missing helper started"
cp "$scratch/build-support.sh" "$mounted/build-support.sh"
BUILD_SH_SHA256="" refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "missing expected hash started"
ok "pod bootstrap rejects replaced scripts, missing scripts and missing hashes"

# Replacing the mount after verification must not change the helper the build
# sources: build.sh and its helper both run from the verified private copy.
cat > "$mounted/build.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
printf 'marker=replaced\n' > "$MOUNTED/build-support.sh"
. "$(cd "$(dirname "$0")" && pwd)/build-support.sh"
printf '%s\n' "$marker" > "$STARTED"
SCRIPT
BUILD_SH_SHA256="$(sha256sum < "$mounted/build.sh")"
BUILD_SH_SHA256="${BUILD_SH_SHA256%% *}"
"$BASH" -c "$bootstrap" > "$scratch/bootstrap.log" 2>&1
[ "$(cat "$STARTED")" = verified ] || fail "build read a helper replaced after verification"
ok "pod executes the verified snapshot after a ConfigMap change"
