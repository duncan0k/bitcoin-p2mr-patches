#!/usr/bin/env bash
#
# Publication checks using bash, coreutils, git and flock (util-linux). No cluster, build,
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
command -v flock > /dev/null || fail "flock from util-linux is required"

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
for work in / /work/ /work/../trial /work/./trial /work//trial /work/__CPU__ \
            /work/trial+1 "/work/with space" /work/__trial__ relative; do
    WORK="$work" validate_publish_root "$work" || fail "existing WORK spelling: $work"
done
ok "alternate root names are restricted; WORK keeps its existing spellings"

(
    unset WORK PUBLISH_ROOT CONTEXT_ROOT BUILT_BIN
    resolve_publish_context
    [ "$PUBLISH_ROOT" = /work ] && [ "$CONTEXT_PATH" = /work/imgctx ] \
        && [ "$IMG_PATH" = /work/img ] && [ "$POD_PREFIX" = kaniko ] \
        && [ "$BUILT_BIN" = /work/out/bin ] || fail "default context layout"
)
(
    WORK=/work/trial
    unset PUBLISH_ROOT CONTEXT_ROOT BUILT_BIN
    resolve_publish_context
    [ "$PUBLISH_ROOT" = "$WORK" ] && [ "$CONTEXT_PATH" = /work/trial/imgctx ] \
        && [ "$IMG_PATH" = /work/trial/img ] || fail "default does not follow WORK"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre
    unset CONTEXT_ROOT BUILT_BIN
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/pub/m5pre/imgctx ] && [ "$IMG_SUBPATH" = pub/m5pre/img ] \
        || fail "private context layout"
    [[ "$POD_PREFIX" = kaniko-???????????? ]] || fail "private pod name"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre
    CONTEXT_ROOT=pub/m5pre/imgctx BUILT_BIN=/work/pub/m5pre/out/bin
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/pub/m5pre/imgctx ] && [ "$IMG_SUBPATH" = pub/m5pre/img ] \
        || fail "matching environment changed the derived paths"
)
for context in m3-imgctx imgctx pub out ../imgctx ""; do
    (
        WORK=/work PUBLISH_ROOT=/work/pub/m5pre CONTEXT_ROOT="$context"
        unset BUILT_BIN
        refuses resolve_publish_context
        [[ "$(cat "$scratch/refusal.log")" = *"CONTEXT_ROOT is no longer an input; PUBLISH_ROOT=/work/pub/m5pre"* ]] \
            || fail "context refusal did not name PUBLISH_ROOT"
    )
done
for bin in /work/out/bin /work/pub/other/out/bin /tmp/bin ""; do
    (
        WORK=/work PUBLISH_ROOT=/work/pub/m5pre BUILT_BIN="$bin"
        unset CONTEXT_ROOT
        refuses resolve_publish_context
        [[ "$(cat "$scratch/refusal.log")" = *"BUILT_BIN is no longer an input; PUBLISH_ROOT=/work/pub/m5pre"* ]] \
            || fail "binary refusal did not name PUBLISH_ROOT"
    )
done
ok "derived context and binary paths refuse conflicting environment values, including pub and out"

render_image_paths 'img/.context-node-fixture' img < "$HERE/kaniko.yaml" > "$scratch/rendered-image"
grep -Fxq '          subPath: "img/.context-node-fixture"' "$scratch/rendered-image" || fail "default context subPath"
grep -Fxq '          subPath: "img"' "$scratch/rendered-image" || fail "default image subPath"
render_image_paths 'pub/with space+__IMAGE__&|"\quote/img/.context-node-fixture' 'pub/__CONTEXT_SUBPATH__/img' \
    < "$HERE/kaniko.yaml" > "$scratch/rendered-image"
grep -Fxq '          subPath: "pub/with space+__IMAGE__&|\"\\quote/img/.context-node-fixture"' "$scratch/rendered-image" \
    || fail "WORK spelling did not survive context rendering"
grep -Fxq '          subPath: "pub/__CONTEXT_SUBPATH__/img"' "$scratch/rendered-image" \
    || fail "image path was substituted again"
ok "image paths preserve WORK spelling and template tokens as quoted YAML values"

