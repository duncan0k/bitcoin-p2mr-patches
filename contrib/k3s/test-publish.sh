#!/usr/bin/env bash
#
# Publication checks using only bash, coreutils and git. No cluster, build,
# container runtime or Python is used. Run with: bash contrib/k3s/test-publish.sh
set -euo pipefail
WORK="${WORK:-/work}"
PUBLISH_ROOT="${PUBLISH_ROOT:-$WORK}"
printf 'publish root: %s\n' "$PUBLISH_ROOT"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build-support.sh
. "$HERE/build-support.sh"

scratch="$(mktemp -d)"
scratch="$(realpath -m -- "$scratch")"
trap 'rm -rf -- "$scratch"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
same_file() {
    local left right
    left="$(sha256sum < "$1")" || return 1
    right="$(sha256sum < "$2")" || return 1
    [ "$left" = "$right" ]
}
refuses() {
    local rc=0
    "$@" > "$scratch/refusal.log" 2>&1 || rc=$?
    [ "$rc" != 0 ] || fail "accepted: $*"
}
# Replace transport only: the commands sent to the helper pod run unchanged.
in_shell() { "$@"; }

WORK=/work
for root in /work /work/pub/a /work/pub/0 /work/pub/m5pre-1 /work/pub/src /work/pub/m3-src; do
    validate_publish_root "$root" || fail "valid root: $root"
done
for root in "" / /tmp/m5pre work/pub/m5pre /work-other/pub/m5pre /work/m5pre \
            /work/src/trial /work/m3-src/trial /work/out /work/pub /work/pub/ \
            /work/pub/-trial /work/pub/M5 /work/pub/m5_pre /work/pub/m5.pre \
            /work/pub/a/b /work/pub/../m5pre /work/pub/m5pre/.. /work/pub/./m5pre \
            /work//pub/m5pre /work/pub/m5pre/ /work/pub/. /work/pub/.. \
            '/work/pub/__CPU__' '/work/pub/a&b' '/work/pub/a|b' '/work/pub/a"b' \
            '/work/pub/a\b' '/work/pub/a$b' '/work/pub/a`b' "/work/pub/with space" \
            $'/work/pub/a\nb'; do
    refuses validate_publish_root "$root"
done
(
    WORK=/work/trial
    validate_publish_root /work/trial
    validate_publish_root /work/trial/pub/m5pre
    refuses validate_publish_root /work
    refuses validate_publish_root /work/pub/m5pre
    refuses validate_publish_root /work/trial/m5pre
)
for work in / /work/ /work/../trial /work/./trial /work//trial /work/__CPU__ relative; do
    WORK="$work" refuses validate_publish_root "$work"
done
ok "only WORK or WORK/pub/<lower-case name>, with no template tokens"

(
    unset WORK PUBLISH_ROOT CONTEXT_ROOT
    resolve_publish_context
    [ "$PUBLISH_ROOT" = /work ] && [ "$CONTEXT_PATH" = /work/imgctx ] \
        && [ "$IMG_PATH" = /work/img ] && [ "$POD_PREFIX" = kaniko ] || fail "default context layout"
)
(
    WORK=/work/trial
    unset PUBLISH_ROOT CONTEXT_ROOT
    resolve_publish_context
    [ "$PUBLISH_ROOT" = "$WORK" ] && [ "$CONTEXT_PATH" = /work/trial/imgctx ] \
        && [ "$IMG_PATH" = /work/trial/img ] || fail "default does not follow WORK"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre
    unset CONTEXT_ROOT
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/pub/m5pre/imgctx ] && [ "$IMG_SUBPATH" = pub/m5pre/img ] \
        || fail "private context layout"
    [[ "$POD_PREFIX" = kaniko-???????????? ]] || fail "private pod name"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre CONTEXT_ROOT=m3-imgctx
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/m3-imgctx ] && [ "$IMG_SUBPATH" = m3-imgctx/img ] \
        && [ "$POD_PREFIX" = kaniko-m3-imgctx ] || fail "explicit context layout"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre CONTEXT_ROOT=imgctx
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/imgctx ] && [ "$IMG_SUBPATH" = img ] \
        && [ "$POD_PREFIX" = kaniko ] || fail "explicit default context"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre CONTEXT_ROOT=../imgctx
    refuses resolve_publish_context
)
ok "WORK fallback, named publication and explicit context layouts"

# Evaluate only the real entry defaults, stopping before a run id is chosen.
# Neither driver is executed; these are the assignments each one will use.
for script in build.sh run-build.sh; do
    entry=""
    in_entry=0
    while IFS= read -r line; do
        [[ "$line" != 'WORK="${WORK:-/work}"' ]] || in_entry=1
        [ "$in_entry" = 1 ] || continue
        [[ "$line" != RUN_ID=* ]] || break
        entry+="$line"$'\n'
    done < "$HERE/$script"
    [ -n "$entry" ] || fail "no root defaults in $script"
    (
        WORK=/work/trial
        unset PUBLISH_ROOT
        die() { fail "$*"; }
        eval "$entry" > "$scratch/entry.log"
        [ "$PUBLISH_ROOT" = /work/trial ] || fail "$script default did not follow WORK"
        IFS= read -r first_line < "$scratch/entry.log"
        [ "$first_line" = 'publish root: /work/trial' ] || fail "$script did not print its root first"
    )
done
ok "the actual build and launcher entry defaults follow WORK and print the root first"

export WORK="$scratch/work"
default="$WORK"
root="$WORK/pub/m5pre"
stage="$WORK/out/runs/fixture/bin"
prov="$scratch/provenance.txt"
src="$WORK/src"
ctx="$root/imgctx/miner"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$src/contrib/signet" "$src/test/functional/test_framework/sub" "$stage"
printf 'miner fixture\n' > "$src/contrib/signet/miner"
printf 'framework fixture\n' > "$src/test/functional/test_framework/__init__.py"
printf 'nested fixture\n' > "$src/test/functional/test_framework/sub/support.py"
printf '__pycache__/\n' > "$src/.gitignore"
git -C "$src" init -q
git -C "$src" add .
git -C "$src" -c user.name='Build test' -c user.email='build-test@example.invalid' commit -qm first
git -C "$src" checkout -qb p2mr+trial
head="$(git -C "$src" rev-parse HEAD)"
mkdir -p "$src/test/functional/test_framework/__pycache__"
printf 'ignored bytecode\n' > "$src/test/functional/test_framework/__pycache__/fixture.pyc"
for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
    printf 'new %s\n' "$b" > "$stage/$b"
    chmod 755 "$stage/$b"
done
# Reusing a run id must never copy its previous marker before the new files.
printf 'old staged provenance\n' > "$stage/PROVENANCE.txt"
{
    printf 'result              : pass\nseries verified     : yes\n'
    printf 'run id              : fixture\npublish root        : %s\nhead                : %s\n' "$root" "$head"
    printf 'binaries            :\n'
    for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
        h="$(sha256sum < "$stage/$b")"
        printf '  %s *%s\n' "${h%% *}" "$b"
    done
} > "$prov"

seed_target() {
    local target="$1"
    mkdir -p "$target/out/bin" "$target/out/miner" "$target/imgctx/node/bin" "$target/imgctx/miner"
    printf 'old daemon\n' > "$target/out/bin/bitcoind"
    printf 'old context daemon\n' > "$target/imgctx/node/bin/bitcoind"
    printf 'obsolete\n' > "$target/out/bin/obsolete"
    printf 'obsolete\n' > "$target/imgctx/node/bin/obsolete"
    printf 'obsolete miner\n' > "$target/out/miner/obsolete"
    printf 'result              : pass\nold provenance\n' > "$target/out/bin/PROVENANCE.txt"
    cp "$target/out/bin/PROVENANCE.txt" "$target/imgctx/node/PROVENANCE.txt"
    cp "$target/out/bin/PROVENANCE.txt" "$target/out/miner/PROVENANCE.txt"
    printf 'staged context\n' > "$target/imgctx/miner/sentinel"
}
default_hashes() {
    sha256sum "$default/out/bin/"* "$default/imgctx/node/bin/"* \
        "$default/imgctx/node/PROVENANCE.txt" "$default/out/miner/"* "$default/imgctx/miner/"*
}
seed_target "$default"
seed_target "$root"
printf 'FROM fixture\nCOPY bin/ /usr/local/bin/\n' > "$default/imgctx/node/Dockerfile.node"
before="$(default_hashes)"