# The real field reader must pass the path as an argument, including quotes.
field_reader=""
in_field=0
while IFS= read -r line; do
    if [ "$line" = 'provenance_field() {' ]; then in_field=1; fi
    [ "$in_field" = 1 ] || continue
    field_reader+="$line"$'\n'
    if [ "$line" = '}' ]; then break; fi
done < "$HERE/build-image.sh"
[ -n "$field_reader" ] || fail "no image provenance reader"
eval "$field_reader"
quoted_context="$scratch/path with'quote"
mkdir -p "$quoted_context"
printf 'head                : recorded-head  \n' > "$quoted_context/PROVENANCE.txt"
[ "$(provenance_field "$quoted_context" head)" = recorded-head ] || fail "provenance path was interpreted as shell text"
ok "image provenance reads preserve quoted paths as arguments"

# Evaluate only the real entry defaults, stopping before a run id is chosen.
# Neither driver is executed; these are the assignments each one will use.
# Only build.sh takes WORK. The launcher always uses the /work mount.
for script in build.sh run-build.sh; do
    entry=""
    in_entry=0
    start='WORK="${WORK:-/work}"'
    expected=/work/trial
    if [ "$script" = run-build.sh ]; then start='WORK=/work'; expected=/work; fi
    while IFS= read -r line; do
        [[ "$line" != "$start" ]] || in_entry=1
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
        [ "$PUBLISH_ROOT" = "$expected" ] || fail "$script used the wrong default root"
        IFS= read -r first_line < "$scratch/entry.log"
        [ "$first_line" = "publish root: $expected" ] || fail "$script did not print its root first"
    )
done
ok "build defaults follow WORK; the launcher ignores inherited WORK; both print the root first"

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
        kill -TERM "$BASHPID"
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

# Use the driver's actual recording assignment and provenance writer. No
# compile runs here: binaries and the passing summary are fixtures.
record_head=""
provenance_writer=""
in_writer=0
while IFS= read -r line; do
    [[ "$line" != BUILD_HEAD=* ]] || record_head="$line"
    if [ "$line" = 'write_provenance() {' ]; then in_writer=1; fi
    [ "$in_writer" = 1 ] || continue
    provenance_writer+="$line"$'\n'
    if [ "$line" = '}' ]; then break; fi
done < "$HERE/build.sh"
[ -n "$record_head" ] && [ -n "$provenance_writer" ] || fail "no driver identity code"
SRC="$src"
eval "$record_head"
[ "$BUILD_HEAD" = "$head" ] || fail "driver did not record the ready tree"
eval "$provenance_writer"
LOGDIR="$scratch/recorded-head"
mkdir -p "$LOGDIR"
CORE_TAG="$head" CORE_REPO=fixture CORE_COMMIT="$head"
RUN_ID=recorded PATCH_SETS=fixture PATCH_SETS_VERIFIED=fixture SERIES_VERIFIED=yes PUBLISH_ROOT="$root"
TREE_COMMITS=0 STAGE="$stage" SUMMARY="$LOGDIR/summary.txt"
printf 'fixture                     ok\n' > "$SUMMARY"

# Even a clean switch to a different commit, with identical miner paths,
# must leave the driver's provenance bound to its precompile identity.
marker_before="$(sha256sum < "$root/imgctx/node/PROVENANCE.txt")"
git -C "$src" -c user.name='Build test' -c user.email='build-test@example.invalid' \
    commit --allow-empty -qm 'another head'
recorded_prov="$(write_provenance)"
grep -q "^head *: $head\$" "$recorded_prov" || fail "provenance reread the later HEAD"
refuses publish_binaries "$root" "$stage" "$recorded_prov" "$default/imgctx/node/Dockerfile.node" "$src"
[[ "$(cat "$scratch/refusal.log")" = *"source HEAD differs from the recorded build head"* ]] \
    || fail "moved HEAD was not identified"
[ "$marker_before" = "$(sha256sum < "$root/imgctx/node/PROVENANCE.txt")" ] \
    || fail "moved HEAD changed an existing publication"
git -C "$src" checkout -q --detach "$head"
ok "a clean HEAD move after recording refuses before invalidating the publication"