(
    cp() {
        [ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
            && [ ! -e "$root/out/miner/PROVENANCE.txt" ] || fail "provenance survived until a copy"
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
            && [ ! -e "$root/out/miner/obsolete" ] || fail "obsolete files survived"
        [ ! -e "$root/imgctx/node/bin/signet-slh-sign" ] || fail "signer in node image"
        same_file "$src/contrib/signet/miner" "$root/out/miner/contrib/signet/miner" || fail "miner snapshot differs"
        same_file "$default/imgctx/node/Dockerfile.node" "$root/imgctx/node/Dockerfile.node" || fail "Dockerfile differs"
        command mv "$@"
    }
    publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
)
for file in "$stage/PROVENANCE.txt" "$root/out/miner/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt"; do
    same_file "$root/out/bin/PROVENANCE.txt" "$file" || fail "published provenance differs"
done
verify_published_files "$root/out/miner" "$root/out/miner/PROVENANCE.txt" miner/ || fail "published miner hashes"
verify_published_files "$root/imgctx/node" "$root/imgctx/node/PROVENANCE.txt" context/ || fail "published node hashes"
[ ! -e "$root/out/miner/test/functional/test_framework/__pycache__" ] || fail "published bytecode"
[ "$before" = "$(default_hashes)" ] || fail "default destinations changed"
ok "publication order, committed miner files, all hashes and default preservation"

seed_target "$root"
rc=0
"$BASH" -c '
    set -euo pipefail
    . "$1"
    root="$2"
    trap "exit 143" TERM
    cp() {
        [ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
            && [ ! -e "$root/out/miner/PROVENANCE.txt" ] || exit 1
        command cp "$@" || return 1
        kill -TERM "$$"
    }
    publish_binaries "$root" "$3" "$4" "$5" "$6"
' bash "$HERE/build-support.sh" "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" \
    > "$scratch/interruption.log" 2>&1 || rc=$?
[ "$rc" = 143 ] || fail "publication was not interrupted (exit $rc)"
[ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
    && [ ! -e "$root/out/miner/PROVENANCE.txt" ] || fail "interruption left accepted provenance"
[ "$before" = "$(default_hashes)" ] || fail "interrupted publication changed the default"
ok "interruption invalidates all publication markers"

seed_target "$root"
(
    cp() { return 7; }
    refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
)
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "failed copy left context provenance"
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
    refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
)
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "partial marker was accepted"
ok "failed copies and partial markers cannot expose a passing context"

printf 'dirty miner\n' >> "$src/contrib/signet/miner"
refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
[[ "$(cat "$scratch/refusal.log")" = *"have changes against HEAD"* ]] || fail "wrong dirty source reason"
git -C "$src" checkout -- contrib/signet/miner
printf 'untracked framework\n' > "$src/test/functional/test_framework/extra.py"
refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
rm "$src/test/functional/test_framework/extra.py"
publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
ok "dirty and untracked miner inputs refuse publication"

# Every consumer uses the same spelling and filesystem checks, including its
# explicit context, binary and image-output overrides.
ln -s "$default" "$WORK/pub/alias"
refuses validate_publish_root "$WORK/pub/alias"
refuses validate_publish_root_on_volume "$WORK/pub/alias"
refuses publish_binaries "$WORK/pub/alias" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
linked="$WORK/pub/linked"
mkdir -p "$linked/imgctx/node"
ln -s "$default/imgctx/node/bin" "$linked/imgctx/node/bin"
refuses validate_publish_root "$linked"
refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$linked" published
refuses with_image_context "$linked" "$root/imgctx/node" "$linked/img" node true
ln -s "$root/imgctx/node" "$scratch/context-alias"
ln -s "$root/img" "$scratch/image-alias"
refuses with_image_context "$root" "$scratch/context-alias" "$root/img" node true
refuses with_image_context "$root" "$root/imgctx/node" "$scratch/image-alias" node true
refuses validate_publish_root_on_volume "$root" "$scratch/context-alias"
mkdir -p "$root/img"
ln -s "$default/img/p2mr-node.tar" "$root/img/p2mr-node.tar"
refuses with_image_context "$root" "$root/imgctx/node" "$root/img" node true
rm "$root/img/p2mr-node.tar"
[ "$before" = "$(default_hashes)" ] || fail "symlink changed a default destination"
ok "all consumers reject root, context and output aliases"

# An explicit CONTEXT_ROOT=out must not replace the new source snapshot.
refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$root/out/miner" "$root" published
[ -f "$root/out/miner/contrib/signet/miner" ] || fail "overlapping context destroyed the source"
ok "an overlapping miner context refuses before deleting its inputs"

# Default miner staging succeeds without a repository or a readable shared tree.
mv "$src/.git" "$scratch/saved-git"
collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
mv "$scratch/saved-git" "$src/.git"
[ ! -e "$ctx/PROVENANCE.txt" ] || fail "incomplete miner context has a final marker"
same_file "$root/out/miner/contrib/signet/miner" "$ctx/bitcoin/contrib/signet/miner" || fail "staged miner differs"
for file in Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh; do
    printf 'fixture %s\n' "$file" > "$ctx/$file"
done
finish_miner_context "$root" "$ctx"
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "complete miner context hashes"
ok "complete miner staging uses the publication without git and hashes every image input"

printf 'context sentinel\n' > "$ctx/sentinel"
printf 'changed published framework\n' >> "$root/out/miner/test/functional/test_framework/__init__.py"
refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
[[ "$(cat "$scratch/refusal.log")" = *"sha256 differs"* ]] || fail "wrong changed source reason"
[ -f "$ctx/sentinel" ] || fail "source refusal removed the context"
cp "$src/test/functional/test_framework/__init__.py" "$root/out/miner/test/functional/test_framework/__init__.py"
printf 'unlisted\n' > "$root/out/miner/test/functional/test_framework/extra.py"
refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
rm "$root/out/miner/test/functional/test_framework/extra.py"
older="$WORK/pub/older"
mkdir -p "$older/out/bin"
cp "$stage/"* "$older/out/bin/"
refuses collect_miner_files "$older/out/miner" "$older/out/bin" "$ctx" "$older" published
[[ "$(cat "$scratch/refusal.log")" = *"publish again, or set BUILT_TREE explicitly"* ]] || fail "missing migration advice"
[ -f "$ctx/sentinel" ] || fail "old publication refusal removed the context"
ok "changed or unlisted published miner files and older roots are refused before deletion"

# An operator-owned tree keeps its explicit meaning, without a HEAD check.
named="$WORK/named-tree"
mkdir -p "$named"
cp -r "$root/out/miner/contrib" "$root/out/miner/test" "$named/"
printf 'operator edit\n' >> "$named/contrib/signet/miner"
collect_miner_files "$named" "$root/out/bin" "$ctx" "$root" tree > "$scratch/tree.log" 2>&1
[[ "$(cat "$scratch/tree.log")" = *"WARNING: BUILT_TREE=$named is not checked"* ]] || fail "unchecked tree warning missing"
same_file "$named/contrib/signet/miner" "$ctx/bitcoin/contrib/signet/miner" || fail "explicit tree ignored"
ok "an explicit unchecked tree stages with one loud warning"

# Change a source after its first check but before cp: only a matching staged
# copy may proceed. A failure leaves no passing miner-context marker.
(
    cp() {
        if [ "${2:-}" = "$root/out/miner/contrib/signet/miner" ]; then
            printf 'changed during copy\n' >> "$2"
        fi
        command cp "$@"
    }
    refuses stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
)
[ ! -e "$ctx/PROVENANCE.txt" ] || fail "changed staged copy has a final marker"
cp "$src/contrib/signet/miner" "$root/out/miner/contrib/signet/miner"
ok "miner staging rechecks the copied files"

images="$root/img"
source_context="$root/imgctx/node"
assert_no_private_context() {
    local file
    shopt -s nullglob dotglob
    for file in "$images"/.context-*; do fail "private context survived: $file"; done
}
consume_private_context() {
    local private="$1"
    [ "$private" != "$source_context" ] && [ -d "$private" ] || fail "not a private context"
    printf '%s\n' "$private" > "$scratch/private-path"
    printf 'publication changed after verification\n' > "$source_context/bin/bitcoind"
    same_file "$stage/bitcoind" "$private/bin/bitcoind" || fail "build reads the mutable context"
    verify_published_files "$private" "$private/PROVENANCE.txt" context/ || fail "private hashes changed"
}
with_image_context "$root" "$source_context" "$images" node consume_private_context
assert_no_private_context
[ ! -e "$(cat "$scratch/private-path")" ] || fail "successful build left a private copy"
cp "$stage/bitcoind" "$source_context/bin/bitcoind"
ok "image consumption stays on the verified copy after publication changes, then removes it"

callback_must_not_run() {
    printf 'called\n' > "$scratch/unverified-callback"
    fail "unverified context reached the image build"
}
printf 'corrupt binary\n' >> "$source_context/bin/bitcoind"
refuses with_image_context "$root" "$source_context" "$images" node callback_must_not_run
[[ "$(cat "$scratch/refusal.log")" = *"sha256 differs"* ]] || fail "wrong image hash refusal"
assert_no_private_context
cp "$stage/bitcoind" "$source_context/bin/bitcoind"
printf 'unlisted image input\n' > "$source_context/bin/extra"
refuses with_image_context "$root" "$source_context" "$images" node callback_must_not_run
assert_no_private_context
rm "$source_context/bin/extra"
cp "$source_context/PROVENANCE.txt" "$scratch/full-provenance"
cp "$prov" "$source_context/PROVENANCE.txt"
refuses with_image_context "$root" "$source_context" "$images" node callback_must_not_run
[[ "$(cat "$scratch/refusal.log")" = *"no context/ hashes"* ]] || fail "old context without input hashes was accepted"
assert_no_private_context
cp "$scratch/full-provenance" "$source_context/PROVENANCE.txt"
[ ! -e "$scratch/unverified-callback" ] || fail "an unverified context reached the callback"
ok "corrupt, unlisted and older image inputs are refused and leave no private copy"

failed_build() {
    trap 'printf "callback cleanup\n" > "$scratch/callback-cleaned"' EXIT
    printf '%s\n' "$1" > "$scratch/private-path"
    return 23
}
rc=0
with_image_context "$root" "$source_context" "$images" node failed_build || rc=$?
[ "$rc" = 23 ] || fail "failed image build lost its status (exit $rc)"
[ -f "$scratch/callback-cleaned" ] || fail "callback cleanup did not run"
[ ! -e "$(cat "$scratch/private-path")" ] || fail "failed image build left its private copy"
assert_no_private_context
(
    cp() { return 7; }
    # Export the injected failure to the same bash used by the helper transport.
    export -f cp
    refuses with_image_context "$root" "$source_context" "$images" node callback_must_not_run
)
assert_no_private_context
[ ! -e "$scratch/unverified-callback" ] || fail "failed copy reached the callback"
ok "failed builds, their own EXIT traps and failed copies still remove the private context"

publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
verify_published_files "$default/imgctx/node" "$default/imgctx/node/PROVENANCE.txt" context/ || fail "default publication"
ok "default publication reuses its seeded Dockerfile"

export PUBLISH_ROOT="$root"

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