# A second fixture has the same source commit but different binary bytes and
# run identity, so a mixed publication cannot pass merely by hashing itself.
second_stage="$WORK/out/runs/second/bin"
second_prov="$scratch/second-provenance.txt"
mkdir -p "$second_stage"
{
    printf 'result              : pass\nseries verified     : yes\n'
    printf 'run id              : second\npublish root        : %s\nhead                : %s\n' "$root" "$head"
    printf 'binaries            :\n'
    for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
        printf 'second %s\n' "$b" > "$second_stage/$b"
        chmod 755 "$second_stage/$b"
        h="$(sha256sum < "$second_stage/$b")"
        printf '  %s *%s\n' "${h%% *}" "$b"
    done
} > "$second_prov"

check_fixture_identity() {
    local bin="$1" marker="$2" expected b
    shift 2
    if grep -q '^run id *: *second$' "$marker"; then
        expected="$second_stage"
    elif grep -q '^run id *: *fixture$' "$marker"; then
        expected="$stage"
    else
        fail "unknown fixture identity"
    fi
    for b; do same_file "$expected/$b" "$bin/$b" || fail "mixed binary identity: $bin/$b"; done
}

# FIFOs make the interleaving explicit: the first publisher stops inside its
# first copy, after invalidation. The other publisher and both readers report
# their lock attempts before it is allowed to continue. All waits are bounded.
mkfifo "$scratch/publish-ready" "$scratch/publish-release" "$scratch/lock-attempts"
exec {publish_ready}<> "$scratch/publish-ready"
exec {publish_release}<> "$scratch/publish-release"
exec {lock_attempts}<> "$scratch/lock-attempts"
(
    paused=0
    cp() {
        if [ "$paused" = 0 ]; then
            paused=1
            printf 'ready\n' >&"$publish_ready"
            IFS= read -r -t 10 reply <&"$publish_release" || fail "publisher was not released"
        fi
        command cp "$@"
    }
    publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
) > "$scratch/first-publisher.log" 2>&1 &
publisher_a=$!
IFS= read -r -t 10 event <&"$publish_ready" || fail "first publisher did not hold the lock"
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "first publisher did not invalidate the context"

# A real contended flock, with only its test wait shortened. Check the
# production timeout argument as well as the clear failure it produces.
(
    flock() {
        [ "$1" = -x ] && [ "$2" = -w ] && [ "$3" = 60 ] || fail "publisher lock is not bounded and exclusive"
        command flock "$1" -w 0.1 "$4"
    }
    refuses publish_binaries "$root" "$second_stage" "$second_prov" "$default/imgctx/node/Dockerfile.node" "$src"
    [[ "$(cat "$scratch/refusal.log")" = *"within 60 seconds for PUBLISH_ROOT=$root"* ]] \
        || fail "lock timeout was not clear"
)
(
    flock() {
        [ "$1" = -x ] || fail "second publisher did not request an exclusive lock"
        printf 'publisher\n' >&"$lock_attempts"
        command flock "$@"
    }
    publish_binaries "$root" "$second_stage" "$second_prov" "$default/imgctx/node/Dockerfile.node" "$src"
) > "$scratch/second-publisher.log" 2>&1 &
publisher_b=$!
during_image="$scratch/during-publish-image"
mkdir -p "$during_image"
(
    flock() {
        [ "$1" = -s ] || fail "image reader did not request a shared lock"
        printf 'image\n' >&"$lock_attempts"
        command flock "$@"
    }
    copy_image_context "$root" "$root/imgctx/node" "$during_image" node
) > "$scratch/during-image.log" 2>&1 &
image_reader=$!
(
    flock() {
        [ "$1" = -s ] || fail "miner reader did not request a shared lock"
        printf 'miner\n' >&"$lock_attempts"
        command flock "$@"
    }
    stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
) > "$scratch/during-miner.log" 2>&1 &
miner_reader=$!
attempts=""
for attempt in 1 2 3; do
    IFS= read -r -t 10 event <&"$lock_attempts" || fail "contender did not attempt its lock"
    attempts+=" $event"
done
for event in publisher image miner; do
    [[ "$attempts " = *" $event "* ]] || fail "missing lock attempt: $event"
done
[ ! -e "$during_image/PROVENANCE.txt" ] || fail "reader copied the invalidated publication"
printf 'continue\n' >&"$publish_release"
wait "$publisher_a" || fail "first publisher failed"
wait "$publisher_b" || fail "second publisher failed"
wait "$image_reader" || fail "image reader failed"
wait "$miner_reader" || fail "miner reader failed"
exec {publish_ready}>&-
exec {publish_release}>&-
exec {lock_attempts}>&-

grep -q '^run id *: *second$' "$root/out/bin/PROVENANCE.txt" || fail "second publisher did not finish"
for marker in "$root/out/miner/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt"; do
    same_file "$root/out/bin/PROVENANCE.txt" "$marker" || fail "concurrent publication markers differ"
done
check_fixture_identity "$root/out/bin" "$root/out/bin/PROVENANCE.txt" \
    bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign
check_fixture_identity "$root/imgctx/node/bin" "$root/imgctx/node/PROVENANCE.txt" \
    bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet
check_fixture_identity "$during_image/bin" "$during_image/PROVENANCE.txt" \
    bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet
check_fixture_identity "$ctx/bin" "$ctx/.PROVENANCE.txt.tmp" bitcoin-cli bitcoin-util signet-slh-sign
verify_published_files "$root/out/miner" "$root/out/miner/PROVENANCE.txt" miner/ || fail "concurrent miner snapshot"
verify_published_files "$root/imgctx/node" "$root/imgctx/node/PROVENANCE.txt" context/ || fail "concurrent node context"
verify_published_files "$during_image" "$during_image/PROVENANCE.txt" context/ || fail "reader copied mixed files"
[ "$before" = "$(default_hashes)" ] || fail "concurrent publication changed the default"
ok "publishers serialize or fail at the bound; image and miner readers wait and take one complete build"
publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"

# Every consumer checks the root and all selected paths on the volume.
ln -s "$default" "$WORK/pub/alias"
refuses validate_publish_root "$WORK/pub/alias"
refuses validate_publish_root_on_volume "$WORK/pub/alias"
refuses publish_binaries "$WORK/pub/alias" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
(
    WORK="$WORK/pub/alias/.."
    refuses validate_publish_root "$WORK"
)
lock_linked="$WORK/pub/lock-linked"
mkdir -p "$lock_linked"
ln -s "$root/.publish.lock" "$lock_linked/.publish.lock"
refuses publish_binaries "$lock_linked" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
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

# The staging helper also refuses a context that would replace its source.
refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$root/out/miner" "$root" published
refuses collect_miner_files "$root/out/miner/." "$root/out/bin" "$root/out/miner" "$root" published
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
[[ "$(cat "$scratch/refusal.log")" = *"rebuild an M4 image with the scripts kept with the M4 release"* ]] \
    || fail "old context refusal did not identify the release's own scripts"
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

# Simulate remote mkdir completing before its transport reports failure. The
# caller must already know the path and own an EXIT trap before that request.
(
    in_shell() {
        if [ "$1" = mkdir ] && [ "${2:-}" = -- ] \
            && [[ "${3:-}" = "$images/.context-node-"* ]]; then
            "$@" || return 1
            printf '%s\n' "$3" > "$scratch/created-before-error"
            return 7
        fi
        "$@"
    }
    refuses with_image_context "$root" "$source_context" "$images" node callback_must_not_run
)
[ -f "$scratch/created-before-error" ] || fail "private directory was not created before the injected error"
[ ! -e "$(cat "$scratch/created-before-error")" ] || fail "creation transport failure left a private directory"
[ ! -e "$scratch/unverified-callback" ] || fail "creation failure reached the callback"
assert_no_private_context
ok "an error immediately after remote private-directory creation leaves no copy"

publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
verify_published_files "$default/imgctx/node" "$default/imgctx/node/PROVENANCE.txt" context/ || fail "default publication"
ok "default publication reuses its seeded Dockerfile"

# Check real publication as well as validation with the old WORK spellings.
for spelling in "$scratch/work+1" "$scratch/work with space" "$scratch/__work__" "$scratch/trailing/"; do
    (
        WORK="$spelling"
        unset PUBLISH_ROOT
        PUBLISH_ROOT="${PUBLISH_ROOT:-$WORK}"
        publish_binaries "$PUBLISH_ROOT" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src"
        same_file "$stage/bitcoind" "$WORK/out/bin/bitcoind" || fail "publication did not follow WORK=$WORK"
        verify_published_files "$WORK/imgctx/node" "$WORK/imgctx/node/PROVENANCE.txt" context/ \
            || fail "publication failed with WORK=$WORK"
    )
done
ok "default publication follows WORK with punctuation, spaces, template tokens and trailing slash"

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
